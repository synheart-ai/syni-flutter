import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'syni_install_state.dart';
import 'syni_model_spec.dart';

/// Downloads + verifies a model (GGUF + its `tokenizer.json` sibling). Emits
/// progress via the supplied callback. Returns the final on-disk model path.
///
/// Downloads are resumable. Bytes land in `<file>.part`, and only a complete
/// file is renamed into place, so a partial download never looks installed.
/// When the connection drops (the screen turns off and the OS suspends the
/// app, the network changes, the app is killed), the next attempt asks the
/// server for the rest with an HTTP `Range` request instead of starting over.
/// Only a file that fails SHA-256 verification is thrown away.
class SyniInstaller {
  SyniInstaller({
    http.Client Function()? clientFactory,
    Future<Directory> Function()? modelsDir,
    this.maxAttempts = 5,
    Duration Function(int attempt)? backoff,
    this.idleTimeout = const Duration(seconds: 60),
  })  : _clientFactory = clientFactory ?? http.Client.new,
        _modelsDirOverride = modelsDir,
        _backoff = backoff ?? _defaultBackoff;

  final http.Client Function() _clientFactory;
  final Future<Directory> Function()? _modelsDirOverride;
  final Duration Function(int attempt) _backoff;

  /// Attempts per file before an interrupted download is reported as failed.
  /// Each attempt resumes from the bytes already on disk.
  final int maxAttempts;

  /// How long the stream may go without data before the attempt is treated
  /// as interrupted (a suspended app's socket can stall rather than close).
  final Duration idleTimeout;

  static Duration _defaultBackoff(int attempt) =>
      Duration(seconds: 2 * attempt);

  bool _paused = false;
  http.Client? _activeClient;

  /// Stops the download [ensureModel] is running. The bytes already on disk
  /// are kept, and [ensureModel] then throws [SyniDownloadPaused]; calling
  /// it again resumes from them. Does nothing once the download is over
  /// (verification and engine load run to the end).
  void pause() {
    _paused = true;
    _activeClient?.close();
  }

  /// How much of [spec]'s download is on disk but not finished, as a share
  /// of the whole in `[0.0, 1.0)`; null when no partial download is there.
  /// Measured against [SyniModelSpec.approxBytes], so it is approximate.
  Future<double?> partialProgress(SyniModelSpec spec) async {
    final dir = await _dirFor(spec);
    if (File('${dir.path}/${spec.filename}').existsSync()) return null;
    final part = File('${dir.path}/${spec.filename}$_partSuffix');
    if (!part.existsSync()) return null;
    final have = part.lengthSync();
    if (spec.approxBytes <= 0) return 0.0;
    // Same scale as ensureModel's progress: the model is the first 95%.
    return (have / spec.approxBytes).clamp(0.0, 0.99) * 0.95;
  }

  /// The folder [spec]'s files live in: its own [SyniModelSpec.directory]
  /// inside the models folder, or the models folder itself when it has none.
  /// Each model's `tokenizer.json` keeps the same name, so two models in one
  /// folder share it, and deleting one breaks the other.
  Future<Directory> _dirFor(SyniModelSpec spec) async {
    final root = await _modelsDir();
    final sub = spec.directory;
    if (sub == null || sub.isEmpty) return root;
    final dir = Directory('${root.path}/$sub');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// Where downloaded models live on the local filesystem.
  ///
  /// V1 uses the app's documents directory. V2 should move to the core
  /// runtime's encrypted cache directory so models inherit the same
  /// at-rest encryption as artifacts.
  Future<Directory> _modelsDir() async {
    final override = _modelsDirOverride;
    if (override != null) return override();
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/synheart_syni_models');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// Whether the GGUF model + its sibling `tokenizer.json` are already on
  /// disk for the given spec. Used by the cold-start restore path so the
  /// screen can skip the download UX when nothing actually needs downloading.
  Future<bool> isModelOnDisk(SyniModelSpec spec) async {
    final dir = await _dirFor(spec);
    final modelFile = File('${dir.path}/${spec.filename}');
    final tokenizerFile = File('${dir.path}/tokenizer.json');
    return modelFile.existsSync() && tokenizerFile.existsSync();
  }

  /// Returns the on-disk path the GGUF would live at — does NOT touch the
  /// filesystem. Pair with [isModelOnDisk] to drive a "load only, skip
  /// download" flow.
  Future<String> modelPathFor(SyniModelSpec spec) async {
    final dir = await _dirFor(spec);
    return '${dir.path}/${spec.filename}';
  }

  /// Total on-disk bytes occupied by [spec]'s model files (the GGUF plus its
  /// sibling `tokenizer.json`). Returns 0 when nothing is installed. Useful
  /// for telling the user how much storage a delete will reclaim.
  Future<int> installedBytes(SyniModelSpec spec) async {
    final dir = await _dirFor(spec);
    var total = 0;
    for (final file in [
      File('${dir.path}/${spec.filename}'),
      File('${dir.path}/tokenizer.json'),
    ]) {
      if (file.existsSync()) {
        try {
          total += file.lengthSync();
        } catch (_) {}
      }
    }
    return total;
  }

  /// Permanently deletes [spec]'s model files from disk — the GGUF and its
  /// sibling `tokenizer.json` — reclaiming the ~1.1 GB the install occupies.
  ///
  /// Returns the number of bytes actually freed. Idempotent: deleting when
  /// nothing is on disk is a no-op that returns 0. Throws
  /// [SyniInstallException] if a file exists but cannot be removed.
  ///
  /// This is the real counterpart to [ensureModel] — `SyniAgent.uninstall()`
  /// only frees the in-memory engine and leaves the download on disk.
  Future<int> deleteModel(SyniModelSpec spec) async {
    final dir = await _dirFor(spec);
    final freed = await installedBytes(spec);
    for (final file in [
      File('${dir.path}/${spec.filename}'),
      File('${dir.path}/tokenizer.json'),
      File('${dir.path}/${spec.filename}$_partSuffix'),
      File('${dir.path}/tokenizer.json$_partSuffix'),
    ]) {
      if (file.existsSync()) {
        try {
          file.deleteSync();
        } catch (e) {
          throw SyniInstallException(
            'failed to delete model file ${file.path}: $e',
          );
        }
      }
    }
    return freed;
  }

  /// Returns the path to the model file. Downloads the GGUF and its sibling
  /// `tokenizer.json` if not already on disk. Calls [onProgress] with the
  /// bytes-downloaded fraction.
  ///
  /// The candle backend resolves the tokenizer as a `tokenizer.json` sibling
  /// of the GGUF, so both land in the same directory.
  Future<String> ensureModel(
    SyniModelSpec spec, {
    required void Function(SyniInstallStage, double) onProgress,
  }) async {
    _paused = false;
    final dir = await _dirFor(spec);
    final path = '${dir.path}/${spec.filename}';
    final file = File(path);

    if (!file.existsSync()) {
      // A resumed download starts the bar where it stopped, not at 0 until
      // the server's first reply.
      onProgress(
        SyniInstallStage.downloadingModel,
        await partialProgress(spec) ?? 0.0,
      );
      await _download(
        spec.downloadUrl,
        file,
        onProgress: (p) {
          // Reserve the last 5% of the download bar for the tokenizer.
          onProgress(SyniInstallStage.downloadingModel, p * 0.95);
        },
      );
    }

    // tokenizer.json must sit next to the GGUF for the candle backend.
    final tokenizerFile = File('${dir.path}/tokenizer.json');
    if (!tokenizerFile.existsSync()) {
      await _download(
        spec.tokenizerUrl,
        tokenizerFile,
        onProgress: (p) {
          onProgress(SyniInstallStage.downloadingModel, 0.95 + p * 0.05);
        },
      );
    }
    onProgress(SyniInstallStage.downloadingModel, 1.0);

    if (spec.sha256.isNotEmpty) {
      onProgress(SyniInstallStage.verifyingModel, 0.0);
      final actual = await _sha256(file);
      onProgress(SyniInstallStage.verifyingModel, 1.0);
      if (actual.toLowerCase() != spec.sha256.toLowerCase()) {
        // Discard the corrupted file (and any leftover partial) so the next
        // attempt downloads from scratch. This is the only case that does.
        for (final f in [file, File('$path$_partSuffix')]) {
          try {
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }
        throw SyniInstallException(
          'model SHA-256 mismatch: expected ${spec.sha256}, got $actual',
        );
      }
    }

    return path;
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  static const _partSuffix = '.part';

  /// Downloads [url] into [outFile], resuming from `<outFile>.part` when an
  /// earlier attempt was cut off. Retries an interrupted transfer up to
  /// [maxAttempts] times, each time from where it stopped. The file is
  /// renamed into place only once every byte has arrived.
  Future<void> _download(
    String url,
    File outFile, {
    required void Function(double) onProgress,
  }) async {
    final part = File('${outFile.path}$_partSuffix');
    Object? lastError;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      if (_paused) throw const SyniDownloadPaused();
      try {
        await _downloadOnce(url, part, onProgress);
        if (outFile.existsSync()) outFile.deleteSync();
        part.renameSync(outFile.path);
        onProgress(1.0);
        return;
      } on _Interrupted catch (e) {
        // Closing the connection to pause lands here too.
        if (_paused) throw const SyniDownloadPaused();
        lastError = e;
        if (attempt < maxAttempts) {
          await Future<void>.delayed(_backoff(attempt));
        }
      }
    }
    throw SyniInstallException(
      'model download interrupted after $maxAttempts attempts '
      '(the partial download is kept and resumes next time): $lastError',
    );
  }

  /// One attempt: asks for the bytes after what [part] already holds and
  /// appends them. Throws [_Interrupted] for anything worth retrying (a cut
  /// connection, a stalled stream, a short read, a 5xx) and
  /// [SyniInstallException] for anything that is not.
  Future<void> _downloadOnce(
    String url,
    File part,
    void Function(double) onProgress,
  ) async {
    final have = part.existsSync() ? part.lengthSync() : 0;
    final req = http.Request('GET', Uri.parse(url));
    if (have > 0) req.headers['Range'] = 'bytes=$have-';
    final client = _clientFactory();
    _activeClient = client;
    try {
      final res = await client.send(req).timeout(idleTimeout);
      final int start;
      final int? total;
      switch (res.statusCode) {
        case 206 when have > 0:
          final range = _parseContentRange(res.headers['content-range']);
          if (range == null || range.start != have) {
            // The server answered a different range than we asked for: the
            // partial file cannot be trusted to line up. Start over.
            _deleteQuietly(part);
            throw _Interrupted(
              'unexpected range ${res.headers['content-range']}',
            );
          }
          start = have;
          total = range.total ??
              (res.contentLength == null ? null : have + res.contentLength!);
        case 200:
          // Either a fresh download or a server that ignored the Range header:
          // either way the body is the whole file.
          start = 0;
          total = res.contentLength;
        case 416:
          // What we hold is not a prefix the server recognises.
          _deleteQuietly(part);
          throw _Interrupted('range not satisfiable; restarting');
        case 408 || 425 || 429 || >= 500:
          throw _Interrupted('HTTP ${res.statusCode}');
        default:
          throw SyniInstallException(
            'model download HTTP ${res.statusCode} for $url',
          );
      }

      final sink = part.openWrite(
        mode: start == 0 ? FileMode.write : FileMode.append,
      );
      var received = start;
      if (total != null && total > 0) onProgress(received / total);
      try {
        await for (final chunk in res.stream.timeout(idleTimeout)) {
          if (_paused) throw _Interrupted('paused');
          sink.add(chunk);
          received += chunk.length;
          if (total != null && total > 0) onProgress(received / total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (total != null && received < total) {
        // The stream ended early without an error: a suspended or dropped
        // connection. Keep what arrived and resume from it.
        throw _Interrupted('stream ended at $received of $total bytes');
      }
      if (total != null && received > total) {
        _deleteQuietly(part);
        throw _Interrupted('received $received bytes, expected $total');
      }
    } on SocketException catch (e) {
      throw _Interrupted(e);
    } on HttpException catch (e) {
      throw _Interrupted(e);
    } on http.ClientException catch (e) {
      throw _Interrupted(e);
    } on TimeoutException catch (e) {
      throw _Interrupted(e);
    } finally {
      if (identical(_activeClient, client)) _activeClient = null;
      client.close();
    }
  }

  static void _deleteQuietly(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
  }

  /// Parses `bytes <start>-<end>/<total>` (total may be `*`).
  static ({int start, int? total})? _parseContentRange(String? header) {
    if (header == null) return null;
    final m = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(header.trim());
    if (m == null) return null;
    return (
      start: int.parse(m.group(1)!),
      total: m.group(3) == '*' ? null : int.parse(m.group(3)!),
    );
  }

  Future<String> _sha256(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }
}

class SyniInstallException implements Exception {
  SyniInstallException(this.message);
  final String message;

  @override
  String toString() => 'SyniInstallException: $message';
}

/// Thrown by [SyniInstaller.ensureModel] when [SyniInstaller.pause] stopped
/// the download. The partial download is kept.
class SyniDownloadPaused implements Exception {
  const SyniDownloadPaused();

  @override
  String toString() => 'SyniDownloadPaused';
}

/// An attempt that was cut off and can be resumed.
class _Interrupted implements Exception {
  _Interrupted(this.cause);
  final Object cause;

  @override
  String toString() => '$cause';
}
