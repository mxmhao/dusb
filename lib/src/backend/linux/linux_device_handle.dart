/// Linux backend handle for an opened device: claim chain / detach / ep0
/// control carrier / the URB transfer lane / reset & setConfiguration
/// finalization / kernel-cached descriptor blob / the control-plane helper
/// hand-off.
///
/// Control-plane execution: open / claim / release / reset /
/// setConfiguration / setAltSetting / clearHalt / detach·attach / close all
/// run on the control-plane helper isolate ([linux_control_plane.dart]) —
/// usbfs control ioctls have no kernel timeout bound and a synchronous
/// section would freeze the whole owning isolate; hanging faces only hang
/// the helper. This layer owns the guards, state application, and the
/// dispose mutex protocol (in-flight bookkeeping / cancel-scope sweep /
/// invalidation in-flight flag + deferred-reap flush). FFI staying on the
/// owning isolate: URB submit / DISCARDURB (non-blocking submit), mmap slot
/// allocation, descriptor blob read(2) (kernel cache), ep0 control
/// transfers (URB-based — transfer lane, not control plane).
///
/// reset / setConfiguration finalization: taking effect batch-finalizes
/// in-flight IO as invalidated (typed outcomes; -ESHUTDOWN is shared with
/// release kills and not classifiable by code value — attribution is by
/// initiator). Unlike macOS, after RESET the fd stays open and the kernel
/// object survives (devnum unchanged) — interface handles are not
/// orphaned; voiding their IO is a semantic-domain ruling, uniform across
/// platforms. Deferred reaps: the kernel kills in-flight URBs while the
/// ioctl runs, so pump reaps usually arrive before the helper response —
/// reaps for that fd are held during the invalidation window and flushed
/// after the response applies (killed reaps reaped as abandoned on
/// success; real results delivered on failure).
///
/// Claim semantics: plain path = `USBDEVFS_CLAIMINTERFACE` (the kernel
/// treats a repeated self-claim as idempotent success, but the library
/// uniformly reports Busy); `detachKernelDriver: true` =
/// `USBDEVFS_DISCONNECT_CLAIM` (one atomic ioctl). detach / attach forward
/// kernel `DISCONNECT` / `CONNECT`; ENODATA (no driver bound) / EBUSY
/// (driver already bound) are idempotent successes.
library;

import 'dart:async';

import 'dart:ffi';
import 'dart:typed_data';

import '../../backend.dart';
import '../../buffer_pool.dart';
import '../../descriptors.dart';
import '../../exceptions.dart';
import '../../transfer.dart';
import '../control_flight.dart';
import '../control_request_type.dart';
import '../descriptor_two_phase.dart';
import 'linux_backend.dart';
import 'linux_control_plane.dart';
import 'linux_usbfs.dart';

/// Kernel-cache blob → device descriptor slice.
///
/// Blob layout = 18-byte device header + concatenated configs. A truncated
/// blob (< 18 bytes) returns as-is — precise erroring belongs to
/// [parseDeviceDescriptor] (malformed = FormatException).
Uint8List deviceDescriptorFromBlob(Uint8List blob) =>
    blob.sublist(0, blob.length >= 18 ? 18 : blob.length);

/// Kernel-cache blob → the [index]-th configuration slice (concatenated
/// configs advance by wTotalLength).
///
/// Malformed target segment: tail truncation (wTotalLength past the blob
/// end / header < 4 bytes) is sliced as-is from the remaining bytes —
/// precise erroring belongs to [parseConfigurationDescriptor]. Walk
/// derailment (an earlier config header truncated / wTotalLength < 9 /
/// index past the config count) cannot locate the target and throws
/// [FormatException] (bad descriptors are data errors).
Uint8List configurationDescriptorFromBlob(Uint8List blob, int index) {
  int totalAt(int offset) => blob[offset + 2] | (blob[offset + 3] << 8);
  var offset = 18; // skip the device header
  for (var i = 0; ; i++) {
    if (offset >= blob.length) {
      throw FormatException(
        'blob has fewer configurations than requested: index $index, '
        '${i == 0 ? 'the blob has no configuration segments' : 'the blob has only $i configuration segment(s)'}'
        ' (blob is ${blob.length} bytes)',
      );
    }
    if (i == index) {
      // Target segment: slice by wTotalLength, clamped to the blob end on
      // tail truncation; a header under 4 bytes returns the remainder.
      if (blob.length - offset >= 4) {
        final total = totalAt(offset);
        final end = offset + total;
        return blob.sublist(offset, end > blob.length ? blob.length : end);
      }
      return blob.sublist(offset);
    }
    // Skip segment i: needs a 9-byte header and wTotalLength ≥ 9.
    if (blob.length - offset < 9) {
      throw FormatException(
        'blob segment $i configuration header truncated '
        '(offset $offset, ${blob.length - offset} bytes left < 9); '
        'cannot advance to index $index',
      );
    }
    final total = totalAt(offset);
    if (total < 9) {
      throw FormatException(
        'blob segment $i has an illegal wTotalLength $total (< 9); '
        'cannot advance to index $index',
      );
    }
    offset += total;
  }
}

class LinuxDeviceHandle implements BackendDeviceHandle {
  LinuxDeviceHandle._(
    this._backend,
    this._fd,
    this.deviceId,
    bool mmapCapable,
    this._descriptorBlob,
  ) : _mmapCapable = mmapCapable;

  final LinuxBackend _backend;

  final int _fd;

  /// Device fd (backend reconciliation key — submit / reap / routing; also
  /// handed to the control-plane helper — process-global).
  int get fd => _fd;

  /// Device identity (from openDevice; fd-removal broadcast payload —
  /// taken from the routing entry after fd-reuse defense, not the message).
  final BackendDeviceId deviceId;

  /// Platform capability (contract): single-transfer cancel exists
  /// (per-URB DISCARDURB) — timed calls and pipelines coexist.
  @override
  bool get interruptTimedExclusive => false;

  /// Platform capability (contract): `USBDEVFS_CAP_MMAP` probed once at
  /// open-assembly on the helper (fd fresh, constant afterwards). Set =
  /// the pool uses the mmap DMA region (DMA-direct true); unset / probe
  /// failure (open→disconnect race, -ENODEV) conservatively stays malloc
  /// (false).
  @override
  bool get bufferDmaDirect => _mmapCapable;

  /// mmap capability (from the helper response at assembly; the URB submit
  /// face needs no change — the kernel recognizes mmap regions by buffer
  /// address and maps DMA directly).
  final bool _mmapCapable;

  /// Pool slot allocator (contract): mmap DMA region factory (same probe
  /// source as [bufferDmaDirect] — consistent by construction). Allocation
  /// failure (ENOMEM = the usbfs global memory cap, 16MB by default)
  /// throws honestly — with isZeroCopy already true, silently degrading to
  /// malloc would be a lie.
  @override
  PoolSlotFactory? get bufferSlotFactory =>
      _mmapCapable ? _mmapSlotFactory : null;

  PoolSlot _mmapSlotFactory(int length) {
    final addr = usbfsMmapDma(_fd, length);
    if (addr == nullptr) {
      final errno = currentErrno();
      final cause = errno == enomem
          ? 'the kernel usbfs shared-memory cap (usbfs_memory_mb, 16MB by default) is exhausted'
          : 'errno $errno';
      throw UsbUnknownException(
        'dusb: mmap DMA region allocation failed ($length bytes, $cause); '
        'with isZeroCopy semantics there is no silent malloc fallback',
        osErrorCode: errno,
      );
    }
    return PoolSlot(addr, length, dispose: () => usbfsMunmap(addr, length));
  }

  final List<LinuxInterfaceHandle> _claims = [];

  bool _disposed = false;

  /// reset / setConfiguration has taken effect: set in the response-apply
  /// section — the kernel side happens while the helper ioctl runs (killing
  /// in-flight URBs), before the response reaches the owning isolate; the
  /// window is closed by the [_invalidationInFlight] flag. Operations
  /// arriving inside the window are rejected by [_guardInvalidated]
  /// (otherwise killed reaps would surface as Disconnected via -ESHUTDOWN,
  /// violating the type split — invalidated is not a disconnect cause).
  ///
  /// Unlike macOS, after RESET the fd stays open and the kernel object
  /// survives (devnum unchanged) — interface handles are not orphaned;
  /// voiding their IO is a semantic-domain ruling uniform across platforms.
  bool _invalidated = false;

  /// A reset / setConfiguration request is in flight: raised in the send
  /// section, cleared on any completion. Device-level operations arriving
  /// in the window are rejected as HandleInvalidated; pump reaps for the fd
  /// enter the deferred queue (Linux reaps structurally arrive before the
  /// response, unlike macOS).
  bool _invalidationInFlight = false;

  /// Control-plane flight ledger (shared skeleton of the dispose mutex
  /// protocol: roundTrip / sweep / await). The invalidation-window hook
  /// pair = the two flags + `noteInvalidationInFlight` registration +
  /// `drainDeferredReapsFor` flushing (the real platform difference from
  /// macOS's single-flag shape, kept here as a whole).
  late final ControlFlightLedger<LinuxControlCall, LinuxControlResult>
  _flightLedger = ControlFlightLedger<LinuxControlCall, LinuxControlResult>(
    (call) => _backend.controlPlane.call(call),
    invalidationWindow: (
      open: () {
        _invalidationInFlight = true;
        _backend.noteInvalidationInFlight(_fd, true);
      },
      close: () {
        _invalidationInFlight = false;
        _backend.noteInvalidationInFlight(_fd, false);
        _backend.drainDeferredReapsFor(_fd);
      },
    ),
  );

  /// Assembly entry (end of openDevice — the open FFI half already ran on
  /// the helper via [ControlOpen]; only owning-side state is assembled
  /// here, with mmap capability and descriptor blob from the response).
  static LinuxDeviceHandle create(
    LinuxBackend backend,
    int fd,
    BackendDeviceId deviceId, {
    required bool mmapCapable,
    required Uint8List descriptorBlob,
  }) => LinuxDeviceHandle._(backend, fd, deviceId, mmapCapable, descriptorBlob);

  /// Native teardown completion face: completed once close(fd) has landed
  /// in the helper queue.
  final Completer<void> _nativeReleasedCompleter = Completer<void>();

  void _guardDisposed() {
    if (_disposed) {
      throw StateError('dusb: handle already closed (Linux backend)');
    }
  }

  /// Voided-IO guard (device-level operations after reset /
  /// setConfiguration took effect or is in flight; see [_invalidated]).
  void _guardInvalidated() {
    if (_invalidated || _invalidationInFlight) {
      throw const UsbHandleInvalidatedException(
        'dusb: handle IO invalidated by reset/setConfiguration (Linux backend)',
      );
    }
  }

  // ----- Control-plane round trips (skeleton shared via [_flightLedger];
  //       this layer keeps guards, state application, and enqueueing) -----

  /// Interface-teardown enqueue (the FFI half of
  /// [LinuxInterfaceHandle.release]; errors ignored — close(fd) releasing
  /// all claims kernel-side is the final backstop). FIFO order: after all
  /// earlier requests, before any later device close. [done] = the
  /// interface-level nativeReleased completion face (completed on response
  /// or failure — the point is ordering, not outcome). [reattachKernelDriver]
  /// enqueues the rebind in the **same synchronous section** right after
  /// release (FIFO: release → attach → later close), fire-and-forget with
  /// errors swallowed. It must not be deferred to release's response
  /// callback — dispose's close enqueue would then jump ahead of the
  /// attach (landing on a closed fd, or the wrong device after fd reuse).
  void _queueInterfaceTeardown(
    int interfaceNumber,
    Completer<void>? done, {
    bool reattachKernelDriver = false,
  }) {
    unawaited(
      _backend.controlPlane
          .call(
            ControlReleaseInterface(fd: _fd, interfaceNumber: interfaceNumber),
          )
          .then(
            (_) {
              if (done != null && !done.isCompleted) done.complete();
            },
            onError: (_) {
              if (done != null && !done.isCompleted) done.complete();
            },
          ),
    );
    if (reattachKernelDriver) {
      unawaited(
        _backend.controlPlane
            .call(
              ControlAttachKernelDriver(
                fd: _fd,
                interfaceNumber: interfaceNumber,
              ),
            )
            .then((_) {}, onError: (_) {}),
      );
    }
  }

  // ----- ep0 control URB carrier (descriptors / control / alt queries) -----

  /// Control transfer (IN, URB carrier): bmRequestType assembled by the
  /// caller. Returns the received bytes (short reads truncated to
  /// actual_length). Non-null [origin] = interface-forwarded source for
  /// release-time targeted cancellation.
  Future<Uint8List> _controlIn(
    int requestType,
    int request,
    int value,
    int index,
    int length,
    Duration? timeout, {
    LinuxInterfaceHandle? origin,
  }) async {
    final (_, _, data) = await _submitControl(
      requestType: requestType,
      request: request,
      value: value,
      index: index,
      length: length,
      isIn: true,
      timeout: timeout,
      origin: origin,
    );
    return data ?? Uint8List(0);
  }

  /// Control transfer (OUT, URB carrier): returns the ACKed byte count.
  /// origin as [_controlIn].
  Future<int> _controlOut(
    int requestType,
    int request,
    int value,
    int index,
    Uint8List data,
    Duration? timeout, {
    LinuxInterfaceHandle? origin,
  }) async {
    final (_, n, _) = await _submitControl(
      requestType: requestType,
      request: request,
      value: value,
      index: index,
      outData: data,
      length: data.length,
      isIn: false,
      timeout: timeout,
      origin: origin,
    );
    return n;
  }

  /// Control submit shared section: completion unified as `(status,
  /// lenDone, data)`; failures map via [mapControlUrbCompletion] to
  /// device-level exceptions (throw domain). Submit rejection (SUBMITURB
  /// -1) throws synchronously in the backend and becomes a Future error
  /// through the async body. Timeout / cancellation: backend Timer +
  /// DISCARDURB.
  Future<(int, int, Uint8List?)> _submitControl({
    required int requestType,
    required int request,
    required int value,
    required int index,
    Uint8List? outData,
    required int length,
    required bool isIn,
    required Duration? timeout,
    LinuxInterfaceHandle? origin,
  }) {
    final completer = Completer<(int, int, Uint8List?)>();
    _backend.submitControlUrb(
      this,
      origin: origin,
      requestType: requestType,
      request: request,
      value: value,
      index: index,
      outData: outData,
      length: length,
      isIn: isIn,
      timeout: timeout,
      what:
          'control(bmRequestType 0x${requestType.toRadixString(16)}, '
          'request 0x${request.toRadixString(16)}, '
          'value 0x${value.toRadixString(16)}, '
          'index 0x${index.toRadixString(16)})',
      onResult: (status, lenDone, data, error) {
        if (error != null) {
          completer.completeError(error);
          return;
        }
        completer.complete((status ?? 0, lenDone, data));
      },
    );
    return completer.future;
  }

  // ----- BackendDeviceHandle: descriptor family (standard descriptors via
  //       the kernel-cache blob, the rest via ep0 two-phase reads) -----

  /// Descriptor blob (full kernel cache from usbfs `read(2)`): 18-byte
  /// device header + all configs concatenated. A construction-time field —
  /// carried by the [ControlOpen] response (or read owner-side by
  /// `openDeviceFromFd`); the device descriptor is validated before
  /// construction (open fails immediately on malformed data).
  ///
  /// Staleness boundary: a blob read failure during the open→disconnect
  /// race already surfaces as ControlFailed (fd reaped); after assembly, a
  /// re-enumeration leaves the snapshot semantics (the descriptor tree is
  /// the open-time view — the IO is voided, not the snapshot data).
  final Uint8List _descriptorBlob;

  @override
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async {
    _guardDisposed();
    // Layering: device index 0 / configuration = kernel-cache blob (zero
    // device round trips — a sick or slow device can no longer stall open).
    // Non-zero device index, strings, BOS, vendor-defined = ep0 two-phase
    // read (a single blind 255-byte read is rejected by some devices).
    switch (descriptorType) {
      case usbDescriptorTypeDevice:
        if (descriptorIndex == 0) {
          return deviceDescriptorFromBlob(_descriptorBlob);
        }
        return _readDescriptorTwoPhase(
          descriptorType,
          descriptorIndex,
          language,
          timeout,
        );
      case usbDescriptorTypeConfiguration:
        return configurationDescriptorFromBlob(
          _descriptorBlob,
          descriptorIndex,
        );
      default:
        // Strings / BOS / vendor-defined: direct ep0 GET_DESCRIPTOR.
        return _readDescriptorTwoPhase(
          descriptorType,
          descriptorIndex,
          language,
          timeout,
        );
    }
  }

  /// Generic ep0 two-phase read: read the 2 / 5-byte head for the declared
  /// full length, then read the full length. Head-length decision is the
  /// pure function in [descriptor_two_phase.dart] (BOS uses wTotalLength,
  /// not bLength).
  Future<Uint8List> _readDescriptorTwoPhase(
    int type,
    int index,
    int language,
    Duration? timeout,
  ) async {
    final head = await _ep0GetDescriptor(
      type,
      index,
      language,
      twoPhaseReadHeadLength(type),
      timeout,
    );
    final full = twoPhaseReadFullLength(type, head);
    if (full == 0) return head;
    return _ep0GetDescriptor(type, index, language, full, timeout);
  }

  Future<Uint8List> _ep0GetDescriptor(
    int type,
    int index,
    int language,
    int length,
    Duration? timeout,
  ) => _controlIn(0x80, 6, (type << 8) | index, language, length, timeout);

  // ----- BackendDeviceHandle: device-level control transfers -----

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) async {
    _guardDisposed();
    // The library core already rejects Duration.zero and invalid params.
    return _controlIn(
      assembleControlRequestType(request, isIn: true),
      request.request,
      request.value,
      request.index,
      length,
      timeout,
    );
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) async {
    _guardDisposed();
    final out = data ?? Uint8List(0); // zero data stage (wLength 0)
    return _controlOut(
      assembleControlRequestType(request, isIn: false),
      request.request,
      request.value,
      request.index,
      out,
      timeout,
    );
  }

  @override
  void cancelPendingControlTransfers() {
    // Control transfers are URB-carried (in flight across awaits) — real
    // cancellation: DISCARDURB every in-flight control URB of this handle;
    // the reap delivers Cancelled; first outcome wins; the dispose sweep
    // (finalizeControl) backstops the drain race.
    //
    // Control-plane half of the cancel scope: helper-round-trip members
    // (setConfiguration / setAltSetting) are synchronously cancelled here
    // (synthetic Cancelled, first wins); their real responses are awaited
    // into nativeReleased (FIFO-guaranteed). Idempotent.
    if (_disposed) return;
    _flightLedger.sweepCancelScope();
    _backend.cancelPendingControl(byHandle: this);
  }

  // ----- BackendDeviceHandle: kernel-driver family (Linux-only, helper) -----

  @override
  Future<void> detachKernelDriver(int interfaceNumber) async {
    // Async body: guards surface as Future errors.
    _guardDisposed();
    return _flightLedger.roundTrip<void>(
      ControlDetachKernelDriver(fd: _fd, interfaceNumber: interfaceNumber),
      cancelScope: false,
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
      },
    );
  }

  @override
  Future<void> attachKernelDriver(int interfaceNumber) async {
    _guardDisposed();
    return _flightLedger.roundTrip<void>(
      ControlAttachKernelDriver(fd: _fd, interfaceNumber: interfaceNumber),
      cancelScope: false,
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
      },
    );
  }

  // ----- BackendDeviceHandle: configuration family -----

  @override
  Future<void> setConfiguration(int configurationValue) async {
    // Async body: guards and the Busy precheck surface as Future errors.
    _guardDisposed();
    _guardInvalidated();
    // Own-handle claims → Busy. With zero claims no endpoint URB of this
    // fd can be in flight (bulk/interrupt SUBMITURB requires the claim,
    // kernel checkintf) — "in-flight + setconfig" is unconstructible for
    // the endpoint family; ep0 control URBs are the exception (no claim
    // needed). Other handles / processes / kernel drivers surface via the
    // ioctl's -EBUSY mapping; an in-flight claim (FIFO) sees an empty
    // table here and is arbitrated kernel-side by -EBUSY too.
    if (_claims.isNotEmpty) {
      throw UsbBusyException(
        'dusb: setConfiguration precondition violated — this handle already '
        'claims ${_claims.length} interface(s)',
      );
    }
    return _flightLedger.roundTrip<void>(
      ControlSetConfiguration(fd: _fd, configurationValue: configurationValue),
      cancelScope: true, // in the cancel scope (handle-level member)
      invalidating: true,
      apply: (reply) => _applyInvalidation(reply),
      lateSideEffects: _applyLateInvalidation,
    );
  }

  @override
  Future<void> reset() async {
    _guardDisposed();
    _guardInvalidated();
    // reset has no claim precheck (no mutual exclusion with claims — it
    // succeeds while holding one). Not in the cancel scope (natural
    // completion; dispose's in-flight wait orders it before the close tail).
    return _flightLedger.roundTrip<void>(
      ControlReset(fd: _fd),
      cancelScope: false,
      invalidating: true,
      apply: (reply) => _applyInvalidation(reply),
    );
  }

  /// reset / setConfiguration response application: failures rethrow;
  /// success → batch-finalize in-flight as invalidated + set the flag.
  void _applyInvalidation(LinuxControlResult reply) {
    if (reply is ControlFailed) throw reply.error;
    // The kernel already queued the killed URBs into completed (the first
    // reap after RESET returns them) — invalidated synthetic finalization
    // (typed outcome; -ESHUTDOWN is shared with release kills and not
    // classifiable by code value — attribution by initiator); late real
    // reaps are reaped as abandoned (window arrivals were deferred and
    // arrive with the flush after this application).
    _finalizeInFlight();
    // Control-plane twin (ep0 controls need no claim and can be in flight
    // inside the reset window — the invalidated typed outcome).
    _finalizeInFlightControl();
    _invalidated = true; // set in the response-apply section (window closed)
  }

  /// Late setConfiguration success after the dispose sweep (the kernel
  /// already reconfigured — library state must follow; the user face stays
  /// Cancelled).
  void _applyLateInvalidation(LinuxControlResult reply) {
    if (reply is ControlVoidDone) {
      _finalizeInFlight();
      _finalizeInFlightControl();
      _invalidated = true;
    }
  }

  /// In-flight finalization on reset / setConfiguration taking effect:
  /// batch-finalized as invalidated (typed like disconnect, distinct from
  /// it; never hangs).
  void _finalizeInFlight() {
    _backend.finalizeIo(
      (owner) => identical(owner.owner, this),
      BackendTransferError.invalidated,
    );
  }

  /// Control-plane twin: in-flight ep0 controls finalized as
  /// UsbTransferInvalidatedException (late real results only run the
  /// internal application; late reaps reaped as abandoned, not re-delivered).
  void _finalizeInFlightControl() {
    _backend.finalizeControl(
      (handle) => identical(handle, this),
      UsbTransferInvalidatedException(
        'dusb: in-flight control transfer finalized by reset/setConfiguration '
        'taking effect (Linux backend)',
      ),
    );
  }

  // ----- BackendDeviceHandle: claim chain -----

  @override
  Future<BackendInterfaceHandle> claimInterface(
    int interfaceNumber, {
    bool detachKernelDriver = false,
  }) {
    _guardDisposed();
    // Self-claim duplicate check (the kernel treats a repeated self-claim
    // as idempotent success; the library uniformly reports Busy).
    if (_claims.any((c) => c.interfaceNumber == interfaceNumber)) {
      throw UsbBusyException(
        'dusb: interface $interfaceNumber is already claimed by this handle '
        '(Linux backend self-claim check) — release it before claiming again',
      );
    }
    // The FFI half runs helper-side; this layer only guards and applies.
    // Linux: after reset the fd stays usable and interfaces are not
    // orphaned — claim carries no invalidated guard (unlike macOS).
    return _flightLedger.roundTrip<BackendInterfaceHandle>(
      ControlClaim(
        fd: _fd,
        interfaceNumber: interfaceNumber,
        detachKernelDriver: detachKernelDriver,
      ),
      cancelScope: false, // natural completion; the success face enters
      // the table via apply (dispose's claims snapshot closes the rest)
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
        final claimed = LinuxInterfaceHandle._(
          this,
          interfaceNumber,
          reattachKernelDriver: detachKernelDriver,
        );
        _claims.add(claimed);
        return claimed;
      },
    );
  }

  @override
  Future<void> get nativeReleased => _nativeReleasedCompleter.future;

  @override
  void dispose() {
    if (_disposed) return; // idempotent (contract)
    _disposed = true; // the no-new-IO guard takes effect now
    // Teardown is enqueued asynchronously (dispose mutex protocol; the
    // best-effort finalizer path does not wait — the OS reaps at exit).
    unawaited(_disposeTeardown());
  }

  /// Teardown orchestration: cancel-scope sweep (idempotent; backstops the
  /// finalizer bypass) → await in-flight control requests → owner-side
  /// bookkeeping (residual interface teardown + defensive finalization) →
  /// pump unregister (fd-reuse defense) → enqueue close(fd) (helper FIFO,
  /// after all earlier requests) → reap abandoned after the response →
  /// complete nativeReleased.
  Future<void> _disposeTeardown() async {
    _flightLedger.sweepCancelScope();
    await _flightLedger.awaitInFlight();
    // Explicit release of residual interfaces (the core close orchestration
    // should have gone first; this backstops the finalizer bypass). Errors
    // are swallowed — close(fd) releasing all claims kernel-side is the
    // final backstop.
    for (final claimed in List.of(_claims)) {
      try {
        claimed.release();
      } catch (_) {
        claimed._released = true;
        _claims.remove(claimed);
      }
    }
    // Handle-level defensive finalization: whatever survives the finalizer
    // bypass is finalized as Cancelled (the core's DISCARDURB already
    // fired; this catches the reap race; buffers reaped after close(fd)).
    _backend.finalizeIo(
      (owner) => identical(owner.owner, this),
      BackendTransferError.cancelled,
    );
    _backend.finalizeControl(
      (handle) => identical(handle, this),
      UsbTransferCancelledException(
        'dusb: handle close teardown — in-flight control transfers finalize '
        'as Cancelled (Linux backend)',
      ),
    );
    // Unregister from the pump before close (guards fd-number reuse — the
    // routing entry drops synchronously; an unregister arriving after
    // close at most leaves a harmless straggler, ignored via the missing
    // table entries).
    _backend.unregisterDeviceFd(_fd);
    // close(fd) enters the helper queue (FIFO: earlier control requests and
    // interface teardowns have landed). notExecuted consumption: a request
    // that never reached the helper means its close never runs — reap the
    // fd owner-side; a sent in-flight request (notExecuted = false) still
    // gets its close executed by the FIFO — **never double-close** (a
    // double close under fd reuse can hit someone else's resource, worse
    // than leaking until exit). Unexpected exception faces (executability
    // unknown) conservatively do not close: the OS reaps at process exit.
    try {
      final reply = await _backend.controlPlane.call(ControlClose(fd: _fd));
      if (reply is ControlFailed && reply.notExecuted) {
        usbfsClose(_fd);
      }
    } on Object {
      // The seam contract says call never throws (ControlFailed carrier);
      // this defends against an unexpected Future error itself.
    }
    // Reap abandoned after close (the fd's URBs are already cleared — no
    // reaper afterwards; late reaps ignored via missing table entries).
    _backend.reapAbandonedFor(_fd);
    if (!_nativeReleasedCompleter.isCompleted) {
      _nativeReleasedCompleter.complete();
    }
  }
}

/// Linux backend handle for a claimed interface: release / alt-setting
/// family / interface-level control forwarding / the URB submit face;
/// setAltSetting / clearHalt / release FFI halves run on the control-plane
/// helper — this layer keeps guards, bookkeeping, and submits.
class LinuxInterfaceHandle implements BackendInterfaceHandle {
  LinuxInterfaceHandle._(
    this._owner,
    this.interfaceNumber, {
    required this.reattachKernelDriver,
  });

  final LinuxDeviceHandle _owner;

  /// Owning device handle (backend reconciliation predicate).
  LinuxDeviceHandle get owner => _owner;

  @override
  final int interfaceNumber;

  /// Flag for a claim taken with `detachKernelDriver: true`: release
  /// enqueues a fire-and-forget CONNECT rebind after the teardown.
  /// Semantics: after release the kernel driver is rebound — a plain
  /// re-claim hits EBUSY (re-claiming requires `detachKernelDriver: true`
  /// again).
  final bool reattachKernelDriver;

  bool _released = false;

  void _guardReleased() {
    if (_released) {
      throw StateError(
        'dusb: interface $interfaceNumber already released (Linux backend)',
      );
    }
  }

  @override
  Future<int> queryAltSetting() async {
    _guardReleased();
    // GET_INTERFACE (standard, IN|Interface): 1-byte current alt value.
    // STALL (old devices without query support) surfaces as
    // UsbStallException. Runs on the control URB carrier — the only
    // control-family member left on the transfer lane (no helper round
    // trip; covered by the close-time cancel sweep).
    final out = await _owner._controlIn(0x81, 10, 0, interfaceNumber, 1, null);
    if (out.isEmpty) {
      throw UsbUnknownException(
        'dusb: GET_INTERFACE(interface $interfaceNumber) returned zero length',
      );
    }
    return out[0];
  }

  @override
  Future<void> setAltSetting(int alternateSetting) async {
    // Async body: guards surface as Future errors.
    _guardReleased();
    // In-flight Busy prechecks belong to the library core (the registry) —
    // this primitive only makes the call; the kernel destroys the
    // interface's pending URBs.
    return _owner._flightLedger.roundTrip<void>(
      ControlSetInterface(
        fd: _owner.fd,
        interfaceNumber: interfaceNumber,
        alternateSetting: alternateSetting,
      ),
      cancelScope: true, // cancel scope (interface member; queryAlt
      // goes through the transfer lane instead)
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
      },
    );
  }

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) {
    _guardReleased();
    // Interface-level control = device-level ep0 (wIndex low byte still the
    // interface number — no WinUSB-style restriction). origin = this marks
    // the interface ownership for release-time targeted cancellation.
    return _owner._controlIn(
      assembleControlRequestType(request, isIn: true),
      request.request,
      request.value,
      request.index,
      length,
      timeout,
      origin: this,
    );
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) {
    _guardReleased();
    final out = data ?? Uint8List(0);
    return _owner._controlOut(
      assembleControlRequestType(request, isIn: false),
      request.request,
      request.value,
      request.index,
      out,
      timeout,
      origin: this,
    );
  }

  // ----- Transfer lane: SUBMITURB / DISCARDURB / CLEAR_HALT -----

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
    // timeout ignored (contract: the Linux convenience-layer timeout is
    // the library core's Timer + cancelTransfer).
    return _owner._backend.submitUrb(
      this,
      transferId: transferId,
      endpointAddress: endpointAddress,
      endpointType: endpointType,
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
    return _owner._backend.submitUrb(
      this,
      transferId: transferId,
      endpointAddress: endpointAddress,
      endpointType: endpointType,
      buffer: buffer,
      length: length, // 0 = ZLP (contract)
      isIn: false,
      onCompleted: onCompleted,
    );
  }

  @override
  void cancelEndpoint(int endpointAddress) {
    // Per-URB DISCARDURB (snapshot semantics): unlink completes with
    // -ECANCELED / -ENOENT or already finished with data — everything
    // arrives via the reap, first outcome wins.
    _owner._backend.discardByEndpoint(this, endpointAddress);
  }

  @override
  void cancelTransfer(int transferId) {
    _owner._backend.discardByTransferId(transferId);
  }

  @override
  void abandonTransfer(int transferId) {
    // Always a no-op: usbfs cancels always settle through reap (an
    // unlink lands as -ECANCELED / -ENOENT or completes with data,
    // whichever comes first), so a record synthesized-settled
    // elsewhere still leaves the table through its real completion
    // path — no permanently-stuck IRP exists here.
  }

  @override
  Future<void> clearHalt(int endpointAddress) async {
    // Async body: guards surface as Future errors.
    _guardReleased();
    // CLEAR_HALT is a real USB control transfer (CLEAR_FEATURE(
    // ENDPOINT_HALT)) — slow / NAK-ing devices can block long, hence the
    // helper.
    return _owner._flightLedger.roundTrip<void>(
      ControlClearHalt(fd: _owner.fd, endpointAddress: endpointAddress),
      cancelScope: false,
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
      },
    );
  }

  /// Interface-level nativeReleased face: completed when the enqueued
  /// RELEASEINTERFACE response arrives — "release done ⇒ re-claimable" is
  /// FIFO-guaranteed.
  final Completer<void> _nativeReleasedCompleter = Completer<void>();

  @override
  Future<void> get nativeReleased => _nativeReleasedCompleter.future;

  @override
  void release() {
    if (_released) return; // idempotent (finalizer + explicit channels)
    _released = true;
    _owner._claims.remove(this);
    // Defensive finalization: the core orchestration should have cancelled
    // and waited — this backstops the finalizer bypass; in-flight IO of
    // this interface is finalized as Cancelled (RELEASEINTERFACE kills
    // in-flight with -ESHUTDOWN — the real reap follows).
    _owner._backend.finalizeIo(
      (owner) => identical(owner, this),
      BackendTransferError.cancelled,
    );
    // Targeted cancellation of in-flight controls originating here (real
    // DISCARDURB cancellation; the reap delivers Cancelled).
    _owner._backend.cancelPendingControl(byOrigin: this);
    // RELEASEINTERFACE enters the helper queue: FIFO — in-flight control
    // requests finish first, later closes land after this teardown
    // ("release done ⇒ re-claimable" is queue-guaranteed). The seam keeps
    // release synchronous. Detach-type claims enqueue the rebind right
    // after (same synchronous section — see [_queueInterfaceTeardown]).
    _owner._queueInterfaceTeardown(
      interfaceNumber,
      _nativeReleasedCompleter,
      reattachKernelDriver: reattachKernelDriver,
    );
  }
}
