import 'package:flutter_test/flutter_test.dart';
import 'package:syni/src/runtime/isolate_worker.dart';
import 'package:syni/src/runtime/syni_runtime.dart';

void main() {
  test('initialize after dispose waits for the old worker to be freed',
      () async {
    final runtime = SyniRuntime(sessionCache: false);
    await runtime.initialize();
    final order = <String>[];
    final disposed = runtime.dispose().then((_) => order.add('disposed'));
    final initialized =
        runtime.initialize().then((_) => order.add('initialized'));
    await Future.wait([disposed, initialized]);
    expect(order, ['disposed', 'initialized']);
    expect(runtime.isInitialized, isTrue);
    await runtime.dispose();
    expect(runtime.isInitialized, isFalse);
  });

  test('concurrent initialize calls share one worker', () async {
    final runtime = SyniRuntime(sessionCache: false);
    await Future.wait([runtime.initialize(), runtime.initialize()]);
    expect(runtime.isInitialized, isTrue);
    await runtime.dispose();
  });

  test('dispose during spawn leaves no worker behind', () async {
    final runtime = SyniRuntime(sessionCache: false);
    final init = runtime.initialize();
    await runtime.dispose();
    await init;
    // initialize finished before dispose took the worker, so it was freed.
    expect(runtime.isInitialized, isFalse);
  });

  test('worker dispose reaches the worker and completes', () async {
    final worker = await SyniRuntimeWorker.spawn();
    await worker.dispose().timeout(const Duration(seconds: 5));
  });
}
