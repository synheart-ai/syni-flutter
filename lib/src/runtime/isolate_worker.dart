import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'cancel_flag.dart';
import 'ffi_bindings.dart';

// ---------------------------------------------------------------------------
// Stream chunk types — emitted by `SyniRuntimeWorker.runStream`.
// ---------------------------------------------------------------------------

/// One chunk in a streaming inference response.
sealed class SyniRuntimeStreamChunk {
  const SyniRuntimeStreamChunk();
}

/// An incremental token (or token batch) emitted during generation.
class SyniRuntimeStreamDelta extends SyniRuntimeStreamChunk {
  const SyniRuntimeStreamDelta(this.text);
  final String text;

  @override
  String toString() => 'SyniRuntimeStreamDelta(${text.length} chars)';
}

/// Final accumulated JSON response, emitted exactly once when generation
/// completes. Always the last element of the stream before close.
class SyniRuntimeStreamFinal extends SyniRuntimeStreamChunk {
  const SyniRuntimeStreamFinal(this.rawJson);
  final String rawJson;

  @override
  String toString() => 'SyniRuntimeStreamFinal(${rawJson.length} chars)';
}

// ---------------------------------------------------------------------------
// Wire protocol — main isolate ↔ worker isolate
// ---------------------------------------------------------------------------
//
// Each command carries a [reply] SendPort the worker uses to deliver the
// result of that single command. The reply is either the success value or
// an [Exception]; the main side translates the exception back to throw.

/// A run stopped because the worker is being disposed: before it started, or
/// partway, in which case its output is incomplete and not returned.
class SyniRunCancelled implements Exception {
  const SyniRunCancelled(
      [this.message = 'run cancelled: the runtime is being disposed']);
  final String message;
  @override
  String toString() => 'SyniRunCancelled: $message';
}

sealed class _Cmd {
  const _Cmd(this.reply);
  final SendPort reply;
}

class _CmdLoadModel extends _Cmd {
  _CmdLoadModel(super.reply, this.path);
  final String path;
}

class _CmdRunJson extends _Cmd {
  _CmdRunJson(
    super.reply,
    this.preset,
    this.seed,
    this.requestJson,
    this.stopFlagAddress,
  );
  final int preset; // SyniPreset.value
  final int seed;
  final String requestJson;

  /// The worker's stop flag (see [SyniRuntimeWorker.dispose]).
  final int stopFlagAddress;
}

/// Streaming request. [streamPort] receives each chunk as a String;
/// [reply] receives the final JSON string (or an Exception) when generation
/// completes.
class _CmdRunStream extends _Cmd {
  _CmdRunStream(
    super.reply,
    this.streamPort,
    this.preset,
    this.seed,
    this.requestJson,
    this.cancelFlagAddress,
    this.stopFlagAddress,
  );
  final SendPort streamPort;
  final int preset;
  final int seed;
  final String requestJson;

  /// Address of a native Int32 the main isolate sets to 1 to stop the run.
  /// Read from the stream callback, which runs on the worker's thread while
  /// it is blocked in the FFI call (it can't receive messages then).
  final int cancelFlagAddress;

  /// The worker's stop flag (see [SyniRuntimeWorker.dispose]).
  final int stopFlagAddress;
}

class _CmdVersion extends _Cmd {
  _CmdVersion(super.reply);
}

class _CmdCapabilities extends _Cmd {
  _CmdCapabilities(super.reply);
}

class _CmdHealthcheck extends _Cmd {
  _CmdHealthcheck(super.reply);
}

class _CmdTelemetry extends _Cmd {
  _CmdTelemetry(super.reply);
}

class _CmdDispose extends _Cmd {
  _CmdDispose(super.reply);
}

// ---------------------------------------------------------------------------
// SyniRuntimeWorker — main-isolate handle to the engine-owning worker.
// ---------------------------------------------------------------------------

/// A handle to a dedicated worker isolate that owns the [SyniRuntimeFFI]
/// engine pointer.
///
/// All FFI calls happen on the worker isolate so they cannot block the
/// caller (UI) isolate. Each public method returns a [Future] that completes
/// when the worker has finished processing the request.
///
/// Lifecycle:
/// ```
/// final worker = await SyniRuntimeWorker.spawn();
/// await worker.loadModel('/path/to/model.gguf');
/// final json = await worker.runJson(SyniPreset.chat.value, 0, request);
/// await worker.dispose();
/// ```
class SyniRuntimeWorker {
  SyniRuntimeWorker._(this._workerPort, this._isolate);

  final SendPort _workerPort;
  final Isolate _isolate;
  bool _disposed = false;

  /// Set by [dispose]: every run checks it before it starts and at each token.
  /// Freed only once the worker has confirmed the dispose, since a run may
  /// read it until then.
  final _stop = CancelFlag();

  /// Whether the worker confirmed that it freed the engine. False after a
  /// [dispose] that timed out: the engine may still hold its memory.
  bool get engineFreed => _engineFreed;

  /// Whether [dispose] has been called.
  bool get isDisposed => _disposed;
  bool _engineFreed = false;

  /// Cancel flags of streams the worker has not replied to yet, so [dispose]
  /// can stop them instead of waiting for them to finish.
  final _running = <CancelFlag>{};

  /// Spawn a worker isolate and wait for it to report back its inbox port.
  static Future<SyniRuntimeWorker> spawn() async {
    final init = ReceivePort();
    final isolate = await Isolate.spawn<SendPort>(_entry, init.sendPort);
    final workerPort = await init.first as SendPort;
    init.close();
    return SyniRuntimeWorker._(workerPort, isolate);
  }

  Future<T> _send<T>(_Cmd Function(SendPort reply) build) async {
    if (_disposed) {
      throw StateError('SyniRuntimeWorker is disposed');
    }
    return _request<T>(build);
  }

  /// [_send] without the disposed check, for the dispose command itself.
  Future<T> _request<T>(_Cmd Function(SendPort reply) build) async {
    final rx = ReceivePort();
    _workerPort.send(build(rx.sendPort));
    final res = await rx.first;
    rx.close();
    if (res is Exception) throw res;
    return res as T;
  }

  Future<void> loadModel(String path) async {
    _loading++;
    try {
      _engineAddress = await _send<int>((reply) => _CmdLoadModel(reply, path));
    } finally {
      _loading--;
    }
  }

  /// The worker's engine, for [dispose] to cancel runs on. 0 before a load.
  int _engineAddress = 0;

  /// Loads sent and not answered yet: `syni_engine_cancel` must not run beside
  /// one.
  int _loading = 0;

  Future<String> runJson(int preset, int seed, String requestJson) =>
      _send<String>(
        (reply) => _CmdRunJson(reply, preset, seed, requestJson, _stop.address),
      );

  /// Run streaming inference. Returns a [Stream] that emits each token
  /// chunk as it is generated, and completes with the final accumulated
  /// JSON as the last event.
  ///
  /// Errors during generation are forwarded as stream errors. The stream
  /// closes once the worker reports completion (success or failure).
  ///
  /// Cancelling the subscription stops the generation: the next token the
  /// runtime reports is refused and it returns. The runtime reports tokens
  /// only once it is writing, so a run still reading its prompt stops when
  /// its first token arrives.
  Stream<SyniRuntimeStreamChunk> runStream(
    int preset,
    int seed,
    String requestJson,
  ) {
    if (_disposed) {
      return Stream.error(StateError('SyniRuntimeWorker is disposed'));
    }
    final cancelFlag = CancelFlag();
    final controller = StreamController<SyniRuntimeStreamChunk>(
      onCancel: cancelFlag.cancel,
    );
    final streamRx = ReceivePort();
    final replyRx = ReceivePort();

    final streamSub = streamRx.listen((msg) {
      if (msg is String) controller.add(SyniRuntimeStreamDelta(msg));
    });

    replyRx.first.then((result) async {
      await streamSub.cancel();
      streamRx.close();
      replyRx.close();
      // The worker is done with the flag once it has replied.
      _running.remove(cancelFlag);
      cancelFlag.free();
      if (_disposed) {
        // Stopped by dispose, or finished during it: either way the caller is
        // abandoning the run, and a stopped run's text is cut off (or the
        // engine returned nothing for it).
        controller.addError(const SyniRunCancelled());
      } else if (result is Exception) {
        controller.addError(result);
      } else if (result is String) {
        controller.add(SyniRuntimeStreamFinal(result));
      } else {
        controller.addError(Exception('worker returned unexpected: $result'));
      }
      await controller.close();
    });

    _running.add(cancelFlag);
    _workerPort.send(_CmdRunStream(
      replyRx.sendPort,
      streamRx.sendPort,
      preset,
      seed,
      requestJson,
      cancelFlag.address,
      _stop.address,
    ));

    return controller.stream;
  }

  Future<String?> version() => _send<String?>((reply) => _CmdVersion(reply));

  Future<String?> capabilitiesJson() =>
      _send<String?>((reply) => _CmdCapabilities(reply));

  Future<bool> healthcheck() => _send<bool>((reply) => _CmdHealthcheck(reply));

  /// Telemetry snapshot JSON (array of inference metrics), or null when the
  /// engine isn't loaded / nothing recorded yet.
  Future<String?> telemetryJson() =>
      _send<String?>((reply) => _CmdTelemetry(reply));

  /// Free the native engine and terminate the worker isolate.
  ///
  /// Stops every run, running or queued, streaming or not, then asks the worker
  /// to free the engine. A run in progress stops through `syni_engine_cancel`
  /// (runtime 0.9.0+) within about a prompt slice; with an older runtime a
  /// non-streaming run already generating finishes first.
  ///
  /// Waits up to [_disposeWait] for the engine to be freed. If it has not been
  /// by then, [engineFreed] is false and the worker keeps going: [freed]
  /// completes, and the isolate is killed, once it has.
  static const _disposeWait = Duration(seconds: 30);

  /// Completes when the worker has freed the engine.
  Future<void> get freed => _freed.future;
  final _freed = Completer<void>();

  Future<void> dispose() async {
    if (_disposed) return _freed.future.timeout(_disposeWait, onTimeout: () {});
    _disposed = true;
    _stop.cancel();
    for (final flag in _running) {
      flag.cancel();
    }
    // A run already in progress, streaming or not and even while it reads its
    // prompt, stops within a prompt slice. No load is running (they go
    // through _send, which refuses now), and the free comes after.
    if (_engineAddress != 0 && _loading == 0) {
      try {
        SyniRuntimeFFI.engineCancel(Pointer<Void>.fromAddress(_engineAddress));
      } catch (_) {/* runtime without the call */}
    }
    // Through _request, not _send: _send refuses once _disposed is set, so the
    // command never reached the worker and the engine (model, Metal buffers, KV
    // cache) stayed allocated after every dispose.
    _request<void>((reply) => _CmdDispose(reply)).then((_) {
      _engineFreed = true;
      _stop.free();
      _isolate.kill(priority: Isolate.immediate);
      _freed.complete();
    }, onError: (Object _) {
      // The worker died: nothing left to free, and nothing reads _stop.
      _isolate.kill(priority: Isolate.immediate);
      _freed.complete();
    });
    await _freed.future.timeout(_disposeWait, onTimeout: () {});
  }

  // -------------------------------------------------------------------------
  // Worker isolate entry point
  // -------------------------------------------------------------------------

  static bool _flagSet(int address) =>
      Pointer<Int32>.fromAddress(address).value != 0;

  static void _entry(SendPort mainPort) {
    final inbox = ReceivePort();
    mainPort.send(inbox.sendPort);

    SyniEngineNative? engine;

    void respond(SendPort reply, Object? result) {
      try {
        reply.send(result);
      } catch (_) {/* receiver gone; nothing we can do */}
    }

    inbox.listen((message) {
      // Each branch must call respond() exactly once with either the result
      // or an Exception. Unknown messages are dropped silently.
      try {
        switch (message) {
          case _CmdLoadModel(:final reply, :final path):
            if (engine == null) {
              final ptr = SyniRuntimeFFI.engineNewWithModel(path);
              if (ptr.address == 0) {
                respond(reply, Exception('engineNewWithModel returned null'));
                return;
              }
              engine = ptr;
            } else {
              final ok = SyniRuntimeFFI.engineLoadModel(engine!, path);
              if (!ok) {
                respond(reply, Exception('engineLoadModel returned false'));
                return;
              }
            }
            respond(reply, engine!.address);

          case _CmdRunJson(
              :final reply,
              :final preset,
              :final seed,
              :final requestJson,
              :final stopFlagAddress
            ):
            if (_flagSet(stopFlagAddress)) {
              respond(reply, const SyniRunCancelled());
              return;
            }
            if (engine == null) {
              respond(
                reply,
                StateError('engine not initialized — call loadModel first'),
              );
              return;
            }
            final out = SyniRuntimeFFI.engineRunJson(
              engine!,
              SyniPreset.fromValue(preset),
              seed,
              requestJson,
            );
            if (out == null) {
              respond(reply, Exception('engineRunJson returned null'));
              return;
            }
            respond(reply, out);

          case _CmdRunStream(
              :final reply,
              :final streamPort,
              :final preset,
              :final seed,
              :final requestJson,
              :final cancelFlagAddress,
              :final stopFlagAddress
            ):
            // Queued behind a run that dispose stopped: do not start at all.
            if (_flagSet(stopFlagAddress) || _flagSet(cancelFlagAddress)) {
              respond(reply, const SyniRunCancelled());
              return;
            }
            if (engine == null) {
              respond(
                reply,
                StateError('engine not initialized — call loadModel first'),
              );
              return;
            }
            // Stream callback fires synchronously on this thread during the
            // blocking FFI call (NativeCallable.isolateLocal).
            final out = SyniRuntimeFFI.engineRunStreamJson(
              engine!,
              SyniPreset.fromValue(preset),
              seed,
              requestJson,
              (chunk) {
                // Cancelled: refuse the token so the runtime stops writing.
                if (_flagSet(cancelFlagAddress) || _flagSet(stopFlagAddress)) {
                  return false;
                }
                try {
                  streamPort.send(chunk);
                } catch (_) {/* receiver gone */}
                return true;
              },
            );
            if (out == null) {
              respond(reply, Exception('engineRunStreamJson returned null'));
              return;
            }
            respond(reply, out);

          case _CmdVersion(:final reply):
            respond(reply, SyniRuntimeFFI.version());

          case _CmdCapabilities(:final reply):
            respond(reply, SyniRuntimeFFI.capabilitiesJson());

          case _CmdHealthcheck(:final reply):
            // syni_engine_healthcheck not yet bound; placeholder.
            respond(reply, engine != null);

          case _CmdTelemetry(:final reply):
            // Null when no engine yet → SyniRuntime maps it to an empty list.
            respond(
              reply,
              engine == null ? null : SyniRuntimeFFI.telemetryJson(engine!),
            );

          case _CmdDispose(:final reply):
            if (engine != null) {
              SyniRuntimeFFI.engineFree(engine!);
              engine = null;
            }
            respond(reply, null);
            inbox.close();
        }
      } catch (e, st) {
        if (message is _Cmd) {
          respond(message.reply, Exception('worker error: $e\n$st'));
        }
      }
    });
  }
}
