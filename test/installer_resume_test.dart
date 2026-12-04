import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:syni/agent.dart';

/// A model server that can cut the connection partway, ignore `Range`, or
/// answer an error, to check that an interrupted download resumes instead of
/// starting over.
class _ModelServer {
  _ModelServer(this.model);

  final List<int> model;
  final tokenizer = '{"tokenizer": true}'.codeUnits;
  late final HttpServer _server;

  /// Cut the model response after this many bytes, for this many requests.
  int cutAfter = 0;
  int cutsLeft = 0;
  bool ignoreRange = false;

  /// Send the model in 16 KB pieces this far apart, so a test can act
  /// mid-download.
  Duration? trickle;
  int? failWithStatus;
  final rangeHeaders = <String?>[];

  String get base => 'http://${_server.address.host}:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    if (req.uri.path == '/tokenizer.json') {
      res.contentLength = tokenizer.length;
      res.add(tokenizer);
      await res.close();
      return;
    }
    final range = req.headers.value(HttpHeaders.rangeHeader);
    rangeHeaders.add(range);
    if (failWithStatus != null) {
      res.statusCode = failWithStatus!;
      await res.close();
      return;
    }
    var start = 0;
    if (range != null && !ignoreRange) {
      start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${model.length - 1}/${model.length}',
      );
    }
    final body = model.sublist(start);
    res.contentLength = body.length;
    if (cutsLeft > 0) {
      cutsLeft--;
      // Send the headers and part of the body, then drop the connection,
      // the way a suspended app's socket goes away.
      final socket = await res.detachSocket();
      socket.add(body.sublist(0, min(cutAfter, body.length)));
      await socket.flush();
      socket.destroy();
      return;
    }
    final gap = trickle;
    if (gap == null) {
      res.add(body);
      await res.close();
      return;
    }
    try {
      for (var i = 0; i < body.length; i += 16 * 1024) {
        res.add(body.sublist(i, min(i + 16 * 1024, body.length)));
        await res.flush();
        await Future<void>.delayed(gap);
      }
      await res.close();
    } catch (_) {
      // The client went away (paused).
    }
  }
}

void main() {
  late Directory dir;
  late _ModelServer server;
  final model = List<int>.generate(300 * 1024, (i) => (i * 31 + 7) % 256);
  final modelSha = sha256.convert(model).toString();

  SyniModelSpec spec({String? sha}) => SyniModelSpec(
        id: 'test-model',
        filename: 'test-model.gguf',
        downloadUrl: '${server.base}/model.gguf',
        tokenizerUrl: '${server.base}/tokenizer.json',
        sha256: sha ?? modelSha,
        approxBytes: model.length,
      );

  SyniInstaller installer({int maxAttempts = 5}) => SyniInstaller(
        modelsDir: () async => dir,
        maxAttempts: maxAttempts,
        backoff: (_) => Duration.zero,
        idleTimeout: const Duration(seconds: 5),
      );

  File modelFile() => File('${dir.path}/test-model.gguf');
  File partFile() => File('${dir.path}/test-model.gguf.part');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('syni_install_test');
    server = _ModelServer(model);
    await server.start();
  });

  tearDown(() async {
    await server.stop();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('a clean download lands in place, verified, with no partial left',
      () async {
    final path = await installer().ensureModel(spec(), onProgress: (_, __) {});
    expect(path, modelFile().path);
    expect(modelFile().readAsBytesSync(), model);
    expect(partFile().existsSync(), isFalse);
    expect(server.rangeHeaders, [null]);
  });

  test('a cut connection resumes from the bytes already on disk', () async {
    server
      ..cutAfter = 100 * 1024
      ..cutsLeft = 1;
    final progress = <double>[];

    await installer().ensureModel(spec(), onProgress: (stage, p) {
      if (stage == SyniInstallStage.downloadingModel) progress.add(p);
    });

    expect(modelFile().readAsBytesSync(), model);
    expect(server.rangeHeaders.first, isNull);
    expect(server.rangeHeaders.last, 'bytes=${100 * 1024}-',
        reason: 'the retry asks only for the rest');
    expect(server.rangeHeaders, hasLength(2));
    // After the cut, progress picks up where it was, not from 0.
    final afterCut = progress.skipWhile((p) => p < 0.3).toList();
    expect(afterCut.where((p) => p < 0.3), isEmpty);
  });

  test('a server that ignores Range still gives a correct file', () async {
    server
      ..ignoreRange = true
      ..cutAfter = 50 * 1024
      ..cutsLeft = 1;
    await installer().ensureModel(spec(), onProgress: (_, __) {});
    expect(modelFile().readAsBytesSync(), model);
  });

  test('an install that runs out of attempts keeps its partial for next time',
      () async {
    server
      ..cutAfter = 60 * 1024
      ..cutsLeft = 2;
    await expectLater(
      installer(maxAttempts: 2).ensureModel(spec(), onProgress: (_, __) {}),
      throwsA(isA<SyniInstallException>()),
    );
    expect(modelFile().existsSync(), isFalse,
        reason: 'a partial download never looks installed');
    expect(partFile().lengthSync(), greaterThan(0));

    // The next launch picks up where it stopped.
    server.rangeHeaders.clear();
    await installer().ensureModel(spec(), onProgress: (_, __) {});
    expect(server.rangeHeaders.first, startsWith('bytes='));
    expect(modelFile().readAsBytesSync(), model);
  });

  test('a checksum mismatch deletes the file and its partial', () async {
    await expectLater(
      installer().ensureModel(spec(sha: 'deadbeef'), onProgress: (_, __) {}),
      throwsA(isA<SyniInstallException>()
          .having((e) => e.message, 'message', contains('SHA-256'))),
    );
    expect(modelFile().existsSync(), isFalse);
    expect(partFile().existsSync(), isFalse);
  });

  test('a 404 fails at once, without retrying', () async {
    server.failWithStatus = 404;
    await expectLater(
      installer().ensureModel(spec(), onProgress: (_, __) {}),
      throwsA(isA<SyniInstallException>()
          .having((e) => e.message, 'message', contains('HTTP 404'))),
    );
    expect(server.rangeHeaders, hasLength(1));
  });

  test('a 503 is retried', () async {
    server.failWithStatus = 503;
    await expectLater(
      installer(maxAttempts: 3).ensureModel(spec(), onProgress: (_, __) {}),
      throwsA(isA<SyniInstallException>()),
    );
    expect(server.rangeHeaders, hasLength(3));
  });

  test('deleteModel also removes a partial download', () async {
    partFile().writeAsBytesSync([1, 2, 3]);
    await installer().deleteModel(spec());
    expect(partFile().existsSync(), isFalse);
  });

  test('pause stops the download, keeps its bytes, and install resumes',
      () async {
    server.trickle = const Duration(milliseconds: 20);
    final i = installer();
    var started = false;
    final run = i.ensureModel(spec(), onProgress: (stage, p) {
      if (!started && p > 0.1) {
        started = true;
        i.pause();
      }
    });
    await expectLater(run, throwsA(isA<SyniDownloadPaused>()));
    expect(modelFile().existsSync(), isFalse);
    final kept = partFile().lengthSync();
    expect(kept, greaterThan(0));
    expect(await i.partialProgress(spec()), greaterThan(0));

    server
      ..trickle = null
      ..rangeHeaders.clear();
    final resumed = <double>[];
    await i.ensureModel(spec(), onProgress: (stage, p) {
      if (stage == SyniInstallStage.downloadingModel) resumed.add(p);
    });
    expect(resumed.first, greaterThan(0),
        reason: 'the bar starts where the pause left it');
    expect(server.rangeHeaders.first, 'bytes=$kept-',
        reason: 'resuming asks only for the rest');
    expect(modelFile().readAsBytesSync(), model);
    expect(await i.partialProgress(spec()), isNull);
  });

  test('pause with no download running changes nothing', () async {
    final i = installer()..pause();
    await i.ensureModel(spec(), onProgress: (_, __) {});
    expect(modelFile().readAsBytesSync(), model);
  });
}
