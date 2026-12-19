/// Handle-level buffer pool + the UsbBuffer state machine.
///
/// The pool is anchored to [UsbDeviceHandle] (Linux mmap binds the fd, so
/// it is inherently per-device; close is the only reclamation point;
/// endpoints are lightweight views and cannot hold the pool). Memory is
/// never freed before close — old views never dangle, so "use after
/// release" degrades to reading stale data. release() only returns a
/// buffer to the free-list for re-leasing (reuse pairing is best-fit;
/// physical slot differences are unobservable — capacity ≡ requested
/// length always holds).
///
/// State machine: ready → (submit) → inFlight → (completion, any outcome)
/// → ready → (release) → dead. While inFlight, `bytes` / `release()` /
/// `resetLength` throw StateError synchronously; once dead, all member
/// access throws. The completion callback advances the state whether or
/// not the Future is awaited — the reason the registry holds a buffer
/// reference.
///
/// These types are not exported by `package:dusb/dusb.dart` (the public API
/// has zero backend / pool concepts); the public names exist for in-library
/// cross-file collaboration only.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as ffi;

import 'debug_hints.dart';
import 'transfer.dart';

/// Buffer state machine (pool reclamation after close:
/// [BufferPool.closed]).
enum _BufState { ready, inFlight, dead }

/// Physical slot factory (the contract type for backend-injected native
/// allocation): returned slots carry their own disposal closure (calloc
/// family = `free`; Linux mmap family = `munmap(addr, len)` — disposal is
/// a property of the slot, not of the pool).
typedef PoolSlotFactory = PoolSlot Function(int length);

/// Physical slot (native memory + physical size; unobservable externally —
/// capacity ≡ requested length).
final class PoolSlot {
  PoolSlot(this.pointer, this.size, {required this.dispose});

  final Pointer<Uint8> pointer;

  /// Slot size in bytes (≥ leased capacity; summed into the pool's
  /// poolBytes stat).
  final int size;

  /// Disposal action (invoked per slot by the [BufferPool.reclaim] full
  /// teardown) — an allocation-side closure: calloc family
  /// `free(pointer)`; Linux mmap family `munmap(pointer, size)`.
  final void Function() dispose;
}

/// Per-device-handle pool (library-internal; one per opened device, hanging
/// off [UsbDeviceHandle]).
final class BufferPool {
  BufferPool({required this.zeroCopy, PoolSlotFactory? slotFactory})
    : _slotFactory = slotFactory ?? _defaultSlotFactory;

  /// First-lease allocator: backend-injected (contract
  /// `BackendDeviceHandle.bufferSlotFactory` — the Linux mmap DMA region)
  /// or default calloc.
  static PoolSlot _defaultSlotFactory(int length) {
    final pointer = ffi.calloc<Uint8>(length);
    return PoolSlot(pointer, length, dispose: () => ffi.calloc.free(pointer));
  }

  final PoolSlotFactory _slotFactory;

  /// Kernel DMA direct (the value source of `UsbBuffer.isZeroCopy`; the
  /// platform spread enters via the contract capability bit
  /// `BackendDeviceHandle.bufferDmaDirect`): macOS malloc pages locked via
  /// IOMemoryDescriptor = true; Windows MDL direct I/O = true; Linux =
  /// probed at open via `USBDEVFS_CAP_MMAP` (mmap DMA pool + true when
  /// set, malloc + false otherwise); the fake backend defaults to false.
  final bool zeroCopy;

  final List<PoolSlot> _slots = [];
  final List<PoolSlot> _free = [];
  final List<PooledBuffer> _leased = [];
  bool _closed = false;

  /// The pool was reclaimed by handle close (buffer member access throws
  /// StateError afterwards).
  bool get closed => _closed;

  /// Current pool stats snapshot (observable in production — leaks need
  /// not wait for a close post-mortem; poolBytes never shrinks before
  /// close: there is no contraction path).
  UsbBufferStats get stats => UsbBufferStats(
    leasedCount: _leased.length,
    poolBytes: _slots.fold(0, (a, s) => a + s.size),
    freeSlots: _free.length,
  );

  /// Lease (capacity and initial view length = the requested length).
  /// best-fit reuse: lease out the smallest free physical slot that fits,
  /// truncated — the library-side counter to variable-length frame
  /// proliferation; if none fits, allocate native memory once on first
  /// lease (allocation is comparatively expensive — allocate once and
  /// reuse in a loop).
  PooledBuffer allocate(int length) {
    if (_closed) {
      throw StateError(
        'dusb: handle is closed, the pool is reclaimed; no further allocation',
      );
    }
    if (length < 1) {
      throw RangeError.value(
        length,
        'length',
        'buffer capacity must be positive (a zero-capacity buffer is rejected on both submit directions; no usable face)',
      );
    }
    final slot = _takeSlot(length);
    final buffer = PooledBuffer._(this, slot, length);
    _leased.add(buffer);
    return buffer;
  }

  /// Internal slot borrowing (pooled default-channel staging): staging for
  /// default owned-copy transfers (`buffer == null` submissions) borrows a
  /// pool slot instead of a raw per-URB calloc — on Linux, mmap slots let
  /// the kernel reap without a `copy_to_user` pass; on all platforms it
  /// removes the per-URB large calloc/free. Shares the free-list with user
  /// leases (best-fit); never enters `_leased` — stats keep `leasedCount`
  /// user-only so internal slots do not pollute leak checks. Single return
  /// point = [TransferRegistry.settle], the same point the old calloc free
  /// ran: completion side, after the assembly copy-out; every finalization
  /// path passes through settle, so the buffer stays held until the kernel
  /// completes.
  ///
  /// Slot-factory failures (e.g. the Linux mmap family hitting the usbfs
  /// `usbfs_memory_mb` global limit) are NOT rethrown — any factory
  /// exception falls back to a default calloc slot and the transfer
  /// completes as usual: the convenience layer gains no new failure path
  /// for a performance feature. Fallback slots enter the pool like any
  /// other (later reuse / reclaim disposal).
  InternalStagingSlot borrowStaging(int length) {
    assert(
      length >= 1,
      'internal staging length is always positive (ZLP takes the calloc dummy buffer)',
    );
    if (_closed) {
      // Unreachable-defense: submission entries all carry a freeze guard
      // (close freezes on initiation) and close finalizes in-flight
      // transfers before reclaiming the pool — reaching here means an
      // orchestration bug, so blow up. Deliberately asymmetric with
      // returnToPool's silent no-op: throwing on the teardown path is more
      // dangerous than swallowing the accident.
      throw StateError(
        'dusb: handle is closed, the pool is reclaimed; no further allocation',
      );
    }
    late final PoolSlot slot;
    try {
      slot = _takeSlot(length);
    } catch (_) {
      slot = _defaultSlotFactory(length);
      _slots.add(slot);
    }
    return InternalStagingSlot._(this, slot);
  }

  /// Slot taking (best-fit — shared by allocate / borrowStaging): lease out
  /// the smallest free slot that fits, truncated; if none fits, run the
  /// slot factory once and register the result (add happens after the
  /// factory returns, so a throwing factory leaves no half-open slot).
  PoolSlot _takeSlot(int length) {
    PoolSlot? best;
    var bestIndex = -1;
    for (var i = 0; i < _free.length; i++) {
      final candidate = _free[i];
      if (candidate.size >= length &&
          (best == null || candidate.size < best.size)) {
        best = candidate;
        bestIndex = i;
      }
    }
    if (best == null) {
      best = _slotFactory(length);
      _slots.add(best);
      return best;
    }
    _free.removeAt(bestIndex);
    return best;
  }

  /// release() return (memory is not freed — the slot merely goes back to
  /// the free-list for re-leasing).
  void _returnSlot(PooledBuffer buffer) {
    _leased.remove(buffer);
    _free.add(buffer._slot);
  }

  /// Full teardown (close disposal step 2 — after in-flight finalization,
  /// before the system handle closes; waiting for cancels must precede
  /// reclamation: completion callbacks push buffers back to ready). Debug
  /// leak report: unreturned count + total capacity.
  void reclaim() {
    reportLeakedBuffers(
      _leased.length,
      _leased.fold(0, (a, b) => a + b._capacity),
    );
    _closed = true;
    for (final slot in _slots) {
      slot.dispose();
    }
    _slots.clear();
    _free.clear();
    _leased.clear();
  }
}

/// Pooled implementation of [UsbBuffer] (library-private constructor —
/// leased out via the `allocateBuffer` entries; no public constructor).
/// Members split in two layers: the public inherited face (bytes /
/// capacity / isZeroCopy / resetLength / release — guarded by the state
/// machine) and the in-library submission-collaboration face (markInFlight
/// etc., consumed by [TransferRecord] reaping and the handle.dart
/// submission path).
final class PooledBuffer extends UsbBuffer {
  PooledBuffer._(this._pool, this._slot, this._capacity)
    : _view = _slot.pointer.asTypedList(_capacity);

  final BufferPool _pool;
  final PoolSlot _slot;

  /// Leased capacity (≡ the allocation request; the submission length
  /// cap).
  final int _capacity;

  /// Current view (stability contract: the same object is returned within
  /// one ready epoch — the premise of identical-based zero-copy detection.
  /// Epoch boundaries: allocation (= capacity) → IN success re-lay
  /// (actualLength) → resetLength).
  Uint8List _view;

  _BufState _state = _BufState.ready;

  @override
  Uint8List get bytes {
    _guardUsable(
      member: 'bytes',
      readyOnly: true,
      cause: _state == _BufState.inFlight
          ? 'a transfer is in flight'
          : 'released',
    );
    return _view;
  }

  @override
  int get capacity {
    _guardUsable(member: 'capacity');
    return _capacity;
  }

  @override
  bool get isZeroCopy {
    _guardUsable(member: 'isZeroCopy');
    return _pool.zeroCopy;
  }

  @override
  void resetLength(int length) {
    _guardUsable(
      member: 'resetLength',
      readyOnly: true,
      cause: _state == _BufState.inFlight
          ? 'a transfer is in flight'
          : 'released',
    );
    if (length < 0 || length > _capacity) {
      throw StateError(
        'dusb: resetLength($length) out of bounds (capacity = '
        '$_capacity) — for restoring full capacity after an IN truncation',
      );
    }
    _view = _slot.pointer.asTypedList(length);
  }

  @override
  void release() {
    _guardUsable(
      member: 'release',
      readyOnly: true,
      cause: _state == _BufState.inFlight
          ? 'a transfer is in flight — streaming-loop cleanup must happen after the await'
          : 'released',
    );
    _state = _BufState.dead;
    _pool._returnSlot(this);
  }

  /// Member-access guard (state layering + the close freeze):
  /// - pool reclaimed (handle close) → StateError (all members);
  /// - dead → StateError (all members);
  /// - inFlight → only [readyOnly] members throw (bytes / release /
  ///   resetLength); capacity / isZeroCopy are stable facts and do not
  ///   throw.
  void _guardUsable({
    required String member,
    bool readyOnly = false,
    String? cause,
  }) {
    if (_pool.closed) {
      throw StateError(
        'dusb: handle is closed, buffers were reclaimed with the pool; no further use',
      );
    }
    if (_state == _BufState.dead) {
      throw StateError('dusb: buffer is released and no longer usable');
    }
    if (readyOnly && _state == _BufState.inFlight) {
      throw StateError('dusb: $member unavailable — $cause');
    }
  }

  // ----- In-library submission-collaboration face (consumed by
  // ----- handle.dart / transfer_registry.dart)

  /// Owning pool (compared against for cross-handle misuse detection at
  /// submit).
  BufferPool get pool => _pool;

  /// ready-state test (a submission precondition; dead / inFlight misuse
  /// is rejected on the completion side of the submission path).
  bool get isReady => _state == _BufState.ready;

  /// Submission precondition: ready → inFlight (caller precondition = all
  /// misuse checks already passed — this method does not check; checking
  /// belongs to the submission path).
  void markInFlight() {
    assert(
      _state == _BufState.ready,
      'submit precondition misuse criterion failed',
    );
    _state = _BufState.inFlight;
  }

  /// Completion-side reaping (the completion callback advances
  /// unconditionally, awaited or not): any outcome returns to ready; an IN
  /// success re-lays the view to [actualLength] (short-read truncation;
  /// failure paths leave the view untouched — partialData is always a
  /// fresh copy from the registry assembly).
  void flightCompleted(bool succeeded, bool isIn, int actualLength) {
    if (succeeded && isIn) {
      final n = actualLength < 0 ? 0 : actualLength;
      _view = _slot.pointer.asTypedList(n);
    }
    _state = _BufState.ready;
  }

  /// Write face of the OUT copy-in path (non-identical case: copies the
  /// first [length] bytes of data into the slot — the copy happens in the
  /// submit sync section).
  void copyIn(Uint8List data, int length) {
    _slot.pointer.asTypedList(length).setRange(0, length, data);
  }

  /// Raw pointer for submission (taken directly by backend
  /// submitIn/submitOut — the OS reads / writes pool memory directly).
  Pointer<Uint8> get slotPointer => _slot.pointer;

  /// Current view length (source of the default outgoing length).
  int get viewLength => _view.length;

  /// Current view object (the zero-copy delivery source for the registry's
  /// completion assembly — read on the settle side after the re-lay).
  Uint8List get currentView => _view;
}

/// Staging slot for library-internal submissions (pooled default-channel
/// staging): not part of the [PooledBuffer] state machine (internal slots
/// have no user face — `isZeroCopy` / `bytes` / `release` say nothing;
/// those contracts speak only for user leases) and exposes no `UsbBuffer`
/// public face. Lifetime: borrowed by `borrowStaging` (submit sync
/// section) → returned by [TransferRegistry.settle] (single
/// completion-side point shared by every finalization path).
final class InternalStagingSlot {
  InternalStagingSlot._(this._pool, this._slot);

  final BufferPool _pool;
  final PoolSlot _slot;

  /// Staging pointer (taken directly by backend submitIn / submitOut; on
  /// Linux, mmap slots are recognized by address for kernel-direct DMA).
  Pointer<Uint8> get pointer => _slot.pointer;

  /// Return to the free-list (memory is not freed — the pool is reclaimed
  /// whole at close; after close the slots are already gone, so this is a
  /// defensive no-op — unreachable by orchestration: settle always
  /// precedes reclaim).
  void returnToPool() {
    if (_pool._closed) return;
    _pool._free.add(_slot);
  }
}
