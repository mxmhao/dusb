/// Library core: the in-flight transfer registry.
///
/// One registry per opened device (id → record), used for the `pending`
/// count, for `cancelAll()` / close-release teardown traversal, and as
/// the batch finalization sink for disconnect / reset / setConfiguration;
/// completions are reconciled by [BackendTransferCompletion.transferId].
///
/// FIFO ordering lives here too: per (interface, endpoint)
/// submission-order queues; completions are buffered via [deliver] and
/// settled only when the queue head has arrived — same-endpoint
/// completions are delivered in submission order (recovering the Windows
/// listener's occasional out-of-order delivery). A completion for an
/// unslotted record ([TransferRecord.fifoSeq] < 0 — simulated
/// completions, failed submit system calls) settles immediately.
///
/// Data channels: the default channel copies user data into pooled
/// native staging at submit and copies out exactly once on completion
/// (partialData always copied); the lease channel holds the [buffer]
/// reference (ABANDONED futures still reaped), reuses pool memory as
/// staging (not freed — the pool is reclaimed whole at close), and
/// delivers a zero-copy view for IN success. Public exception assembly
/// also lives here: backends report category + lengths only; public
/// exceptions are built by the core so the mapping is fake-regressable.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'backend.dart';
import 'backend/owned_copyout.dart';
import 'buffer_pool.dart';
import 'exceptions.dart';
import 'transfer.dart';

/// Registry record for one in-flight transfer (library-internal; lifetime:
/// submit → completion or synthesized finalization).
final class TransferRecord {
  TransferRecord({
    required this.id,
    required this.owner,
    required this.endpointAddress,
    required this.isIn,
    required this.staging,
    required this.length,
    this.buffer,
    this.internalSlot,
    this.timedExclusive = false,
    this.pipeline,
  });

  /// Registry primary key (allocated by [allocateTransferId]; echoed back
  /// verbatim by the completion callback).
  final int id;

  /// Owning interface (`_Interface`): cancelAll / teardown grouping keys on
  /// object identity — re-claiming after release creates a new object, so
  /// stale records never enter the new interface's cancel set.
  final Object owner;

  /// Endpoint address (direction bit included); cancel primitives are
  /// issued once per (interface backend, endpoint) group.
  final int endpointAddress;

  /// IN direction (data copied out of staging, partialData semantics; OUT
  /// yields null / actualLength).
  final bool isIn;

  /// Default-channel native staging (copied in during the submit sync
  /// section; freed after copy-out on completion). Under the lease channel
  /// this is the pool slot pointer (never freed here — pool memory is
  /// reclaimed whole at close).
  final Pointer<Uint8> staging;

  /// Lease-channel pooled buffer (non-null = submitted with a lease): the
  /// registry holds the reference until completion, so ABANDONED futures
  /// are reaped and the buffer never lingers as in-flight; [staging] is
  /// that slot's pointer.
  final PooledBuffer? buffer;

  /// Internal borrowed slot: non-null = [staging] is an internal pool slot
  /// (default-channel staging), returned to the free-list at settle — the
  /// same point the old raw calloc was freed: completion side, after the
  /// assembly copy-out; every finalization path passes through settle, so
  /// there is no early-return face. Mutually exclusive with [buffer], and
  /// the zero-copy delivery branch tests `buffer != null`: internal slots
  /// use default-channel assembly (owned copy-out / partialData always
  /// copied) and must never leak into the lease branch.
  final InternalStagingSlot? internalSlot;

  /// Submitted length (IN requested / OUT sent; ZLP = 0 — staging is a
  /// 1-byte dummy buffer keeping the pointer non-null).
  final int length;

  /// Interrupt exclusivity slot: true = a timed convenience call on an
  /// interrupt endpoint — while in flight, new submissions on the same
  /// endpoint are rejected with `UsbEndpointExclusiveException` (query via
  /// [TransferRegistry.hasTimedExclusive]). Leaving the table releases the
  /// slot: the exclusivity slot and the in-flight registration share one
  /// table and one lifetime (the check and this registration complete
  /// atomically within the convenience call's sync section).
  final bool timedExclusive;

  /// Opaque pipeline tag (`Object?` — the registry is a low layer and must
  /// not import the pipeline layer): non-null = an internal stream / sink
  /// submission, so subscription cancel filters the cancel set by pipeline
  /// (compared with `identical`); null = a bare submission unaffected by
  /// pipeline cancels.
  final Object? pipeline;

  /// FIFO submission sequence, assigned within the (interface, endpoint)
  /// group when the backend accepts the transfer (monotonic). `-1` =
  /// unslotted — simulated completions (intercepted in-library, no record)
  /// and failed submit system calls (backend acceptance signal false) take
  /// no slot; their completions settle immediately, never held by the head.
  int fifoSeq = -1;

  /// Cached FIFO group key, built once at fifoEnqueue (a companion fact of
  /// acceptance — `fifoSeq >= 0`) and reused at the enqueue / deliver /
  /// settle read points, avoiding a record-tuple allocation per read.
  /// Every read point sits inside the `fifoSeq >= 0` guard; the value
  /// equals `(owner, endpointAddress)`.
  late final (Object, int) fifoKey;

  /// Arrived-but-undelivered completion: non-null = the completion is in
  /// hand, waiting for earlier submissions on this endpoint to deliver
  /// first. The backend delivers at most one completion per transfer
  /// (repeats are dropped by the in-table check in
  /// [TransferRegistry.deliver]), so one slot suffices; the bound is the
  /// per-endpoint in-flight count, not a new queue cap.
  BackendTransferCompletion? bufferedCompletion;

  /// Completion side (value = [UsbTransferInResult] (IN) / int (OUT ACK
  /// count) / void (ZLP); error = [UsbTransferException] subfamily).
  /// ABANDONED futures (user never awaits) are finalized here too — the
  /// completion callback advances unconditionally.
  final Completer<Object> completer = Completer<Object>();

  /// Backend interface (grouping key for cancel primitives; immutable
  /// after submit).
  late final BackendInterfaceHandle backendInterface;

  /// Convenience-layer timeout timer; redundant double insurance where the
  /// kernel timeout exists — a no-op cancelTransfer cannot misfire, and the
  /// winner is decided from the completion category plus the flags below.
  Timer? timeoutTimer;

  /// Timer already fired: input for classifying a cancelled completion — a
  /// cancel that is not user-initiated means a single-transfer timeout
  /// landed (Windows / Linux / fake paths).
  bool timerFired = false;

  /// User-side cancel snapshotted (cancelAll / release / close teardown):
  /// once set, the completion surfaces as Cancelled even if the timer fires
  /// in the same window — first trigger wins.
  bool userCancelled = false;

  /// Waits for finalization (teardown orchestration; errors swallowed —
  /// the awaited fact is "finalized", not the outcome value).
  Future<void> get done => completer.future.then<void>((_) {}, onError: (_) {});
}

/// Per-(interface, endpoint) FIFO submission-order queue (reorder buffer).
///
/// Queue order is submission order; completions attach to
/// [TransferRecord.bufferedCompletion]; a head that holds a completion is
/// dequeued and delivered. Records already off the table (synthesized
/// finalization) are swept lazily: drain skips them on dequeue, and
/// residual references are bounded by the per-endpoint in-flight count.
final class _EndpointFifo {
  final Queue<TransferRecord> waiters = Queue<TransferRecord>();
  int nextSeq = 0;
}

/// Per-device registry: one per opened device, disposed when the device
/// closes.
final class TransferRegistry {
  final Map<int, TransferRecord> _byId = {};

  /// FIFO group table: key = (interface object, endpoint address). An
  /// interface's in-flight transfers must finalize before release (waiting
  /// for all of them means the queues are drained); an emptied group is
  /// removed — a re-claim gets a new interface object and a new group, so
  /// sequence numbers never tangle across generations.
  final Map<(Object, int), _EndpointFifo> _fifo = {};

  bool get isEmpty => _byId.isEmpty;

  int get totalPending => _byId.length;

  /// FIFO slotting: called inside the submit sync section once the backend
  /// accepts (acceptance signal true) — assigns the endpoint's submission
  /// sequence and enqueues.
  void fifoEnqueue(TransferRecord record) {
    // fifoKey is assigned before fifoSeq: the fifoSeq >= 0 guard implies
    // fifoKey is ready (no concurrent reads within the sync section).
    final key = record.fifoKey = (record.owner, record.endpointAddress);
    final group = _fifo.putIfAbsent(key, _EndpointFifo.new);
    record.fifoSeq = group.nextSeq++;
    group.waiters.addLast(record);
  }

  /// Completion delivery entry (the reorder face — the unified sink of
  /// backend completion callbacks):
  /// - unslotted (acceptance failed): settles immediately, never held by
  ///   the queue head;
  /// - death notifications (cancelled / timedOut categories) jump the
  ///   queue: cancels and kernel timeouts are not data-order members —
  ///   settle and dequeue immediately, so `read(timeout:)` is never
  ///   stalled by unrelated pending transfers on the same endpoint;
  ///   partialData rides along — its deadline promise outweighs ordering;
  /// - everything else (success / STALL / Fault …) is buffered on
  ///   [TransferRecord.bufferedCompletion] and the head is drained —
  ///   delivery happens only when the head arrives; early arrivals wait,
  ///   and out-of-order delivery is recovered to FIFO here.
  ///
  /// Arriving completions cancel the convenience timeout timer: the
  /// outcome is decided once the completion is in hand; a timer firing
  /// later is late (cancelTransfer is a backend no-op after completion)
  /// and must not set `timerFired` — classification reads whether the
  /// timer fired before the completion arrived.
  ///
  /// Duplicate-delivery defense: at most one delivery per transfer — a
  /// completion arriving while one is already buffered is silently
  /// dropped (the backend contract already promises at-most-once; this
  /// makes the guarantee independent of backend discipline).
  void deliver(int transferId, BackendTransferCompletion completion) {
    final record = _byId[transferId];
    // Late / duplicate: already reaped off-table by synthesized
    // finalization, or a completion is buffered awaiting delivery.
    if (record == null || record.bufferedCompletion != null) return;
    record.timeoutTimer?.cancel();
    final error = completion is BackendTransferFailed ? completion.error : null;
    if (record.fifoSeq < 0 ||
        error == BackendTransferError.cancelled ||
        error == BackendTransferError.timedOut) {
      settle(transferId, completion); // unslotted / death notice: settle now
      return;
    }
    record.bufferedCompletion = completion;
    final key = record.fifoKey; // cached group key (built once at enqueue)
    _drain(key, _fifo[key]!);
  }

  /// Head flush: heads that are finalized (off-table) or already hold a
  /// completion dequeue and settle in order; a head still in flight
  /// without a completion blocks — a NAK-stalled transfer holding back
  /// later deliveries is inherent FIFO semantics. An emptied queue removes
  /// its group.
  void _drain((Object, int) key, _EndpointFifo group) {
    while (group.waiters.isNotEmpty) {
      final head = group.waiters.first;
      if (!_byId.containsKey(head.id)) {
        group.waiters.removeFirst(); // already reaped — skip (defensive)
        continue;
      }
      final completion = head.bufferedCompletion;
      if (completion == null) return; // head in flight — hold back the rest
      group.waiters.removeFirst();
      settle(head.id, completion);
    }
    _fifo.remove(key);
  }

  /// In-flight count (endpoint `pending`), filtered by (interface,
  /// endpoint).
  int countFor(Object owner, int endpointAddress) {
    var n = 0;
    for (final r in _byId.values) {
      if (identical(r.owner, owner) && r.endpointAddress == endpointAddress) {
        n++;
      }
    }
    return n;
  }

  /// Interface in-flight count — the in-flight leg of setAltSetting's Busy
  /// criteria (the endpoint-in-hand leg lives in handle.dart).
  int countForOwner(Object owner) {
    var n = 0;
    for (final r in _byId.values) {
      if (identical(r.owner, owner)) n++;
    }
    return n;
  }

  /// Whether a timed convenience call flagged
  /// [TransferRecord.timedExclusive] is in flight on this (interface,
  /// endpoint) — submissions arriving in the meantime are rejected with
  /// `UsbEndpointExclusiveException`.
  bool hasTimedExclusive(Object owner, int endpointAddress) {
    for (final r in _byId.values) {
      if (r.timedExclusive &&
          identical(r.owner, owner) &&
          r.endpointAddress == endpointAddress) {
        return true;
      }
    }
    return false;
  }

  void add(TransferRecord record) => _byId[record.id] = record;

  /// Predicate snapshot (the traversal target for cancelAll / batch
  /// teardown — materialized snapshot semantics).
  List<TransferRecord> snapshotWhere(bool Function(TransferRecord) test) => [
    for (final r in _byId.values)
      if (test(r)) r,
  ];

  /// Atomic check-and-settle (the race adjudicator between a
  /// synthesized settlement and the real callback): settles only
  /// if still in the table, reporting whether this side won. Used
  /// by the convenience-layer timeout backstop against a late real
  /// callback (callback first → record already out → false, the
  /// backstop yields; callback never arrives → true, the backstop
  /// takes over). Semantics = check [_byId], then [settle] — both
  /// steps inside one synchronous section on the isolate, nothing
  /// interleaves between them.
  bool settleIfPending(int transferId, BackendTransferCompletion completion) {
    if (!_byId.containsKey(transferId)) return false;
    settle(transferId, completion);
    return true;
  }

  /// Completion reconciliation (immediate-finalization semantics — shared
  /// by the [deliver] reorder face and the synthesized-finalization paths
  /// such as disconnect batches): finalizes the record, advances the lease
  /// buffer state machine, releases default-channel staging. Late /
  /// duplicate completions are silently dropped — an established outcome
  /// is never rewritten.
  void settle(int transferId, BackendTransferCompletion completion) {
    final record = _byId.remove(transferId);
    if (record == null) return;
    record.timeoutTimer?.cancel();
    final buffer = record.buffer;
    // Lease reaping precedes assembly: the IN-success view must be re-laid
    // before _assemble reads it; default-channel staging is released AFTER
    // assembly (the owned copy-out reads it first).
    buffer?.flightCompleted(
      completion is BackendTransferSucceeded,
      record.isIn,
      completion is BackendTransferSucceeded ? completion.actualLength : 0,
    );
    final value = _assemble(record, completion);
    if (buffer == null) {
      // Default-channel staging cleanup (after the assembly copy-out — the
      // owned copy / partialData are already in hand, so later staging
      // writes have no observable face): internal borrowed slots return to
      // the free-list (every finalization path passes here — no early
      // return); raw calloc (ZLP dummy and other zero-length paths) is
      // freed as before. Lease slots belong to the pool, not freed here.
      final slot = record.internalSlot;
      if (slot != null) {
        slot.returnToPool();
      } else {
        calloc.free(record.staging);
      }
    }
    if (value is UsbTransferException) {
      record.completer.completeError(value);
    } else {
      record.completer.complete(value);
    }
    // FIFO maintenance: a still-slotted record finalizing (death jump /
    // synthesized reap) — dequeue and flush (the jump may release buffered
    // successors; the drain path already dequeued, so this remove is a
    // no-op and cannot reenter).
    if (record.fifoSeq >= 0) {
      final key = record.fifoKey; // cached group key (built once at enqueue)
      final group = _fifo[key];
      if (group != null && group.waiters.remove(record)) {
        if (group.waiters.isEmpty) {
          _fifo.remove(key);
        } else {
          _drain(key, group);
        }
      }
    }
  }

  /// Teardown (close disposal step 4; precondition = all in-flight
  /// transfers finalized — ordering guaranteed by the handle.dart close
  /// flow). FIFO groups are cleared as well (queues must be empty under
  /// the precondition; residual references dropped defensively).
  void dispose() {
    _byId.clear();
    _fifo.clear();
  }

  /// Public outcome assembly (value or exception; category → public
  /// exception mapping and payload rules).
  Object _assemble(TransferRecord r, BackendTransferCompletion c) {
    if (c is BackendTransferSucceeded) {
      if (r.isIn) {
        final n = c.actualLength < 0 ? 0 : c.actualLength;
        final buffer = r.buffer;
        if (buffer != null) {
          // Lease-channel IN: zero-copy delivery (the view was already
          // re-laid to n on the settle side; keeping a reference to it is
          // the caller's concern).
          return UsbTransferInResult(buffer.currentView, n);
        }
        // Default-channel IN single copy-out (OS completion → staging →
        // owned delivery), targeting native memory directly
        // (ownedCopyOut).
        final data = n == 0 ? Uint8List(0) : ownedCopyOut(r.staging, n);
        return UsbTransferInResult(data, n);
      }
      return c.actualLength; // OUT / ZLP: bytes ACKed by the device.
    }
    final failed = c as BackendTransferFailed;
    final partialLength = failed.partialLength < 0 ? 0 : failed.partialLength;
    final partialData = (r.isIn && partialLength > 0)
        ? ownedCopyOut(r.staging, partialLength) // always copied
        : null;
    switch (failed.error) {
      case BackendTransferError.cancelled:
        // First trigger wins (both triggers are serial events on the
        // owning isolate, classified by firing order): timer first
        // (timerFired set, no prior user cancel) → convenience-layer
        // timeout; otherwise the user-cancel path → Cancelled. macOS
        // timeouts always surface as the timedOut category (kernel TO);
        // this combination is the Windows / Linux / fake counterpart.
        if (r.timerFired) {
          return UsbTimeoutException(
            'dusb: transfer timed out (timeout expired; settled by the '
            'single-transfer timeout cancel)',
            osErrorCode: failed.platformCode,
            actualLength: partialLength,
            partialData: partialData,
          );
        }
        return UsbTransferCancelledException(
          'dusb: transfer cancelled (cancelAll / close·release teardown)',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
      case BackendTransferError.timedOut:
        // macOS bulk kernel-timeout completion code (a distinguishable
        // code value).
        return UsbTimeoutException(
          'dusb: transfer timed out (kernel timeout completion)',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
      case BackendTransferError.disconnected:
        return UsbTransferDisconnectedException(
          'dusb: device disconnected while the transfer was in flight',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
      case BackendTransferError.invalidated:
        return UsbTransferInvalidatedException(
          'dusb: in-flight transfer finalized by handle IO invalidation '
          '(reset / setConfiguration took effect)',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
      case BackendTransferError.stall:
        return UsbStallException(
          'dusb: endpoint STALL — the device refused this transfer (retryable after clearHalt)',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
      case BackendTransferError.ambiguousStall:
        return UsbAmbiguousStallException(
          'dusb: endpoint possibly STALLed, but a link error cannot be '
          'ruled out (Windows ERROR_GEN_FAILURE is non-injective)',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
      case BackendTransferError.fault:
        return UsbFaultException(
          'dusb: link error (a bus-level Fault such as overrun / device not responding)',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
      case BackendTransferError.invalid:
        // Kernel-side parameter-validation rejection (Linux control-plane
        // -EINVAL) — same shape as parameter-domain interception; like
        // other, semantically carries no payload (always 0).
        return UsbInvalidTransferException(
          'dusb: transfer rejected by the kernel with invalid-argument',
          osErrorCode: failed.platformCode,
        );
      case BackendTransferError.other:
        // Submit system call failed: the transfer never went out, so no
        // payload is carried.
        return UsbOtherException(
          'dusb: submit system call failed',
          osErrorCode: failed.platformCode,
        );
      case BackendTransferError.unknown:
        return UsbUnknownTransferException(
          'dusb: transfer completion state not in a known category (may '
          'be remapped in a future version — callers must keep a fallback '
          'branch)',
          osErrorCode: failed.platformCode,
          actualLength: partialLength,
          partialData: partialData,
        );
    }
  }
}
