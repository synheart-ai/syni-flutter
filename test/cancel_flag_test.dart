import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:syni/src/runtime/cancel_flag.dart';

void main() {
  test('a stream calls onCancel after it completes', () async {
    // Why CancelFlag exists: runStream frees the flag when the worker replies,
    // then closes the stream, and closing still runs onCancel.
    final events = <String>[];
    final c = StreamController<int>(onCancel: () => events.add('onCancel'));
    final done = Completer<void>();
    c.stream.listen((_) {}, onDone: done.complete);
    events.add('free');
    await c.close();
    await done.future;
    expect(events, ['free', 'onCancel']);
  });

  test('cancel after free does not touch the freed memory', () {
    final flag = CancelFlag();
    flag.cancel();
    flag.free();
    expect(flag.isFreed, isTrue);
    flag.cancel(); // must be a no-op, not a write
    flag.free(); // and freeing twice is harmless
    expect(() => flag.address, throwsStateError);
  });
}
