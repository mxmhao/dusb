/// Owned copy-out for the default data channel (sole consumer:
/// transfer_registry): one libc memcpy into freshly malloc'd memory,
/// delivered as a writable [Uint8List] view with a finalizer that frees
/// it (replaces per-delivery `Uint8List.fromList`, which costs both a
/// Dart-heap LOS allocation triggering old-gen GC and an element-wise
/// VM copy).
///
/// Allocation and free bind the in-process CRT (posix = libc, Windows =
/// ucrtbase). **Do not** switch to package:ffi `calloc`: its Windows
/// path is CoTaskMemAlloc plus a Dart byte-zeroing loop — a cross-heap
/// mismatch with ucrt `free`, and the zeroing is exactly the
/// element-wise cost this module exists to avoid.
library;

import 'dart:ffi';
import 'dart:typed_data';

/// libc malloc (CRT symbol; paired with [_free]).
@Native<Pointer<Void> Function(IntPtr)>(symbol: 'malloc')
external Pointer<Void> _malloc(int size);

/// libc free (in-process symbol binding). Its [Native.addressOf]
/// pointer feeds the `asTypedList` `finalizer:` parameter — the native
/// finalizer channel for typed-list-backed memory (`NativeFinalizer`
/// `.attach` does not take a typed-data `Finalizable` here).
@Native<Void Function(Pointer<Void>)>(symbol: 'free')
external void _free(Pointer<Void> ptr);

/// libc memcpy.
@Native<Void Function(Pointer<Void>, Pointer<Void>, IntPtr)>(symbol: 'memcpy')
external void _memcpy(Pointer<Void> dst, Pointer<Void> src, int n);

/// Native function pointer of [_free] for the finalizer channel
/// (top-level lazy — the symbol resolves only on first touch).
final Pointer<NativeFunction<Void Function(Pointer<Void>)>> _freePointer =
    Native.addressOf(_free);

/// Owned copy-out for the default channel (exactly one copy): one
/// memcpy into **fresh non-pooled memory** (the callee gets an exclusive
/// buffer; the finalizer owns its lifetime), delivered as an ordinary
/// writable [Uint8List] view (interface and bytes unchanged).
///
/// Precondition: [n] >= 1 (call sites guarantee it — the `n == 0`
/// success path early-returns before reaching here; the partialData
/// path gates on `partialLength > 0`). Allocation failure (ENOMEM)
/// throws — no added defense (same surfaced shape as package:ffi
/// `calloc`).
Uint8List ownedCopyOut(Pointer<Uint8> staging, int n) {
  final dst = _malloc(n);
  if (dst.address == 0) {
    throw ArgumentError(
      'cannot allocate $n bytes for the owned copy-out (ENOMEM)',
    );
  }
  _memcpy(dst, staging.cast(), n);
  return dst.cast<Uint8>().asTypedList(n, finalizer: _freePointer, token: dst);
}
