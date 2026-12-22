import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:syni/agent.dart';

void main() {
  late Directory dir;
  late HttpServer server;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('syni_dir_test');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    // Serves the path as the file's contents: each model and tokenizer is
    // told apart by what it holds.
    server.listen((req) async {
      final body = req.uri.path.codeUnits;
      req.response.contentLength = body.length;
      req.response.add(body);
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  String base() => 'http://${server.address.host}:${server.port}';

  SyniModelSpec spec(String id, {String? directory}) => SyniModelSpec(
        id: id,
        filename: '$id.gguf',
        downloadUrl: '${base()}/$id.gguf',
        tokenizerUrl: '${base()}/$id/tokenizer.json',
        sha256: '',
        approxBytes: 10,
        directory: directory,
      );

  SyniInstaller installer() => SyniInstaller(modelsDir: () async => dir);

  test('a model without a folder stays where earlier releases put it',
      () async {
    final path =
        await installer().ensureModel(spec('a'), onProgress: (_, __) {});
    expect(path, '${dir.path}/a.gguf');
    expect(File('${dir.path}/tokenizer.json').readAsStringSync(),
        '/a/tokenizer.json');
  });

  test('two models keep their own tokenizer, and delete only their own',
      () async {
    final a = spec('a');
    final b = spec('b', directory: 'b');
    await installer().ensureModel(a, onProgress: (_, __) {});
    final pathB = await installer().ensureModel(b, onProgress: (_, __) {});

    expect(pathB, '${dir.path}/b/b.gguf');
    expect(File('${dir.path}/b/tokenizer.json').readAsStringSync(),
        '/b/tokenizer.json');
    expect(File('${dir.path}/tokenizer.json').readAsStringSync(),
        '/a/tokenizer.json');

    await installer().deleteModel(b);
    expect(await installer().isModelOnDisk(a), isTrue);
    expect(await installer().isModelOnDisk(b), isFalse);
  });

  test('the folder is read from a manifest entry', () {
    final s = SyniModelSpec.fromManifest('x', {
      'filename': 'x.gguf',
      'download_url': 'https://example.com/x.gguf',
      'tokenizer_url': 'https://example.com/tokenizer.json',
      'directory': 'x',
    });
    expect(s.directory, 'x');
  });
}
