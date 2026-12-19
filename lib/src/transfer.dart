/// Control-transfer requests, transfer results, and transfer buffers.
library;

import 'dart:typed_data';

/// Control request type (the 5-bit type field of bmRequestType).
///
/// `klass` is the USB spec's *class* — spelled `klass` because `class`
/// is a Dart reserved word.
enum UsbRequestType { standard, klass, vendor }

/// Control request recipient (the 5-bit recipient of bmRequestType).
enum UsbRecipient { device, interface, endpoint, other }

/// One control-transfer SETUP request — the 8-byte setup packet in
/// typed form.
final class UsbControlRequest {
  const UsbControlRequest({
    required this.type,
    required this.recipient,
    required this.request,
    this.value = 0,
    this.index = 0,
  });

  final UsbRequestType type;
  final UsbRecipient recipient;

  /// bRequest.
  final int request;

  /// wValue.
  final int value;

  /// wIndex. On Windows, when the recipient is
  /// [UsbRecipient.interface], the low byte must be the interface
  /// number (a WinUSB requirement — violations end the transfer with
  /// an argument error and the device may hang in the status stage).
  final int index;
}

/// Successful completion of an IN transfer.
final class UsbTransferInResult {
  const UsbTransferInResult(this.data, this.actualLength);

  /// The received data, truncated to [actualLength].
  ///
  /// Two channels, two ownerships:
  /// - Default (submitted without a buffer): an owned `Uint8List`,
  ///   yours to keep arbitrarily.
  /// - Lease (submitted with an [UsbBuffer]): the buffer's current
  ///   view (zero copy). Contents stay valid until the buffer's next
  ///   submission or release — copy with `Uint8List.fromList` for
  ///   long-term keeping.
  final Uint8List data;

  /// Number of bytes actually received (below the requested length
  /// when the transfer ended with a short packet).
  final int actualLength;
}

/// A transfer-buffer lease: the explicit channel for zero-copy hot
/// paths.
///
/// State machine `ready → inFlight → ready →(release)→ dead`:
/// - [bytes] is accessible only in the ready state, else `StateError`.
/// - After an IN completion the view is resized to the amount actually
///   received; resubmit using the capacity (or the next frame length)
///   as the submitted length — not the resized view length, which a
///   short packet may leave at a non-multiple of maxPacketSize that
///   gets rejected. Used this way, streaming runs with zero
///   allocations and zero copies.
/// - [release] returns the buffer to the handle-level pool; the object
///   is unusable afterwards. Old view aliases taken earlier keep
///   pointing at pool memory — it stays valid until the handle's
///   `close()` (no crashes, but stale data may be read).
///
/// Allocation is comparatively expensive (a native allocation on first
/// lease), so the intended pattern is allocate-once and reuse in a
/// loop. A buffer belongs to the whole `UsbDeviceHandle` and can be
/// used across that device's endpoints. Dropping an unreleased buffer
/// occupies its slot until close (Debug-mode closes report the leaked
/// amount).
abstract base class UsbBuffer {
  /// The current view (length resized by the most recent IN
  /// completion, or restored explicitly via [resetLength]).
  /// Stability contract: within one ready state this getter returns
  /// the same object — the zero-copy identity check in submit relies
  /// on it. `StateError` while in flight or after [release]. Writing
  /// into the view prepares OUT data (`submit(buf.bytes, buffer:
  /// buf)` for zero-copy) — the sent length defaults to the current
  /// view length; an explicit
  /// `length` to `submit` sends a prefix (bounded by the capacity;
  /// longer frames still need [resetLength] first — the view is the
  /// only write surface). After an IN shortens the view, restore it
  /// with [resetLength] before writing again.
  Uint8List get bytes;

  /// Allocated capacity in bytes — the upper bound of any submitted
  /// length. Always equal to the length requested from
  /// `allocateBuffer` (physical slots may be larger by an
  /// implementation's reuse policy; not observable).
  int get capacity;

  /// Explicitly restores the view length to [length] (must be ≤
  /// [capacity], else `StateError`).
  ///
  /// Legal only in the ready state; does not transition the state
  /// machine. Use it for mixed-direction reuse: after an IN short
  /// packet truncates the view, the view is the only write surface and
  /// longer frames cannot be written until reset — `resetLength`, then
  /// `setAll`, then submit restores full-capacity use.
  void resetLength(int length);

  /// Whether transfers reach kernel DMA directly (no kernel→user
  /// copy): true on macOS, Windows, and Linux with mmap enabled; false
  /// on Linux without mmap (harvesting takes one extra kernel copy —
  /// the only false case). Even `false` saves the user-space copy on
  /// every platform.
  bool get isZeroCopy;

  /// Returns the buffer to the pool (legal only in the ready state).
  /// Every member access afterwards throws `StateError`; calling while
  /// in flight also throws — during flight the buffer is not yours,
  /// and streaming-loop cleanup must happen after the `await`.
  ///
  /// **release does not free memory** — it merely returns the slot to
  /// the pool for reuse; pool memory is reclaimed as a whole at
  /// `handle.close()`.
  void release();
}

/// Snapshot of the handle-level pool state (the return shape of
/// `UsbDeviceHandle.bufferStats` — production-time leak observability
/// for long-running processes, without waiting for the close
/// postmortem).
final class UsbBufferStats {
  const UsbBufferStats({
    required this.leasedCount,
    required this.poolBytes,
    required this.freeSlots,
  });

  /// Buffers currently leased out (not returned).
  final int leasedCount;

  /// Total bytes of the pool (sum of allocated physical slots; never
  /// shrinks before close — there is no shrink path).
  final int poolBytes;

  /// Returned slots available for leasing.
  final int freeSlots;
}
