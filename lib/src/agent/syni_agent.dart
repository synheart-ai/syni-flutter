import 'dart:async';

import 'package:rxdart/rxdart.dart';

import '../runtime/runtime.dart' as rt;
import 'syni_chat.dart';
import 'syni_cloud_client.dart';
import 'syni_cloud_config.dart';
import 'syni_install_state.dart';
import 'syni_installer.dart';
import 'syni_model_spec.dart';
import 'syni_persona.dart';
import 'syni_turn.dart';

/// Where a chat call should run.
///
/// - [localOnly]   — always candle on the worker isolate. Throws if no model
///   is installed. Offline-safe; never touches the network.
/// - [cloudOnly]   — always the Syni cloud. Throws if no cloud config was
///   injected. Server-side HSI via `include_state`.
/// - [localFirst]  — try local, fall back to cloud on failure or when local
///   isn't installed. Sensible default.
enum SyniExecutionMode { localOnly, cloudOnly, localFirst }

/// Orchestrates an installed, persona-bound Syni: install lifecycle, model
/// management, and chat over the local runtime worker isolate.
///
/// **Layering:** this is Syni's orchestration layer. It is HSI-agnostic — it
/// takes the conditioning context as a plain `Map<String, dynamic>?`
/// (`hsiContext`) and never imports a host-SDK type. The host SDK
/// (`synheart_core`) wraps this with its four-authority gate and its HSI
/// context builder; see `Synheart.syni`.
class SyniAgent {
  SyniAgent({
    SyniInstaller? installer,
    SyniCloudConfig? cloudConfig,
  })  : _installer = installer ?? SyniInstaller(),
        _cloudClient =
            cloudConfig != null ? SyniCloudClient(cloudConfig) : null;

  final SyniInstaller _installer;
  final rt.SyniRuntime _runtime = rt.SyniRuntime();
  final BehaviorSubject<SyniInstallState> _state =
      BehaviorSubject<SyniInstallState>.seeded(const SyniNotInstalled());

  /// Optional cloud client — null when no [SyniCloudConfig] was injected.
  /// When null, [SyniExecutionMode.cloudOnly] throws and [SyniExecutionMode.localFirst]
  /// has nowhere to fall back to.
  final SyniCloudClient? _cloudClient;

  SyniPersona? _persona;

  /// Whether a cloud client is configured (i.e. cloud chat is reachable).
  bool get hasCloud => _cloudClient != null;

  /// Stream of installation lifecycle events.
  Stream<SyniInstallState> get installState => _state.stream;

  /// Current installation state.
  SyniInstallState get currentState => _state.value;

  /// True iff [currentState] is [SyniInstalled].
  bool get isInstalled => _state.value is SyniInstalled;

  /// Recent on-device inference metrics, including per-fallback root-cause
  /// diagnostics ([SyniFallbackDiagnostics]). Read from the runtime's
  /// telemetry ring buffer. Empty when the engine isn't loaded or nothing has
  /// run yet. Cloud turns are not recorded here — this is the on-device engine.
  Future<List<rt.SyniInferenceMetric>> telemetry() => _runtime.telemetry();

  /// Features exposed by the loaded native runtime artifact. A legacy runtime
  /// reports a conservative API 1.0 capability set instead of crashing on a
  /// missing FFI symbol.
  Future<rt.SyniRuntimeCapabilities> runtimeCapabilities() =>
      _runtime.capabilities();

  /// What a chat turn needs before it runs, for a runtime that answers about
  /// the person's state (0.8.0+, see [rt.SyniRuntimeCapabilities.supportsAnswers]):
  /// a period's facts, how the person is now, or neither. Fetch only that
  /// from core-runtime's space insights and pass it as
  /// [SyniTurnRequest.state]. Needs no model, so it can run before one is
  /// installed. Null when the runtime predates state answers.
  rt.SyniAnswersPlan? answersPlan({
    required String message,
    List<SyniTurnMessage> dialogue = const [],
    bool firstTurn = false,
  }) =>
      rt.SyniRuntime.answersPlan(
        message: message,
        messages: [
          for (final m in dialogue)
            rt.SyniRuntimeMessage(
              role: m.role == SyniTurnMessageRole.assistant
                  ? rt.SyniRuntimeMessageRole.assistant
                  : rt.SyniRuntimeMessageRole.user,
              content: m.content,
            ),
        ],
        firstTurn: firstTurn,
      );

  // -------------------------------------------------------------------------
  // Install / uninstall
  // -------------------------------------------------------------------------

  /// Install Syni: download + verify the model, load the engine, bind
  /// [persona]. Emits lifecycle events on [installState]; throws on failure
  /// (after emitting [SyniInstallFailed]).
  ///
  /// When [pauseInstall] stops the download, emits [SyniInstallPaused] and
  /// returns without installing. Calling it again resumes the download.
  Future<void> install({
    required SyniPersona persona,
    required SyniModelSpec model,
  }) async {
    if (currentState is SyniInstalling) {
      throw StateError('install already in progress');
    }
    var downloaded = 0.0;
    try {
      void emit(SyniInstallStage stage, double progress) {
        if (stage == SyniInstallStage.downloadingModel) downloaded = progress;
        _state.add(SyniInstalling(stage: stage, progress: progress));
      }

      emit(SyniInstallStage.preflight, 0.0);

      final modelPath = await _installer.ensureModel(model, onProgress: emit);

      emit(SyniInstallStage.materializingPersona, 0.0);
      _persona = persona;
      emit(SyniInstallStage.materializingPersona, 1.0);

      emit(SyniInstallStage.loadingEngine, 0.0);
      await _runtime.initialize();
      await _runtime.loadModel(modelPath);
      final version = await _runtime.getVersion() ?? 'unknown';
      emit(SyniInstallStage.loadingEngine, 1.0);

      _state.add(SyniInstalled(
        personaId: persona.id,
        modelPath: modelPath,
        runtimeVersion: version,
      ));
    } on SyniDownloadPaused {
      _state.add(SyniInstallPaused(progress: downloaded));
    } catch (e) {
      _state.add(SyniInstallFailed(reason: e.toString(), cause: e));
      rethrow;
    }
  }

  /// Pauses the model download [install] is running. The bytes so far stay
  /// on disk; [install] then emits [SyniInstallPaused] and returns, and a
  /// later [install] resumes from them. Returns false, doing nothing, when
  /// no download is running (verification and engine load are not paused).
  bool pauseInstall() {
    final s = currentState;
    if (s is! SyniInstalling || s.stage != SyniInstallStage.downloadingModel) {
      return false;
    }
    _installer.pause();
    return true;
  }

  /// Cold-start restore: if the model + tokenizer are already on disk for
  /// [model], bind [persona] and load the engine — no download. Otherwise
  /// leaves state as [SyniNotInstalled] and returns false.
  ///
  /// Idempotent. Safe to call from `initState`. Use this so the screen
  /// doesn't show the Install card with a download warning when the user
  /// has installed before.
  Future<bool> restoreInstallIfReady({
    required SyniPersona persona,
    required SyniModelSpec model,
  }) async {
    if (currentState is SyniInstalled || currentState is SyniInstalling) {
      return isInstalled;
    }
    if (!await _installer.isModelOnDisk(model)) {
      // A download left partway (paused, or cut off in an earlier run)
      // shows as paused, so the host can offer to resume it.
      final partial = await _installer.partialProgress(model);
      if (partial != null && currentState is SyniNotInstalled) {
        _state.add(SyniInstallPaused(progress: partial));
      }
      return false;
    }
    // Files present — install() will skip the download (file exists check)
    // and go straight to engine load.
    try {
      await install(persona: persona, model: model);
    } catch (_) {
      // Failure already emitted SyniInstallFailed; the screen handles it.
    }
    return isInstalled;
  }

  /// Bind a persona without installing a local model.
  ///
  /// Cloud chat only needs a persona + a configured `SyniCloudConfig`;
  /// it doesn't run the on-device engine. Hosts that pick
  /// [SyniExecutionMode.cloudOnly] can call this once instead of
  /// downloading a model just to bind a persona. Local / localFirst
  /// modes still require [install] to have completed (it loads the
  /// engine), and [install] continues to bind the persona itself.
  ///
  /// Idempotent — re-binding the same persona is harmless. Replacing
  /// the persona while a model is installed is allowed; the persona
  /// you bind last is the one chat methods use.
  void bindPersona(SyniPersona persona) {
    _persona = persona;
  }

  /// Free the engine + worker isolate. Keeps the downloaded model on disk —
  /// re-installing reuses it.
  Future<void> uninstall() async {
    await _runtime.dispose();
    _persona = null;
    _state.add(const SyniNotInstalled());
  }

  /// Permanently removes [model] from the device: frees the engine + worker
  /// isolate, then deletes the GGUF and its sibling `tokenizer.json` from
  /// disk, reclaiming the ~1.1 GB the install occupies. Resets [installState]
  /// to [SyniNotInstalled] so a subsequent [install] re-downloads.
  ///
  /// Unlike [uninstall] (which only frees the in-memory engine), this is a
  /// genuine storage-reclaiming delete. Returns the number of bytes freed.
  /// Throws [SyniInstallException] if a model file cannot be removed; the
  /// engine is still disposed and state is left as [SyniNotInstalled] in that
  /// case so the agent isn't stuck.
  Future<int> deleteModel(SyniModelSpec model) async {
    await _runtime.dispose();
    _persona = null;
    try {
      return await _installer.deleteModel(model);
    } finally {
      _state.add(const SyniNotInstalled());
    }
  }

  /// Total on-disk bytes [model]'s install currently occupies (GGUF +
  /// tokenizer), or 0 when nothing is installed. Lets the UI show how much
  /// storage [deleteModel] will reclaim before the user confirms.
  Future<int> installedBytes(SyniModelSpec model) =>
      _installer.installedBytes(model);

  // -------------------------------------------------------------------------
  // Chat
  // -------------------------------------------------------------------------

  /// Run a single chat turn. [hsiContext] is the conditioning payload built
  /// by the host SDK (or null). [mode] picks local vs cloud — see
  /// [SyniExecutionMode].
  ///
  /// V1 note: all modes still require [install] to have completed (it's
  /// where the persona is bound). Allowing pure-cloud-without-local-model
  /// install is a V2 lifecycle change.
  Future<SyniChatResponse> chat(
    String message, {
    Map<String, dynamic>? hsiContext,
    int seed = 0,
    SyniExecutionMode mode = SyniExecutionMode.localFirst,
  }) async {
    final persona = _requirePersona(mode: mode);
    Future<SyniChatResponse> local() =>
        _localChat(persona, message, hsiContext, seed);
    Future<SyniChatResponse> cloud() =>
        _cloudChat(persona, message, hsiContext);
    return _route(mode, local, cloud);
  }

  /// Run an authority-aware Runtime API 2.0 turn on device.
  ///
  /// Cloud V2 routing is intentionally not emulated by flattening policy,
  /// history, and task fields into one string. Until the cloud endpoint accepts
  /// the same contract this method is local-only; existing [chat] remains the
  /// compatible hybrid/cloud API.
  Future<SyniTurnResult> turn(
    SyniTurnRequest request, {
    SyniExecutionMode mode = SyniExecutionMode.localOnly,
  }) async {
    if (mode != SyniExecutionMode.localOnly) {
      throw UnsupportedError(
        'SyniAgent.turn currently supports localOnly. Use chat() for the '
        'legacy cloud contract until cloud Runtime API 2.0 is available.',
      );
    }
    final persona = _requirePersona(mode: mode);
    final capabilities = await _runtime.capabilities();
    if (!capabilities.apiVersions.contains('2.0')) {
      throw UnsupportedError(
        'The installed Syni runtime does not support API 2.0.',
      );
    }

    final runtimeRequest = request.toRuntimeRequest(persona);
    final installed = currentState as SyniInstalled;
    final raw = await _runtime.run(
      runtimeRequest,
      preset: _presetForSchema(
        request.task.responseSchemaId ?? persona.responseSchemaId,
      ),
      seed: request.generation.seed ?? 0,
    );
    return _turnResult(raw, request, persona, installed);
  }

  /// Streaming counterpart to [turn]: emits [SyniTurnDelta]s as the model
  /// writes, then exactly one [SyniTurnFinal] with the same result [turn]
  /// returns. On a slow device the first words arrive as soon as the prompt
  /// has been read, instead of after the whole answer. Local-only, like
  /// [turn]; errors (including a runtime failure envelope) surface as stream
  /// errors.
  ///
  /// Cancelling the subscription stops the generation, so a turn the host
  /// gave up on no longer holds the model. The runtime reports tokens only
  /// once it is writing: a turn cancelled while still reading its prompt
  /// stops at its first token.
  Stream<SyniTurnEvent> turnStream(SyniTurnRequest request) async* {
    final persona = _requirePersona(mode: SyniExecutionMode.localOnly);
    final capabilities = await _runtime.capabilities();
    if (!capabilities.apiVersions.contains('2.0')) {
      throw UnsupportedError(
        'The installed Syni runtime does not support API 2.0.',
      );
    }
    final installed = currentState as SyniInstalled;
    await for (final chunk in _runtime.runStream(
      request.toRuntimeRequest(persona),
      preset: _presetForSchema(
        request.task.responseSchemaId ?? persona.responseSchemaId,
      ),
      seed: request.generation.seed ?? 0,
    )) {
      if (chunk is rt.SyniRuntimeStreamDelta) {
        yield SyniTurnDelta(chunk.text);
      } else if (chunk is rt.SyniRuntimeStreamFinal) {
        yield SyniTurnFinal(
          _turnResult(
            rt.SyniRuntimeResponse.fromJson(chunk.rawJson),
            request,
            persona,
            installed,
          ),
        );
      }
    }
  }

  SyniTurnResult _turnResult(
    rt.SyniRuntimeResponse raw,
    SyniTurnRequest request,
    SyniPersona persona,
    SyniInstalled installed,
  ) {
    final provenance = raw.provenance;
    return SyniTurnResult(
      requestId: raw.requestId ?? request.requestId,
      backend: SyniTurnBackend.local,
      apiVersion: raw.apiVersion,
      finishReason: raw.finishReason,
      answer: raw.answer,
      provenance: provenance == null
          ? null
          : SyniTurnProvenance(
              backend: provenance.backend,
              accelerator: provenance.accelerator,
              runtimeVersion: provenance.runtimeVersion,
              modelId: provenance.modelId,
            ),
      response: SyniChatResponse.fromRuntimeJson(
        raw.rawJson,
        personaId: persona.id,
        runtimeVersion: provenance?.runtimeVersion ?? installed.runtimeVersion,
      ),
    );
  }

  /// Streaming counterpart to [chat]. Emits [SyniChatDelta]s as tokens
  /// arrive, then exactly one [SyniChatFinal].
  Stream<SyniChatEvent> chatStream(
    String message, {
    Map<String, dynamic>? hsiContext,
    int seed = 0,
    SyniExecutionMode mode = SyniExecutionMode.localFirst,
  }) async* {
    final persona = _requirePersona(mode: mode);
    Stream<SyniChatEvent> local() =>
        _localChatStream(persona, message, hsiContext, seed);
    Stream<SyniChatEvent> cloud() =>
        _cloudChatStream(persona, message, hsiContext);
    yield* _routeStream(mode, local, cloud);
  }

  // -------------------------------------------------------------------------
  // Routing
  // -------------------------------------------------------------------------

  Future<SyniChatResponse> _route(
    SyniExecutionMode mode,
    Future<SyniChatResponse> Function() local,
    Future<SyniChatResponse> Function() cloud,
  ) async {
    switch (mode) {
      case SyniExecutionMode.localOnly:
        return local();
      case SyniExecutionMode.cloudOnly:
        if (_cloudClient == null) {
          throw StateError(
              'cloudOnly requested but no SyniCloudConfig injected');
        }
        return cloud();
      case SyniExecutionMode.localFirst:
        try {
          return await local();
        } catch (e) {
          if (_cloudClient == null) rethrow;
          return cloud();
        }
    }
  }

  Stream<SyniChatEvent> _routeStream(
    SyniExecutionMode mode,
    Stream<SyniChatEvent> Function() local,
    Stream<SyniChatEvent> Function() cloud,
  ) async* {
    switch (mode) {
      case SyniExecutionMode.localOnly:
        yield* local();
      case SyniExecutionMode.cloudOnly:
        if (_cloudClient == null) {
          throw StateError(
              'cloudOnly requested but no SyniCloudConfig injected');
        }
        yield* cloud();
      case SyniExecutionMode.localFirst:
        // Probe the local stream; on first-event failure, fall back to cloud.
        // (Mid-stream local failures abort and don't fall back — partial
        // output to the UI shouldn't be retried with a different backend.)
        var producedAny = false;
        try {
          await for (final e in local()) {
            producedAny = true;
            yield e;
          }
          return;
        } catch (e) {
          if (producedAny || _cloudClient == null) rethrow;
          yield* cloud();
        }
    }
  }

  // -------------------------------------------------------------------------
  // Local path (candle runtime)
  // -------------------------------------------------------------------------

  Future<SyniChatResponse> _localChat(
    SyniPersona persona,
    String message,
    Map<String, dynamic>? hsiContext,
    int seed,
  ) async {
    final installed = currentState as SyniInstalled;
    final raw = await _runtime.run(
      rt.SyniRuntimeRequest(
        instruction: _formatInstruction(persona, message),
        hsi: hsiContext,
        schema: persona.responseSchemaId,
      ),
      preset: _presetForSchema(persona.responseSchemaId),
      seed: seed,
    );
    return SyniChatResponse.fromRuntimeJson(
      raw.rawJson,
      personaId: persona.id,
      runtimeVersion: installed.runtimeVersion,
    );
  }

  Stream<SyniChatEvent> _localChatStream(
    SyniPersona persona,
    String message,
    Map<String, dynamic>? hsiContext,
    int seed,
  ) async* {
    final installed = currentState as SyniInstalled;
    final stream = _runtime.runStream(
      rt.SyniRuntimeRequest(
        instruction: _formatInstruction(persona, message),
        hsi: hsiContext,
        schema: persona.responseSchemaId,
      ),
      preset: _presetForSchema(persona.responseSchemaId),
      seed: seed,
    );
    await for (final chunk in stream) {
      if (chunk is rt.SyniRuntimeStreamDelta) {
        yield SyniChatDelta(chunk.text);
      } else if (chunk is rt.SyniRuntimeStreamFinal) {
        yield SyniChatFinal(SyniChatResponse.fromRuntimeJson(
          chunk.rawJson,
          personaId: persona.id,
          runtimeVersion: installed.runtimeVersion,
        ));
      }
    }
  }

  // -------------------------------------------------------------------------
  // Cloud path
  // -------------------------------------------------------------------------

  Future<SyniChatResponse> _cloudChat(
    SyniPersona persona,
    String message,
    Map<String, dynamic>? hsiContext,
  ) {
    return _cloudClient!.chat(
      message: message,
      persona: persona,
      hsiContext: hsiContext,
    );
  }

  Stream<SyniChatEvent> _cloudChatStream(
    SyniPersona persona,
    String message,
    Map<String, dynamic>? hsiContext,
  ) {
    return _cloudClient!.chatStream(
      message: message,
      persona: persona,
      hsiContext: hsiContext,
    );
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  /// Gate for chat methods: always require a bound persona; require an
  /// installed local engine *only* when the request would actually run
  /// on device. Cloud-only chat needs no model — `bindPersona` is
  /// enough — so it skips the install check.
  SyniPersona _requirePersona({required SyniExecutionMode mode}) {
    final p = _persona;
    if (p == null) {
      throw StateError(
        'No persona bound. Call install() (local / localFirst) or '
        'bindPersona() (cloudOnly) first.',
      );
    }
    if (mode != SyniExecutionMode.cloudOnly) {
      if (currentState is! SyniInstalled) {
        throw StateError('Syni is not installed. Call install() first.');
      }
    }
    return p;
  }

  /// V1: prepend the persona's system prompt inline. V2: have the runtime
  /// resolve the persona rather than baking it into the instruction string.
  String _formatInstruction(SyniPersona persona, String userMessage) {
    return '${persona.systemPrompt}\n\nUser: $userMessage';
  }

  rt.SyniPreset _presetForSchema(String schemaId) {
    switch (schemaId) {
      case 'suggestions':
        return rt.SyniPreset.keyboard;
      case 'coach':
        return rt.SyniPreset.coach;
      case 'chat':
      default:
        return rt.SyniPreset.chat;
    }
  }

  /// For testing / shutdown. Closes the state stream and disposes the
  /// underlying runtime.
  Future<void> dispose() async {
    _cloudClient?.close();
    await _runtime.dispose();
    await _state.close();
  }
}
