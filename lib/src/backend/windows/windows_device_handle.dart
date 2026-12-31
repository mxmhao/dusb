/// Windows backend handle: claim chain, interface-level control transfers
/// (OVERLAPPED + user-space timer timeouts + CancelIoEx cancellation), and
/// the bulk/interrupt transfer layer. open does not CreateFileW — the
/// interface path opens on the claim path ([claimInterface]; resolution in
/// windows_claim); descriptors go through the parent hub.
///
/// Group sharing: one WinUSB interface path = one overlapped file handle
/// + the **first-interface** WinUsb_Initialize handle; other interfaces
/// derive via GetAssociatedInterface(delta − 1) and own their handles.
/// Empty group → whole-group close; usbccgp composites carry several
/// groups.
///
/// Threadpool route: CreateThreadpoolIo binds the file handle once per
/// group; completions marshal to the owning isolate via listener, casting
/// the overlapped argument back to the per-transfer record.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../backend.dart';
import '../../buffer_pool.dart';
import '../../descriptors.dart';
import '../../exceptions.dart';
import '../../transfer.dart';
import '../control_request_type.dart';
import 'win32_c.dart';
import 'winusb_c.dart';
import 'windows_claim.dart';
import 'windows_errors.dart';
import 'windows_hub.dart';

final class WindowsDeviceHandle implements BackendDeviceHandle {
  WindowsDeviceHandle._(this._devinst, this.instanceId);

  final int _devinst;

  /// Canonical instance ID (error text / whole-device WinUSB path filter key).
  final String instanceId;

  /// Group table: first interface number → group (multiple groups = usbccgp child PDOs).
  final Map<int, _WinusbGroup> _groups = {};

  bool _disposed = false;

  /// Constructed after the devnode existence check (a missing devnode is
  /// thrown by the backend as [UsbDisconnectedException]).
  static WindowsDeviceHandle create(int devinst, String instanceId) =>
      WindowsDeviceHandle._(devinst, instanceId);

  @override
  bool get interruptTimedExclusive => false; // contract: Windows = false

  @override
  bool get bufferDmaDirect => true; // MDL direct I/O (contract)

  /// Slot factory: null — Windows malloc allocations reach the device via
  /// MDL direct I/O, so no slot factory is needed.
  @override
  PoolSlotFactory? get bufferSlotFactory => null;

  // ----- unsupported faces (async bodies deliver errors via Future) -----

  @override
  Future<void> setConfiguration(int configurationValue) async {
    throw UsbUnsupportedException(
      'dusb: the Windows backend does not support setConfiguration '
      '(configuration management belongs to the system driver stack)',
    );
  }

  @override
  Future<void> reset() async {
    throw UsbUnsupportedException(
      'dusb: the Windows backend does not support reset (device-level '
      'resets belong to the system driver stack)',
    );
  }

  @override
  Future<void> detachKernelDriver(int interfaceNumber) async {} // no-op success

  @override
  Future<void> attachKernelDriver(int interfaceNumber) async {} // no-op success

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) async {
    throw UsbUnsupportedException(
      'dusb: Windows has no device-level control transfers (all control '
      'transfers go through interface handles; see the platform notes in '
      'the API docs)',
    );
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) async {
    throw UsbUnsupportedException(
      'dusb: Windows has no device-level control transfers (all control '
      'transfers go through interface handles; see the platform notes in '
      'the API docs)',
    );
  }

  @override
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout, // ignored (hub ioctl has no kernel timeout carrier)
  }) async {
    return descriptorFromHub(
      _devinst,
      descriptorType: descriptorType,
      descriptorIndex: descriptorIndex,
      language: language,
    );
  }

  @override
  void cancelPendingControlTransfers() {
    // ep0 in-flight cancellation: per-record CancelIoEx (single-OVERLAPPED
    // — bulk/interrupt IO on the same file handle is untouched), each
    // completing via a real ERROR_OPERATION_ABORTED callback → Cancelled.
    // Only sent when something is in flight (idempotent and quiet).
    if (_disposed) return;
    for (final g in _groups.values) {
      g.cancelPendingControl();
    }
  }

  // ----- claim chain -----

  @override
  Future<BackendInterfaceHandle> claimInterface(
    int interfaceNumber, {
    bool detachKernelDriver = false, // meaningless on Windows (contract)
  }) async {
    // The seam is async-signatured (macOS moved its claim chain to a
    // helper isolate); this implementation stays synchronous FFI.
    _guardDisposed();
    // Self-held duplicate check first (spares the whole resolution chain;
    // both self-held and foreign-held report Busy).
    for (final g in _groups.values) {
      if (g.contains(interfaceNumber)) {
        throw UsbBusyException(
          'dusb: interface $interfaceNumber is already claimed by this handle (Windows backend self-claim check)',
        );
      }
    }
    // Driver enforcement + path resolution (throws synchronously).
    final resolved = resolveClaimTarget(_devinst, instanceId, interfaceNumber);
    final existing = _groups[resolved.firstInterface];
    if (existing != null) {
      return _claimInto(existing, interfaceNumber);
    }
    // A failed group open leaves no half-open handles (whole-group rollback).
    final group = _WinusbGroup.open(resolved);
    try {
      final handle = _claimInto(group, interfaceNumber);
      _groups[resolved.firstInterface] = group;
      return handle;
    } catch (_) {
      group.close();
      _noteGroupClosed(
        group,
      ); // a rolled-back group still holds the path until teardown completes
      rethrow;
    }
  }

  BackendInterfaceHandle _claimInto(_WinusbGroup group, int interfaceNumber) {
    final winusbHandle = group.claim(
      interfaceNumber,
    ); // Busy / NotFound thrown here
    return WindowsInterfaceHandle._(this, group, winusbHandle, interfaceNumber);
  }

  /// Native-release completion signal: the join point where every group's
  /// TP_IO records have drained — the core close orchestration awaits it
  /// ("close returns → reopen is possible" under WinUSB's exclusive
  /// opens). All group-close entries register via [_noteGroupClosed].
  final List<_WinusbGroup> _pendingTeardowns = [];

  void _noteGroupClosed(_WinusbGroup group) {
    // Drop already-torn-down groups first (the list must not grow unboundedly).
    _pendingTeardowns.removeWhere((g) => g.isTeardownComplete);
    _pendingTeardowns.add(group);
  }

  @override
  Future<void> get nativeReleased => _pendingTeardowns.isEmpty
      ? Future<void>.value()
      : Future.wait([for (final g in _pendingTeardowns) g.teardownDone]);

  @override
  void dispose() {
    // Idempotent; the core close orchestration releases interfaces first —
    // this is the best-effort tail (leftover groups = swallowed release
    // errors).
    if (_disposed) return;
    _disposed = true;
    for (final g in List.of(_groups.values)) {
      g.close();
      _noteGroupClosed(g);
    }
    _groups.clear();
  }

  void _guardDisposed() {
    if (_disposed) {
      throw StateError('dusb: handle already disposed (Windows backend)');
    }
  }
}

/// OVERLAPPED (Windows ABI: 32 bytes on x64 / 20 on x86, mirrored by the
/// declarative field layout).
base class _Overlapped extends Struct {
  @IntPtr()
  external int internalResult;
  @IntPtr()
  external int internalHigh;
  @Uint32()
  external int offset;
  @Uint32()
  external int offsetHigh;
  @IntPtr()
  external int hEvent;
}

/// libc malloc for the hot-path `_WinTransfer` allocation (CRT-bound,
/// paired with [_libcFree]). **Do not** swap back to package:ffi calloc:
/// its Windows path is CoTaskMemAlloc plus a Dart byte-zeroing loop, and
/// it does not pair with ucrt free (cross-heap). Pipe submit only;
/// low-frequency submitControl keeps calloc.
@Native<Pointer<Void> Function(IntPtr)>(symbol: 'malloc')
external Pointer<Void> _libcMalloc(int size);

/// libc free (same-heap pair of [_libcMalloc]; freed on both the completion and submit-rejection paths).
@Native<Void Function(Pointer<Void>)>(symbol: 'free')
external void _libcFree(Pointer<Void> ptr);

/// Per-transfer native record: OVERLAPPED **first member** — the TP_IO
/// callback's overlapped argument casts back to read [transferId] (the
/// kernel only writes OVERLAPPED fields). Alive until after the callback.
base class _WinTransfer extends Struct {
  external _Overlapped overlapped;
  @Uint32()
  external int transferId;
}

/// Submit-acceptance sentinel in OVERLAPPED.Internal: still intact after
/// the submit call = kernel never touched it = submission rejected. The
/// high 32 bits are neither all-0 nor all-F, unreachable by NTSTATUS
/// writes (low 32 bits + sign extension).
const _submitSentinel = 0x7A7A7A7A7A7A7A7A;

/// Control-transfer id base: the high-bit range, disjoint from the core's
/// small monotonic transferIds — completion dispatch addresses by table,
/// so the range is structural mis-delivery protection.
const int kWindowsControlIdBase = 0x80000000;

/// Control-transfer id allocation: [seq] monotonic + high-bit base. At
/// 2^31 wraparound no old record can still be in flight, so no collisions.
int nextWindowsControlId(int seq) => kWindowsControlIdBase | (seq & 0x7fffffff);

/// Control-transfer timeout grace (the timeout leg's disconnect
/// backstop): after the user-space timeout fires its CancelIoEx, a live
/// device delivers the real ERROR_OPERATION_ABORTED callback well inside
/// this window; an unplugged one never completes (the WinUSB platform
/// fact — unplugged in-flight IO does not complete), so the grace
/// deadline then settles the record synthetically (ControlTimeout typing
/// — timedOut is already set) and abandons it. Same magnitude as the
/// core's bulk-side settle grace (handle.dart `_timeoutSettleGrace`);
/// [submitControl]'s dartdoc publishes timeout + this grace as the
/// absolute delivery bound of a timed control transfer on a dead device.
const Duration kWindowsControlTimeoutGrace = Duration(milliseconds: 250);

/// In-flight control-transfer record: a [_WinTransfer] (control
/// completions ride the same TP_IO chain) + user-space timeout face.
final class _PendingControl {
  _PendingControl(
    this.native,
    this.id,
    this.owner, {
    required this.setup,
    required this.buf,
    required this.length,
    required this.isIn,
    required this.onCompleted,
  });

  final Pointer<_WinTransfer> native;
  final int id;

  /// Submitting interface handle (release cancels its records by ownership).
  final WindowsInterfaceHandle owner;

  /// Setup packet and data buffer (**ownership moves with the record**;
  /// freed only by the real callback — CancelIoEx retires async, so the
  /// kernel's DMA may still write buf after a synthetic settlement).
  final Pointer<WinUsbSetupPacket> setup;

  /// Data buffer ([length] bytes; 1 byte when wLength=0 to avoid a null pointer).
  final Pointer<Uint8> buf;

  /// Data-stage byte bound (clamp for the IN copy).
  final int length;

  /// Direction (IN success copies inside the real callback before freeing).
  final bool isIn;

  /// Completion callback (shared by every settlement face except the
  /// caller throw after a submit rejection). [data] = the IN-success copy
  /// (null otherwise).
  final void Function(int result, int bytes, Uint8List? data) onCompleted;

  /// User-space timeout timer (null = no limit — close/release is then
  /// the only cancellation means). Cancelled on completion.
  Timer? timer;

  /// Timeout flag: set when the timer fires (before CancelIoEx); the
  /// completion side combines it with 995 → ControlTimeout.
  bool timedOut = false;

  /// Settlement idempotence flag: real callback and close's synthetic
  /// settlement (both may arrive) deliver only once; records still leave
  /// the table only in the real callback (the drain predicate of close).
  bool settled = false;

  /// Abandoned bit (**the record stays in the table**):
  /// set when the group stops waiting on this record's real callback for
  /// drain purposes — close's synthetic settlement, release's directed
  /// cancellation (the deferred-free key), and the timeout grace
  /// backstop. Drain predicates ([close]'s teardown checks,
  /// [hasOwnedInFlight]) read only the non-abandoned subset; the record
  /// still leaves the table only in the real callback (the reaping
  /// discipline — CancelIoEx retires async, the kernel may still DMA-write
  /// buf — is unchanged), and a late real callback delivers nothing
  /// (settled) yet restores the invariants by leaving the table. One that
  /// never arrives keeps the teardown pin alive for the process lifetime
  /// (bounded leak, same shape as the bulk-side [_WinusbGroup._abandoned]).
  bool abandoned = false;
}

/// In-flight registry (Dart-side reconciliation: globally unique transferIds, one table shared across interfaces).
final class _PendingWinTransfer {
  _PendingWinTransfer(this.native, this.owner, this.onCompleted);

  final Pointer<_WinTransfer> native;

  /// Submitting interface handle (the ownership key for deferred handle
  /// frees on release; pipe-side sibling of [_PendingControl.owner]).
  final WindowsInterfaceHandle owner;

  final void Function(BackendTransferCompletion) onCompleted;
}

/// Release-time decision for this interface's WinUSB handle: group-first
/// handles belong to the group (freed at group close); derived handles
/// with in-flight records defer until the records drain (an immediate
/// free leaves in-flight OVERLAPPEDs dangling); otherwise free now.
@visibleForTesting
enum ReleaseFreeDecision { groupOwned, immediate, deferred }

/// Teardown bag: close's synchronous section stashes native references
/// here; the forced tier pins the whole bag into `teardownKeepAlive`.
typedef _TeardownBag = ({
  int? tpIo,
  NativeCallable<TpioCallbackNative>? ioCallable,
  int? firstHandle,
});

@visibleForTesting
ReleaseFreeDecision releaseFreeDecision({
  required bool isGroupFirst,
  required bool hasOwnedInFlight,
}) {
  if (isGroupFirst) return ReleaseFreeDecision.groupOwned;
  return hasOwnedInFlight
      ? ReleaseFreeDecision.deferred
      : ReleaseFreeDecision.immediate;
}

/// Force-tier gate for the drain wait: turns or wall-clock, whichever
/// crosses first. Normally wall-clock fires first; the turn gate is the
/// event-loop-anomaly backstop.
@visibleForTesting
bool teardownForceDue({
  required int turns,
  required Duration elapsed,
  int maxTurns = _WinusbGroup._teardownMaxTurns,
  Duration maxWait = _WinusbGroup._teardownMaxWait,
}) => turns >= maxTurns || elapsed >= maxWait;

/// The interface group carried by one WinUSB file handle (see the library comment).
final class _WinusbGroup {
  _WinusbGroup._(this.firstInterface, this._file, this._firstHandle);

  /// First interface of the group (the interface of the WinUsb_Initialize handle).
  final int firstInterface;

  /// File handle of the device interface path (FILE_FLAG_OVERLAPPED).
  final int _file;

  /// Group-first interface handle (group-owned; freed at group close).
  int? _firstHandle;

  final Set<int> _claimed = {};
  bool _closed = false;

  /// PTP_IO (bound once per group file handle; null = unwired / torn down).
  int? _tpIo;

  /// TP_IO listener held by the group or the forced-teardown bag; closed
  /// explicitly after the drain, isolate-keep-alive released while pinned.
  NativeCallable<TpioCallbackNative>? _ioCallable;

  /// In-flight reconciliation table (transferId → record). Completion
  /// delivery is first-come; a late real callback for an already-removed
  /// record is silently dropped.
  final Map<int, _PendingWinTransfer> _pending = {};

  /// In-flight ids abandoned alongside a synthesized settlement
  /// ([abandonOne]): their IRPs may still complete on the kernel
  /// side — the callable must not be closed on them (a non-forced
  /// teardown closes the callable and a late callback then crashes
  /// the VM — exactly the shape the drain-first discipline guards
  /// against). A late real callback removes its id from this set
  /// (the rec==null branch of [_onTpIoComplete]); the teardown
  /// **pin holds until the last abandoned record is cleared by its
  /// late callback** (only then are both tables empty and the
  /// release branch of [_maybeRunTeardown] taken), while one that
  /// never arrives stays for the process lifetime (bounded leak:
  /// one TP_IO + callable per group). **While non-empty,
  /// [_runTeardownNow] always runs in the forced form** (drain
  /// predicates not held hostage; the callable stays open for
  /// late callbacks).
  final Set<int> _abandoned = {};

  /// In-flight control-transfer table (id → record, disjoint id range).
  /// Records leave **only in the real callback** (synthetic settlement
  /// only sets settled — and the abandoned bit): a late
  /// kernel completion still rides the TP_IO callback and writes the
  /// OVERLAPPED — leaving the table = completion delivered, the reaping
  /// discipline of [close]'s drain; native attachments are reaped by the
  /// real callback (see [_PendingControl.setup]). The table therefore
  /// holds **in-flight records + abandoned zombies** (post-disconnect
  /// accepts whose IRPs never complete — the WinUSB platform fact);
  /// drain predicates read the live subset via [_hasLiveControl], so a
  /// zombie cannot hold teardown hostage — it waits for its late real
  /// callback (which drops through settled-idempotent) or pins the
  /// forced tier for the process lifetime (bounded leak).
  final Map<int, _PendingControl> _pendingControl = {};

  /// Whether any non-abandoned control record remains (the drain
  /// predicate's live subset of [_pendingControl]; abandoned zombies
  /// leave only in their real callback and must not hold teardown,
  /// deferred frees, or [hasOwnedInFlight] hostage).
  bool get _hasLiveControl => _pendingControl.values.any((c) => !c.abandoned);

  /// Control-transfer id sequence (input of [nextWindowsControlId]).
  int _controlSeq = 0;

  /// Path open + WinUsb_Initialize + TP_IO wiring + control-pipe timeout
  /// baseline 0 (kernel never times out; timeouts are user-space timers),
  /// set at both acquisition points so first and derived handles agree.
  static _WinusbGroup open(ResolvedClaimTarget target) {
    final p = target.path.toNativeUtf16();
    try {
      final file = createFileW(
        p,
        genericRead | genericWrite,
        fileShareReadWrite,
        nullptr,
        openExisting,
        fileFlagOverlapped, // prerequisite of WinUsb_Initialize
        0,
      );
      if (file == invalidHandleValue) {
        throw _mapOpenError(getLastError(), target);
      }
      final h = calloc<IntPtr>();
      try {
        if (winUsbInitialize(file, h) == 0) {
          // Read the code before closing the handle — no intermediate
          // native call (closeHandle included) preserves last error.
          final err = getLastError();
          closeHandle(file);
          throw _mapOpenError(err, target);
        }
        _setControlTimeoutMs(h.value, 0);
        final group = _WinusbGroup._(target.firstInterface, file, h.value);
        try {
          group._attachTpIo();
        } catch (_) {
          group.close(); // roll back opened handles (open hasn't returned)
          rethrow;
        }
        return group;
      } finally {
        calloc.free(h);
      }
    } finally {
      calloc.free(p);
    }
  }

  /// TP_IO wiring (once at group open): CreateThreadpoolIo binds the file
  /// handle; completion callbacks hang off the Win32 threadpool and
  /// return to this isolate via a listener.
  void _attachTpIo() {
    final callable = NativeCallable<TpioCallbackNative>.listener(
      _onTpIoComplete,
    );
    final tpIo = createThreadpoolIo(
      _file,
      callable.nativeFunction, // strongly typed pass-through
      nullptr,
      nullptr,
    );
    if (tpIo == 0) {
      // Read the code before closing the callable — native cleanup does not preserve last error.
      final err = getLastError();
      callable.close();
      throw UsbUnknownException(
        'dusb: CreateThreadpoolIo failed (GetLastError $err)',
      );
    }
    _ioCallable = callable;
    _tpIo = tpIo;
  }

  /// TP_IO completion callback (listener-delivered — runs asynchronously
  /// on the owning isolate's event loop). The overlapped casts back to
  /// [_WinTransfer] to read the id; control and pipe faces share the
  /// chain, dispatched by table lookup (id ranges are disjoint).
  void _onTpIoComplete(
    Pointer<Void> instance,
    Pointer<Void> context,
    Pointer<Void> overlapped,
    int result,
    int bytesTransferred,
    Pointer<Void> io,
  ) {
    final native = overlapped.cast<_WinTransfer>();
    final transferId = native.ref.transferId;
    // Control branch: removal + three-part reap (native / setup / buf —
    // ownership follows the record) always run (the drain predicate;
    // CancelIoEx retires async, so the kernel may still write OVERLAPPED
    // — synthetic settlement frees nothing, the real callback reaps, a
    // never-arriving one leaks bounded by the in-flight count); delivery
    // is settled-idempotent — late callbacks for settled Futures drop.
    final ctl = _pendingControl.remove(transferId);
    if (ctl != null) {
      ctl.timer?.cancel();
      if (!ctl.settled) {
        ctl.settled = true;
        // IN success copies before freeing (the real callback's arrival
        // means the kernel data stage has ended — nothing writes buf
        // afterwards).
        final data = ctl.isIn && result == errorSuccess
            ? Uint8List.fromList(
                ctl.buf.asTypedList(bytesTransferred.clamp(0, ctl.length)),
              )
            : null;
        ctl.onCompleted(result, bytesTransferred, data);
      }
      calloc.free(ctl.native);
      calloc.free(ctl.setup);
      calloc.free(ctl.buf);
      _maybeFreeDeferred(ctl.owner); // record drained — check deferred frees
      _maybeRunTeardown(); // last record drained after close → tear down
      return;
    }
    _libcFree(native.cast<Void>()); // same-heap pair of _libcMalloc
    final rec = _pending.remove(transferId);
    if (rec == null) {
      // Late real callback (record already settled or abandoned) —
      // dropped. An abandoned record arriving here is the only signal
      // that its kernel IRP has terminated: remove it from
      // [_abandoned] and re-probe teardown (release the pin only if
      // this was the last abandoned record; others keep it held).
      if (_abandoned.remove(transferId)) _maybeRunTeardown();
      return;
    }
    if (result == errorSuccess) {
      rec.onCompleted(
        BackendTransferSucceeded(transferId, actualLength: bytesTransferred),
      );
      _maybeFreeDeferred(rec.owner); // same as the control branch
      _maybeRunTeardown(); // last record drained → tear down (Finalizer-bypass face)
      return;
    }
    rec.onCompleted(
      BackendTransferFailed(
        transferId,
        error: mapWinTransferCompletionError(result),
        // Partial bytes received (IN) / ACKed (OUT) — preserved on the
        // error path; the core assembles partialLength from it.
        partialLength: bytesTransferred,
        platformCode: result,
      ),
    );
    _maybeFreeDeferred(rec.owner); // same as the control branch
    _maybeRunTeardown(); // same as above
  }

  /// Transfer submission: register → StartThreadpoolIo (must precede
  /// WinUsb_*Pipe) → Read/WritePipe. FALSE without ERROR_IO_PENDING =
  /// submission failed — pair with CancelThreadpoolIo (pending-count
  /// leak), deliver the classified failure asynchronously, and return
  /// false (the core takes no FIFO slot). [timeout] is ignored (the
  /// core's timer + [cancelOne] carry convenience-layer timeouts).
  bool submit({
    required int transferId,
    required int endpointAddress,
    required int winusbHandle,
    required Pointer<Uint8> buffer,
    required int length,
    required bool isIn,
    required WindowsInterfaceHandle owner,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    final tpIo = _tpIo;
    if (tpIo == null) {
      // Group already torn down — touching a closed handle is UB;
      // asynchronously deliver disconnected.
      completeSubmissionLater(transferId, onCompleted, errorBadCommand);
      return false;
    }
    // libc malloc + explicit 6-field writes (= calloc-zeroing semantics)
    // — avoids package:ffi calloc's Windows path (CoTaskMemAlloc + a
    // byte-zeroing loop). ENOMEM → submit-failure face (async delivery +
    // false acceptance; submit never throws synchronously). submitControl
    // keeps calloc.
    final native = _libcMalloc(sizeOf<_WinTransfer>()).cast<_WinTransfer>();
    if (native.address == 0) {
      completeSubmissionLater(transferId, onCompleted, errorNotEnoughMemory);
      return false;
    }
    // Explicit init (`.ref` builds a new wrapper per access — take it
    // once); hEvent zeroed is mandatory for TP_IO mode.
    final ref = native.ref;
    final ov = ref.overlapped;
    ov.internalHigh = 0;
    ov.offset = 0;
    ov.offsetHigh = 0;
    ov.hEvent = 0;
    ref.transferId = transferId;
    // Acceptance sentinel: the kernel always writes Internal when it
    // accepts (0x103 while pending, a final NTSTATUS on immediate
    // completion); a rejected submit leaves the OVERLAPPED untouched. Do
    // NOT judge acceptance via GetLastError — it is unreliable under the
    // Dart FFI trampoline (observed pending IO with Internal=0x103 while
    // GetLastError read 0; misjudging frees an in-flight OVERLAPPED and
    // the kernel's later write corrupts the heap).
    ov.internalResult = _submitSentinel;
    _pending[transferId] = _PendingWinTransfer(native, owner, onCompleted);
    startThreadpoolIo(tpIo);
    final ok = isIn
        ? winUsbReadPipe(
            winusbHandle,
            endpointAddress,
            buffer,
            length,
            nullptr,
            native.cast<Void>(),
          )
        : winUsbWritePipe(
            winusbHandle,
            endpointAddress,
            buffer,
            length,
            nullptr,
            native.cast<Void>(),
          );
    if (ok != 0) {
      return true; // synchronous completion (rare) — the callback still fires
    }
    if (native.ref.overlapped.internalResult != _submitSentinel) {
      // Internal already written (0x103 pending / final code for instant
      // completion) — accepted; the completion callback is now owed.
      return true;
    }
    // Sentinel intact = submission rejected (kernel never touched the OVERLAPPED).
    final err = getLastError(); // supporting code on the rejection path only
    cancelThreadpoolIo(tpIo); // pair with Start (else pending-count leak)
    _pending.remove(transferId);
    _libcFree(native.cast<Void>()); // same-heap pair (rejection path)
    completeSubmissionLater(transferId, onCompleted, err);
    return false;
  }

  /// Submit-failure delivery (Timer.run — the submit primitive must not
  /// call back inside its synchronous section). Shared by the
  /// torn-down-group / released-interface defenses.
  void completeSubmissionLater(
    int transferId,
    void Function(BackendTransferCompletion) onCompleted,
    int err,
  ) {
    Timer.run(() {
      onCompleted(
        BackendTransferFailed(
          transferId,
          error: mapWinSubmitError(err),
          platformCode: err,
        ),
      );
    });
  }

  /// Control-transfer submission: register (control table + OVERLAPPED
  /// sentinel) → StartThreadpoolIo → `WinUsb_ControlTransfer` with
  /// lpOverlapped — completion rides the same TP_IO chain
  /// ([_onTpIoComplete] dispatches by table lookup).
  ///
  /// Timeouts are user-space Dart timers: timer callback and submission
  /// serialize on one isolate, so nusb's timeout_mutex race cannot happen;
  /// a timeout = flag + single-OVERLAPPED `CancelIoEx`, classified
  /// ControlTimeout by the flag. `timeout: null` = no limit (close/release
  /// the only cancellation). Kernel PIPE_TRANSFER_TIMEOUT stays 0 — one
  /// timeout source. On a disconnected device the cancelled IRP never
  /// completes, so a timed transfer is bounded by timeout +
  /// [kWindowsControlTimeoutGrace] (the grace deadline settles
  /// synthetically with the same ControlTimeout typing — absolute bound,
  /// not a best effort).
  ///
  /// A rejected submit throws synchronously (async body → Future error).
  /// Completes with (code, bytes, IN-success copy) — setup/buf ownership
  /// moves with the record ([_PendingControl] reaps); caller must not free.
  Future<(int, int, Uint8List?)> submitControl({
    required int winusbHandle,
    required Pointer<WinUsbSetupPacket> setup,
    required Pointer<Uint8> buffer,
    required int length,
    required bool isIn,
    required Duration? timeout,
    required String what,
    required WindowsInterfaceHandle owner,
  }) {
    final tpIo = _tpIo;
    if (tpIo == null) {
      // Group torn down — touching a closed handle is UB.
      throw UsbDisconnectedException(
        'dusb: device disconnected during $what (group torn down; Windows backend)',
      );
    }
    final completer = Completer<(int, int, Uint8List?)>();
    final native = calloc<_WinTransfer>(); // calloc zeroing = zeroed OVERLAPPED
    final id = nextWindowsControlId(_controlSeq++);
    native.ref.transferId = id;
    // Acceptance sentinel (GetLastError is unreliable under Dart FFI;
    // same rationale as submit).
    native.ref.overlapped.internalResult = _submitSentinel;
    late final _PendingControl ctl;
    ctl = _PendingControl(
      native,
      id,
      owner,
      setup: setup,
      buf: buffer,
      length: length,
      isIn: isIn,
      onCompleted: (result, bytes, data) {
        if (result == errorSuccess) {
          completer.complete((result, bytes, data));
          return;
        }
        completer.completeError(
          mapWinControlCompletion(result, timedOut: ctl.timedOut, what: what),
        );
      },
    );
    _pendingControl[id] = ctl;
    startThreadpoolIo(tpIo);
    final ok = winUsbControlTransfer(
      winusbHandle,
      setup.ref,
      buffer,
      length,
      nullptr, // transferred out-param is meaningless in OVERLAPPED mode
      native.cast<Void>(),
    );
    final accepted =
        ok != 0 || native.ref.overlapped.internalResult != _submitSentinel;
    if (!accepted) {
      // Rejected (kernel never touched the OVERLAPPED) — unregister +
      // pair the Timer bookkeeping + three-part free + throw (nothing
      // will ever touch buf, immediate release is safe).
      final err = getLastError(); // supporting code on the rejection path only
      cancelThreadpoolIo(tpIo);
      _pendingControl.remove(id);
      calloc.free(native);
      calloc.free(setup);
      calloc.free(buffer);
      throw mapWinControlError(err, what);
    }
    if (timeout != null) {
      // Arm the timer after acceptance (arming in the synchronous
      // section is race-free); table lookup guards lateness — absent
      // record = already completed, no-op.
      ctl.timer = Timer(timeout, () {
        final rec = _pendingControl[id];
        if (rec == null) return;
        rec.timedOut = true;
        // Single-OVERLAPPED cancellation (only this transfer, not other
        // in-flight IO on the handle). FALSE = completion already won.
        cancelIoEx(_file, rec.native.cast<Void>());
        // Disconnect leg backstop: on an unplugged device the
        // cancelled IRP never completes (the WinUSB platform fact), so
        // the timer re-arms itself as a grace deadline — the field
        // reassignment means the shared cancel sites (real callback,
        // close's synthetic settlement) cancel the grace too. A real
        // callback inside the window wins (settled first, delivery is
        // its own); the grace deadline then settles synthetically —
        // ControlTimeout typing (timedOut already set) — and abandons
        // the record (drain predicates stop waiting on it).
        rec.timer = Timer(kWindowsControlTimeoutGrace, () {
          final graceRec = _pendingControl[id];
          if (graceRec == null || graceRec.settled) return;
          graceRec.settled = true;
          graceRec.abandoned = true;
          graceRec.onCompleted(errorOperationAborted, 0, null);
          // Both bookkeeping passes of a real-callback removal: the
          // record stays in the table (b-form), but the live subset the
          // predicates read just lost its last member maybe.
          _maybeFreeDeferred(graceRec.owner);
          _maybeRunTeardown();
        });
      });
    }
    return completer.future;
  }

  /// Directed cancellation of in-flight control transfers (no synthetic
  /// settlement — the real callback carries it): [owner] null = all
  /// (device-level cancel seam), non-null = by interface (release).
  /// Per-record CancelIoEx → real 995 callbacks → Cancelled. Only sent
  /// when something is in flight; never touches a dead handle.
  ///
  /// [abandoning] = the release companion face: on a disconnected
  /// device the cancelled IRPs never complete, so release additionally
  /// sets each matched record's abandoned bit — the deferred free keyed
  /// on [hasOwnedInFlight] would otherwise wait on zombies forever
  /// (release-without-close hung). The record stays in
  /// the table (its real callback still reaps); on a live device the bit
  /// is inert for the outcome (the real callback arrives, delivers
  /// Cancelled, and removes the record anyway) — the earliest possible
  /// free it unlocks is still inside release's own synchronous section,
  /// the same instant the bulk-side deferred branch frees after its
  /// directed cancellation.
  /// The device-level cancel seam keeps abandoning off — it is the
  /// convenience-layer timeout carrier, not a lifecycle wrap-up.
  void cancelPendingControl({
    WindowsInterfaceHandle? owner,
    bool abandoning = false,
  }) {
    if (_closed) return;
    for (final ctl in _pendingControl.values) {
      if (owner != null && !identical(ctl.owner, owner)) continue;
      if (ctl.abandoned) {
        continue; // already abandoned — CancelIoEx resent needlessly
      }
      if (abandoning) ctl.abandoned = true;
      cancelIoEx(_file, ctl.native.cast<Void>());
    }
  }

  /// Synthetic settlement of in-flight controls (close backstop): the
  /// real callback may never arrive (unplugged in-flight IO does not
  /// complete on its own) — settle now, never hang. **Removes no record,
  /// frees nothing** — only sets settled (and the abandoned bit:
  /// post-close every in-table record is a zombie by construction —
  /// [submitControl] refuses torn-down groups — so the drain predicates
  /// must not wait on any of them); the real callback reaps (the kernel
  /// may still DMA-write buf under async CancelIoEx retirement). The
  /// settled skip keeps already-abandoned records (grace / release
  /// companion) untouched — no re-settlement, no double delivery.
  void _settleControlSynthetically() {
    for (final ctl in _pendingControl.values.toList()) {
      if (ctl.settled) continue; // already delivered (grace / earlier pass)
      ctl.settled = true;
      ctl.abandoned = true;
      ctl.timer?.cancel();
      // 995 goes through onCompleted's combined classification: if the
      // user-space timeout timer already fired (timedOut set), this
      // classifies as ControlTimeout — whichever fired first settles.
      ctl.onCompleted(errorOperationAborted, 0, null);
    }
  }

  /// Single-transfer cancellation (the convenience-layer timeout
  /// carrier). Record absent = completed / torn down — no-op.
  void cancelOne(int transferId) {
    if (_closed) {
      return; // handle closed — don't reuse the id (would cancel unrelated IO)
    }
    final rec = _pending[transferId];
    if (rec == null) return;
    // FALSE = late cancellation of a completed transfer — ignore.
    cancelIoEx(_file, rec.native.cast<Void>());
  }

  /// Single-transfer abandonment (the synthesized-settlement
  /// companion primitive; the group-side landing point of
  /// [BackendInterfaceHandle.abandonTransfer]). Control ids are
  /// unreachable here by construction — they live in the disjoint
  /// high-bit range ([kWindowsControlIdBase]) and never enter
  /// [_pending], so the lookup is a structural no-op for them (the
  /// control plane's own abandonment is the [_PendingControl.abandoned]
  /// bit, a different mechanism — b-form, record stays in table).
  /// The record leaves
  /// [_pending] immediately (drain predicates stop waiting for it)
  /// and enters [_abandoned] (the teardown-pin criterion). Record
  /// absent = already completed / already abandoned — no-op. The
  /// native record (the libc-malloc'd `_WinTransfer`) is left
  /// untouched: a late real callback frees it before the table
  /// lookup exactly as before (it carries its own id, no table
  /// needed); one that never arrives leaks boundedly per in-flight
  /// record. Two bookkeeping passes follow the removal: the
  /// deferred interface-release check (that interface's in-flight
  /// count may have reached zero) and the drain check (the group
  /// may be waiting on this last record to tear down).
  void abandonOne(int transferId) {
    final rec = _pending.remove(transferId);
    if (rec == null) return;
    _abandoned.add(transferId);
    _maybeFreeDeferred(rec.owner);
    _maybeRunTeardown();
  }

  /// In-group claim: first interface → shared handle; others →
  /// GetAssociatedInterface(delta − 1), the derived handle owned by the
  /// interface (freed on release).
  int claim(int interfaceNumber) {
    if (_claimed.contains(interfaceNumber)) {
      throw UsbBusyException(
        'dusb: interface $interfaceNumber is already claimed by this handle (Windows backend)',
      );
    }
    if (interfaceNumber == firstInterface) {
      return _firstHandle!;
    }
    final out = calloc<IntPtr>();
    try {
      if (winUsbGetAssociatedInterface(
            _firstHandle!,
            interfaceNumber - firstInterface - 1,
            out,
          ) ==
          0) {
        return out.value;
      }
      final err = getLastError();
      if (err == errorNoMoreItems) {
        throw UsbNotFoundException(
          'dusb: interface $interfaceNumber nonexistent (associated-interface enumeration exhausted)',
          osErrorCode: err,
        );
      }
      throw mapWinControlError(
        err,
        'claim of interface $interfaceNumber (GetAssociatedInterface)',
      );
    } finally {
      calloc.free(out);
    }
  }

  bool contains(int interfaceNumber) => _claimed.contains(interfaceNumber);

  void markClaimed(int interfaceNumber) => _claimed.add(interfaceNumber);

  /// Bookkeeping removal on interface return (feeds the empty-group check; the handle free is the interface's).
  void forget(int interfaceNumber) => _claimed.remove(interfaceNumber);

  bool get isEmpty => _claimed.isEmpty;

  // ----- group-side bookkeeping for deferred derived-handle frees -----

  /// Interface → deferred derived WinUSB handle (registered when release
  /// finds in-flight records); [_maybeFreeDeferred] frees once both
  /// tables drain. The forced tier pins the group into keep-alive — a
  /// never-arriving callback skips the free (see [_runTeardownNow]).
  final Map<WindowsInterfaceHandle, int> _deferredInterfaceFrees = {};

  /// Whether this interface has live records in either table
  /// (identical-ownership check; the release-deferred-free key).
  /// Abandoned control zombies do not count: on a disconnected
  /// device their IRPs never complete, so waiting on them would hang
  /// the deferred free — and with it `nativeReleased` — forever.
  bool hasOwnedInFlight(WindowsInterfaceHandle owner) {
    for (final rec in _pending.values) {
      if (identical(rec.owner, owner)) return true;
    }
    for (final ctl in _pendingControl.values) {
      if (!ctl.abandoned && identical(ctl.owner, owner)) return true;
    }
    return false;
  }

  /// Directed wrap-up of this interface's in-flight pipe transfers
  /// (pipe sibling of [cancelPendingControl], for the deferred-free
  /// branch); a torn-down group is backstopped by CancelIoEx(file, null).
  void cancelOwnedPipeTransfers(WindowsInterfaceHandle owner) {
    if (_closed) return;
    for (final rec in _pending.values) {
      if (!identical(rec.owner, owner)) continue;
      cancelIoEx(_file, rec.native.cast<Void>());
    }
  }

  /// Deferred-release registration (freed when the interface's records all drain).
  void deferInterfaceFree(WindowsInterfaceHandle owner, int winusbHandle) {
    _deferredInterfaceFrees[owner] = winusbHandle;
  }

  /// Post-drain deferred-free check: both tables empty for the interface
  /// → free + delist + complete the interface-side wait
  /// ([WindowsInterfaceHandle.nativeReleased]).
  void _maybeFreeDeferred(WindowsInterfaceHandle owner) {
    final handle = _deferredInterfaceFrees[owner];
    if (handle == null) return;
    if (hasOwnedInFlight(owner)) return;
    _deferredInterfaceFrees.remove(owner);
    winUsbFree(handle);
    owner._completeDeferredFree();
  }

  /// Group torn-down state (dangling-handle guard for interface-side
  /// primitives; under forced teardown the TP_IO / callable may still
  /// live in keep-alive).
  bool get isClosed => _closed;

  /// Whole-group teardown (idempotent): **native faces (TP_IO / listener
  /// / WinUSB handle / file handle) close only after draining**
  /// (event-driven — the last record of [_pending] / [_pendingControl]
  /// leaving triggers it; a Timer.run poll backstops). Completion signal
  /// = [teardownDone].
  ///
  /// Why drain first: CancelIoEx **retires asynchronously** — a cancelled
  /// IO's kernel completion lands after the call, still riding the TP_IO
  /// callback; closing the callable right after CancelIoEx makes a late
  /// completion crash the VM. Records leave only in [_onTpIoComplete], so
  /// a drained table means every completion was delivered.
  ///
  /// **Three tiers**: drain (event-driven) → wait (turn + wall-clock
  /// gate, 60s — a full-tree unplug drains naturally inside it) →
  /// forced, closing only the **exclusive resources** (first handle +
  /// file — the sole dependency of "close returns → reopen works") and
  /// pinning TP_IO / callable / records into a process-wide keep-alive (a
  /// late completion reaps or drops idempotently; leak bounded by the
  /// in-flight count).
  ///
  /// Until teardown completes the interface cannot be reopened (WinUSB
  /// paths open exclusively) — [WindowsDeviceHandle.nativeReleased]
  /// joins this Future and the core awaits it.
  void close() {
    if (_closed) return;
    _closed = true;
    _teardownDone = Completer<void>();
    _teardownClock = Stopwatch()..start(); // wait-tier wall-clock gate
    // Wrap up in-flight IO: CancelIoEx(file, null) makes everything
    // complete with aborted **real callbacks** (never hangs). The normal
    // path already drained via the core's orchestration — this is the
    // Finalizer-bypass / dispose backstop.
    cancelIoEx(_file, nullptr);
    // Synthetic settlement of in-flight controls: their Futures bypass
    // the registry (the core has no wait face for them) — the real
    // callback may never arrive, so settle now and never hang; records
    // stay in the table (real callback reaps) but are abandoned, so
    // the drain predicates below read past them (otherwise the
    // teardown would wait on zombies up to the 60s forced gate).
    _settleControlSynthetically();
    // Stash the three native references now (later submits see null →
    // disconnected / throw, never touching doomed handles); the teardown
    // face reads the bag (empty = already torn down).
    _teardownBag = (
      tpIo: _tpIo,
      ioCallable: _ioCallable,
      firstHandle: _firstHandle,
    );
    _tpIo = null;
    _ioCallable = null;
    _firstHandle = null;
    _maybeRunTeardown(); // empty tables (rollback / clean close) tear down now
    if (_teardownBag != null) {
      _scheduleTeardownFallback(0); // backstop for the event-driven teardown
    }
  }

  /// Teardown completion signal (already-complete before close; completes with teardown after).
  Future<void> get teardownDone =>
      _teardownDone?.future ?? Future<void>.value();

  /// Whether teardown completed (the cleanup bit for
  /// [WindowsDeviceHandle._noteGroupClosed]; meaningful only after close).
  bool get isTeardownComplete => _teardownDone?.isCompleted ?? false;

  Completer<void>? _teardownDone;

  /// Teardown bag (filled by close's synchronous section; consumed and
  /// nulled by [_runTeardownNow] — the idempotence bit).
  _TeardownBag? _teardownBag;

  /// Post-close drain trigger (called after every [_onTpIoComplete] removal
  /// and every control-plane abandonment — zombies leave only in their real
  /// callback, which re-enters here through the removal path).
  void _maybeRunTeardown() {
    if (!_closed) return;
    // Live subset only: abandoned control zombies must not hold
    // the drain hostage — a disconnect-window accept would otherwise
    // park the teardown on the 60s forced gate.
    if (_pending.isNotEmpty || _hasLiveControl) return;
    if (_teardownBag != null) {
      _runTeardownNow();
      return;
    }
    // Late drain after the forced tier: no further completion
    // callbacks will arrive, so TP_IO / the callable are closed
    // explicitly before the keep-alive entry is removed; dropping
    // the Dart reference alone frees no native resource. Must not
    // release while abandoned records are present: the invariant
    // "both tables empty ⇒ all kernel IRPs terminated" is broken
    // by abandonment — the IRPs in [_abandoned] still hang on
    // this callable, and closing it now would let their late
    // callbacks hit a closed callable = VM crash. Abandoned control
    // zombies ([_pendingControl] records) hang on it the same way —
    // the release branch waits for both sets to clear.
    // The release branch runs only once the last abandoned record
    // is cleared late (removed from _abandoned in the rec==null
    // branch of [_onTpIoComplete] / removed from _pendingControl
    // in the control branch, re-entering here); one that never
    // arrives keeps the pin for the process lifetime (bounded
    // leak, see [_abandoned] / [_PendingControl.abandoned]).
    final pinned = _pinnedBag;
    if (pinned != null && _abandoned.isEmpty && _pendingControl.isEmpty) {
      if (pinned.tpIo != null) closeThreadpoolIo(pinned.tpIo!);
      pinned.ioCallable?.close();
      teardownKeepAlive.remove(pinned);
      _pinnedBag = null;
    }
  }

  /// Stopwatch for the wait-tier wall-clock gate (started at close).
  Stopwatch? _teardownClock;

  /// Bag reference pinned into keep-alive by the forced tier (late-drain self-clear bit).
  _TeardownBag? _pinnedBag;

  /// Wait-tier poll (bounded slow wake — late completion messages drain
  /// the tables between turns; exits once the bag is empty).
  void _scheduleTeardownFallback(int turn) {
    Timer(_teardownPollInterval, () {
      if (_teardownBag == null) {
        return; // already torn down (event-driven face won)
      }
      if (_pending.isEmpty && !_hasLiveControl) {
        // Live subset drained — zombies stay for the forced tier's pin.
        _runTeardownNow();
        return;
      }
      if (!teardownForceDue(turns: turn, elapsed: _teardownClock!.elapsed)) {
        _scheduleTeardownFallback(turn + 1);
        return;
      }
      _runTeardownNow(forced: true); // forced tier (see [close])
    });
  }

  /// Wait-tier turn gate (backstop for wall-clock anomalies; normally
  /// wall-clock fires first: 100ms × 2000 turns = 200s > 60s).
  static const int _teardownMaxTurns = 2000;

  /// Wait-tier wall-clock gate (60s — a full-tree unplug drains its
  /// in-flight URBs well inside it).
  static const Duration _teardownMaxWait = Duration(seconds: 60);

  /// Wait-tier poll interval (bounded slow wake; idle cost ~0.1% of one
  /// core).
  static const Duration _teardownPollInterval = Duration(milliseconds: 100);

  /// Process-wide keep-alive registry: the forced tier pins the teardown
  /// bag here — the bag holds the listener callable → bound method →
  /// group and in-flight records stay reachable (a late completion hits
  /// a live chain; [_onTpIoComplete] reaps or drops idempotently).
  /// Entries self-clear once late records drain, or at process exit.
  @visibleForTesting
  static final List<Object> teardownKeepAlive = [];

  void _runTeardownNow({bool forced = false}) {
    final bag = _teardownBag;
    if (bag == null) return; // already torn down / never bagged
    _teardownBag = null;
    // An abandoned record still in the set means a kernel-side IRP
    // still hangs on this callable: a non-forced teardown would close
    // it and a late callback would crash the VM (the "tables empty ⇒
    // all completions delivered" invariant is broken by abandonment,
    // restored here; bounded leak documented on [_abandoned]).
    // An in-table control record forces the same way: post-close every
    // in-table control is abandoned by construction (submitControl
    // refuses torn-down groups), so a non-empty [_pendingControl] here
    // means exactly "control zombies present".
    final effectiveForced =
        forced || _abandoned.isNotEmpty || _pendingControl.isNotEmpty;
    if (effectiveForced) {
      // The forced tier closes only the exclusive resources: TP_IO /
      // callable / records are pinned into keep-alive (a late completion
      // hits a live chain and reaps idempotently); keep-alive is
      // released so the isolate can exit naturally afterwards.
      bag.ioCallable?.keepIsolateAlive = false;
      _pinnedBag = bag;
      teardownKeepAlive.add(bag);
    } else {
      if (bag.tpIo != null) {
        closeThreadpoolIo(
          bag.tpIo!,
        ); // waits for outstanding native callbacks (marshalling counts)
      }
      // Listener close (per-device listeners close with the device):
      // after closeThreadpoolIo — under the drain predicate no further
      // native calls remain, so closing only cuts future deliveries.
      bag.ioCallable?.close();
    }
    if (bag.firstHandle != null) winUsbFree(bag.firstHandle!);
    closeHandle(_file);
    if (effectiveForced) {
      // Deferred-free wait faces complete: the exclusive resources
      // are closed ("close returns → reopen works"), the rest belongs
      // to keep-alive; the real free still happens if a late record drains.
      for (final iface in _deferredInterfaceFrees.keys.toList()) {
        iface._completeDeferredFree();
      }
    }
    _teardownDone?.complete();
  }

  /// Shared SetPipePolicy DWORD helper (failure-ignoring — a dead handle
  /// fails later transfers with the real code; both call sites are
  /// warn-only).
  static void _setPipePolicyDword(
    int winusbHandle,
    int pipe,
    int policy,
    int value,
  ) {
    final v = calloc<Uint32>()..value = value;
    try {
      winUsbSetPipePolicy(winusbHandle, pipe, policy, 4, v.cast<Void>());
    } finally {
      calloc.free(v);
    }
  }

  /// Control-pipe PIPE_TRANSFER_TIMEOUT setter (failure-ignoring, as in
  /// nusb).
  static void _setControlTimeoutMs(int winusbHandle, int ms) =>
      _setPipePolicyDword(
        winusbHandle,
        winUsbControlPipeId,
        pipeTransferTimeout,
        ms,
      );

  static UsbException _mapOpenError(int err, ResolvedClaimTarget target) {
    switch (err) {
      case errorFileNotFound:
      case errorDeviceNotConnected:
      case errorNoSuchDevice:
        return UsbDisconnectedException(
          'dusb: WinUSB device interface open failed — unplugged or '
          're-enumerated between resolution and open (GetLastError $err)',
          osErrorCode: err,
        );
      case errorAccessDenied:
        return UsbPermissionDeniedException(
          'dusb: WinUSB device interface open denied (exclusive hold, or '
          'insufficient privilege; GetLastError $err)',
          osErrorCode: err,
        );
      default:
        return UsbUnknownException(
          'dusb: WinUSB device interface open / initialize failed (GetLastError $err)',
          osErrorCode: err,
        );
    }
  }
}

/// Windows interface handle: alt-setting family + interface-level control
/// transfers (**the only control-transfer carrier on Windows**, via the
/// group TP_IO chain + user-space timeouts) + release; bulk/interrupt
/// submission/cancellation (pipes address by this interface's WinUSB
/// handle — a WinUSB pipe is an endpoint, no pipeRef indirection).
final class WindowsInterfaceHandle implements BackendInterfaceHandle {
  WindowsInterfaceHandle._(
    this._owner,
    this._group,
    this._winusbHandle,
    this.interfaceNumber,
  ) : _isGroupFirst = interfaceNumber == _group.firstInterface {
    _group.markClaimed(interfaceNumber);
    // Control-pipe timeout baseline 0 at every handle acquisition point
    // (group first handle set at group open — redundant but harmless;
    // derived handles set here). The kernel never times out; the sole
    // timeout source is the user-space timer. Failures are ignored.
    _WinusbGroup._setControlTimeoutMs(_winusbHandle, 0);
  }

  final WindowsDeviceHandle _owner;
  final _WinusbGroup _group;

  /// This interface's WinUSB handle (group-first = group-shared; others = derived, self-held).
  final int _winusbHandle;

  final bool _isGroupFirst;

  @override
  final int interfaceNumber;

  bool _released = false;

  // ----- alt-setting family -----

  @override
  Future<int> queryAltSetting() async {
    _guardReleased();
    final alt = calloc<Uint8>();
    try {
      if (winUsbGetCurrentAlternateSetting(_winusbHandle, alt) == 0) {
        throw mapWinAltSettingError(
          getLastError(),
          'queryAltSetting(interface $interfaceNumber)',
        );
      }
      return alt.value;
    } finally {
      calloc.free(alt);
    }
  }

  @override
  Future<void> setAltSetting(int alternateSetting) async {
    _guardReleased();
    // The setting number passes by value (the PUCHAR form belongs to the
    // Get side's output parameter; Set takes UCHAR by value).
    if (winUsbSetCurrentAlternateSetting(_winusbHandle, alternateSetting) ==
        0) {
      throw mapWinAltSettingError(
        getLastError(),
        'setAltSetting(interface $interfaceNumber → $alternateSetting)',
      );
    }
  }

  // ----- interface-level control transfers (OVERLAPPED + group TP_IO chain) -----

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) async {
    _guardReleased();
    _guardRecipientIndex(request);
    _guardGroupAlive(_describeControl(request, 'IN'));
    // setup/buf ownership moves to the group record (the real callback
    // reaps — the kernel may still DMA-write buf before an async
    // CancelIoEx takes effect, so a caller-side finally free would be a
    // dangling window).
    final setup = _setupPacket(request, isIn: true, wLength: length);
    final buf = calloc<Uint8>(length == 0 ? 1 : length);
    // Errors surface via the Future (classification belongs to
    // submitControl's completion callback); IN-success data is copied
    // before freeing inside the real callback.
    final (_, _, data) = await _group.submitControl(
      winusbHandle: _winusbHandle,
      setup: setup,
      buffer: buf,
      length: length,
      isIn: true,
      timeout: timeout,
      what: _describeControl(request, 'IN'),
      owner: this,
    );
    return data!;
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) async {
    _guardReleased();
    _guardRecipientIndex(request);
    _guardGroupAlive(_describeControl(request, 'OUT'));
    final length = data?.length ?? 0; // zero data stage (wLength 0)
    // Ownership as on the IN face (above): the real callback reaps, the caller frees nothing.
    final setup = _setupPacket(request, isIn: false, wLength: length);
    final buf = calloc<Uint8>(length == 0 ? 1 : length);
    if (length > 0) buf.asTypedList(length).setAll(0, data!);
    final (_, n, _) = await _group.submitControl(
      winusbHandle: _winusbHandle,
      setup: setup,
      buffer: buf,
      length: length,
      isIn: false,
      timeout: timeout,
      what: _describeControl(request, 'OUT'),
      owner: this,
    );
    return n; // OUT: bytes ACKed by the device
  }

  /// Torn-down-group guard at control-transfer entries (a dead handle
  /// classifies as Disconnected, delivered as a Future error).
  void _guardGroupAlive(String what) {
    if (_group.isClosed) {
      throw UsbDisconnectedException(
        'dusb: device disconnected during $what (group torn down; Windows backend)',
      );
    }
  }

  /// WinUSB hard-rule enforcement: with recipient = interface, wIndex's
  /// low byte must be this interface's number — a request for the wrong
  /// interface silently goes nowhere and the device may hang in the
  /// status stage. Parameter errors go through [ArgumentError].
  void _guardRecipientIndex(UsbControlRequest request) {
    if (request.recipient == UsbRecipient.interface &&
        (request.index & 0xff) != interfaceNumber) {
      throw ArgumentError.value(
        request.index,
        'request.index',
        'with recipient=interface, the low byte of wIndex must be this '
            'interface number ($interfaceNumber) — a WinUSB hard rule; '
            'violating it silently drops the request and may hang the '
            'device',
      );
    }
  }

  /// Fills the 8-byte WINUSB_SETUP_PACKET (the [WinUsbSetupPacket] fields
  /// are the memory layout; `& 0xffff` is range paranoia — the core
  /// already validated the 16-bit fields).
  Pointer<WinUsbSetupPacket> _setupPacket(
    UsbControlRequest request, {
    required bool isIn,
    required int wLength,
  }) {
    final p = calloc<WinUsbSetupPacket>();
    p.ref
      ..requestType = assembleControlRequestType(request, isIn: isIn)
      ..request = request.request
      ..value = request.value & 0xffff
      ..index = request.index & 0xffff
      ..length = wLength & 0xffff;
    return p;
  }

  static String _describeControl(UsbControlRequest request, String dir) =>
      'control $dir(request 0x${request.request.toRadixString(16)}, '
      'value 0x${request.value.toRadixString(16)}, '
      'index 0x${request.index.toRadixString(16)})';

  // ----- transfer submission and cancellation -----

  /// Submission guard for released interfaces: the derived handle may
  /// already be freed (or its deferred free in flight) — touching it is
  /// dangling UB, and the group-level _tpIo null check cannot cover
  /// "interface returned but group alive". Never enter the system —
  /// deliver disconnected asynchronously.
  bool _submitGuarded({
    required int transferId,
    required int endpointAddress,
    required Pointer<Uint8> buffer,
    required int length,
    required bool isIn,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    if (_released) {
      _group.completeSubmissionLater(transferId, onCompleted, errorBadCommand);
      return false;
    }
    if (isIn) {
      _maybeApplyRawIo(
        endpointAddress,
      ); // best-effort on first sight of an IN endpoint
    }
    return _group.submit(
      transferId: transferId,
      endpointAddress: endpointAddress,
      winusbHandle: _winusbHandle,
      buffer: buffer,
      length: length,
      isIn: isIn,
      owner: this,
      onCompleted: onCompleted,
    );
  }

  // ----- RAW_IO pipe policy -----

  /// RAW_IO on by default (nusb enables it unconditionally on IN
  /// endpoints, warn-only). `-DDUSB_RAW_IO=0` / `=false` turns it off
  /// (escape hatch), `=1` / `=true` turns it on explicitly, unrecognized
  /// values keep the default. The explicit string test matters:
  /// bool.fromEnvironment only recognizes exact true/false, so `=0`
  /// would silently fall to defaultValue — a default flip must not take
  /// the defaultValue route.
  static const String _rawIoEnv = String.fromEnvironment('DUSB_RAW_IO');
  static const bool rawIoEnabled = _rawIoEnv != '0' && _rawIoEnv != 'false';

  /// Endpoints with RAW_IO already applied on this handle — the simplest
  /// (handle, address) composite key (a group-level address-keyed set
  /// would skip across interfaces: two interfaces can each own 0x81).
  final Set<int> _rawIoApplied = {};

  /// Best-effort `SetPipePolicy(RAW_IO=0x07, 1)` on the first IN submit
  /// per (handle, endpoint) — bypasses WinUSB's default read batching.
  /// Failures are ignored: an interrupt IN rejecting RAW_IO just means
  /// bulk-only effect (warn-only).
  void _maybeApplyRawIo(int endpointAddress) {
    if (!rawIoEnabled) return;
    if (!_rawIoApplied.add(endpointAddress)) return; // first sight only
    // Return value deliberately unchecked (best-effort).
    _WinusbGroup._setPipePolicyDword(
      _winusbHandle,
      endpointAddress,
      rawIoPolicy,
      1,
    );
  }

  @override
  bool submitIn({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    // endpointType is ignored (WinUSB pipe handles are typed at assembly
    // time).
    return _submitGuarded(
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      isIn: true,
      onCompleted: onCompleted,
    );
  }

  @override
  bool submitOut({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    // length = 0 sends a ZLP (documented WinUsb_WritePipe behavior; the
    // public layer's zero-length rejection is core-side and never
    // reaches here). endpointType ignored as in submitIn.
    return _submitGuarded(
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      isIn: false,
      onCompleted: onCompleted,
    );
  }

  @override
  void cancelEndpoint(int endpointAddress) {
    // AbortPipe = whole-endpoint cancellation: in-flight IO completes via
    // real ERROR_OPERATION_ABORTED callbacks (no synthesis); snapshot
    // semantics — later submissions unaffected. Failures ignored; released
    // interfaces / torn-down groups never touch a dangling handle.
    if (!_released && !_group.isClosed) {
      winUsbAbortPipe(_winusbHandle, endpointAddress);
    }
  }

  @override
  void cancelTransfer(int transferId) {
    _group.cancelOne(transferId);
  }

  @override
  void abandonTransfer(int transferId) {
    _group.abandonOne(transferId);
  }

  @override
  Future<void> clearHalt(int endpointAddress) async {
    // The seam is async-signatured; the implementation stays sync FFI.
    _guardReleased();
    // ResetPipe = CLEAR_FEATURE(ENDPOINT_HALT) + data toggle reset (the
    // clearHalt primitive). Failure codes are officially undocumented —
    // disconnect codes mirror the submit side, the rest are Unknown with
    // the code; a torn-down group classifies as Disconnected.
    if (_group.isClosed) {
      throw UsbDisconnectedException(
        'dusb: device disconnected while clearing the STALL of endpoint '
        '0x${endpointAddress.toRadixString(16)} (group torn down)',
      );
    }
    if (winUsbResetPipe(_winusbHandle, endpointAddress) == 0) {
      final err = getLastError();
      throw switch (err) {
        errorFileNotFound ||
        errorDeviceNotConnected ||
        errorNoSuchDevice ||
        errorBadCommand => UsbDisconnectedException(
          'dusb: device disconnected while clearing the STALL of endpoint '
          '0x${endpointAddress.toRadixString(16)}',
          osErrorCode: err,
        ),
        _ => UsbUnknownException(
          'dusb: ResetPipe(0x${endpointAddress.toRadixString(16)}) failed '
          '(GetLastError $err)',
          osErrorCode: err,
        ),
      };
    }
  }

  // ----- release -----

  /// Deferred-free completion face — when release finds in-flight
  /// records, the derived handle's free waits for them to drain.
  Completer<void>? _deferredFreeDone;

  @override
  Future<void> get nativeReleased {
    final done = _deferredFreeDone;
    if (done != null) return done.future;
    // Interface-level native release: group-first handles belong to the
    // group (its teardownDone; already-complete while the group lives);
    // immediately freed derived handles are already released when release
    // returns — always an already-complete Future.
    return _group.teardownDone;
  }

  /// Deferred-free wait completion (idempotent — triggered at both the drain and the forced teardown).
  void _completeDeferredFree() {
    final done = _deferredFreeDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  @override
  void release() {
    if (_released) return; // idempotent
    _released = true;
    // Directed cancellation of this interface's in-flight controls
    // ("cancel everything and wait for settlement"): per-record
    // CancelIoEx, the real callbacks carrying the wait as Cancelled;
    // needed while the group lives (multi-interface), and close's
    // CancelIoEx(file, null) + synthetic settlement backstop the rest.
    // Abandoning face: on a disconnected device those callbacks
    // never arrive — the abandoned bit releases the deferred-free key
    // (see [cancelPendingControl]).
    _group.cancelPendingControl(owner: this, abandoning: true);
    // Derived-handle release decision: in-flight records → directed
    // wrap-up + deferred free (an immediate free leaves in-flight
    // OVERLAPPEDs dangling); group-first belongs to the group, no
    // in-flight → free now (normal path unchanged).
    switch (releaseFreeDecision(
      isGroupFirst: _isGroupFirst,
      hasOwnedInFlight: _group.hasOwnedInFlight(this),
    )) {
      case ReleaseFreeDecision.groupOwned:
        break; // group-first handle belongs to the group — freed at group close
      case ReleaseFreeDecision.immediate:
        winUsbFree(_winusbHandle);
      case ReleaseFreeDecision.deferred:
        _group.cancelOwnedPipeTransfers(this);
        _group.deferInterfaceFree(this, _winusbHandle);
        _deferredFreeDone = Completer<void>();
    }
    _group.forget(interfaceNumber);
    if (_group.isEmpty) {
      _owner._groups.remove(_group.firstInterface);
      _group.close();
      // Register the teardown completion face (drain teardown is async — the reopen semantic waits).
      _owner._noteGroupClosed(_group);
    }
  }

  /// Post-release primitive guard (the core already freezes the
  /// interface; same defense backend-side, macOS / fake parity).
  void _guardReleased() {
    if (_released) {
      throw StateError(
        'dusb: interface $interfaceNumber already released (Windows backend)',
      );
    }
  }
}
