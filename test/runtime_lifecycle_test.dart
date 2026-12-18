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
    final init = expectLater(
      runtime.initialize(),
      throwsA(isA<SyniRuntimeError>()),
    );
    await runtime.dispose();
    // The later dispose wins: the spawn it took over is freed.
    await init;
    expect(runtime.isInitialized, isFalse);
  });

  test('initialize racing a dispose of its spawn ends with a live worker',
      () async {
    final runtime = SyniRuntime(sessionCache: false);
    // A spawns; D takes that spawn over; B comes after D.
    final a = expectLater(
      runtime.initialize(),
      throwsA(isA<SyniRuntimeError>()),
    );
    final d = runtime.dispose();
    final b = runtime.initialize();
    await Future.wait([a, d, b]);
    final w = runtime.workerForTesting;
    expect(w, isNotNull);
    expect(w!.isDisposed, isFalse);
    await runtime.dispose();
  });

  test('worker dispose confirms the engine was freed', () async {
    final worker = await SyniRuntimeWorker.spawn();
    await worker.dispose().timeout(const Duration(seconds: 5));
    expect(worker.engineFreed, isTrue);
    await worker.freed.timeout(const Duration(seconds: 1));
  });

  test('a stream started after dispose fails as disposed', () async {
    final worker = await SyniRuntimeWorker.spawn();
    await worker.dispose();
    expect(worker.runStream(2, 0, '{}').drain<void>(), throwsStateError);
  });

  test('worker dispose reaches the worker and completes', () async {
    final worker = await SyniRuntimeWorker.spawn();
    await worker.dispose().timeout(const Duration(seconds: 5));
  });
}
