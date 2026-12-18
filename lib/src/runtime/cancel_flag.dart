import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// A native `int32` the worker isolate polls to stop a streaming run.
///
/// The stream's `onCancel` sets it, and Dart calls `onCancel` even after the
/// stream completes normally, because closing a stream cancels its
/// subscription. By then the run has replied and the flag is freed, so a plain
/// `pointer.value = 1` writes into freed native memory and corrupts the heap.
/// [cancel] after [free] does nothing instead.
class CancelFlag {
  CancelFlag() : _pointer = calloc<Int32>();

  Pointer<Int32>? _pointer;

  /// Address handed to the worker isolate. Valid until [free].
  int get address {
    final p = _pointer;
    if (p == null) throw StateError('CancelFlag used after free');
    return p.address;
  }

  /// Whether [free] has run.
  bool get isFreed => _pointer == null;

  /// Asks the worker to stop. A no-op once freed.
  void cancel() {
    final p = _pointer;
    if (p != null) p.value = 1;
  }

  /// Releases the native memory. Safe to call more than once.
  void free() {
    final p = _pointer;
    if (p == null) return;
    _pointer = null;
    calloc.free(p);
  }
}
