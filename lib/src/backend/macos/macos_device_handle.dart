/// macOS backend handle for an opened device.
///
/// Control-plane execution: the FFI for open / claim / reset /
/// setConfiguration / the alt family / clearHalt / kernel-driver no-ops /
/// teardown runs on control-plane helper isolates
/// ([macos_control_plane.dart]) — synchronous kernel-level hang surfaces
/// (user client creation on a mounted-storage interface) hang only the
/// helper; the owning event loop stays alive. This layer keeps guards,
/// state application, and the dispose mutual-exclusion protocol. FFI kept
/// on the owning isolate: transfer submission (`read/writePipeAsync` —
/// quick-return), ep0 control transfers (async), `AbortPipeZero` /
/// `AbortPipe` (synchronous retirement), `GetConfigurationDescriptorPtr`
/// (kernel-cached read, no IO).
///
/// Descriptor reads dispatch three ways: device descriptor (type 1)
/// rebuilt as an 18-byte blob from registry fields (no raw-byte IOKit
/// API); configuration descriptors (type 2) from the kernel cache (no
/// IO); strings (type 3) via the two-phase ep0 read (2-byte header for
/// bLength, then the full length).
///
/// Control transfers: device- and interface-level surfaces share
/// `DeviceRequestAsyncTO` (completion arg0 = actual byte count) and
/// complete through the pump; submit failures terminate the Future from
/// the async body with the mapped code. The native buffer is allocated in
/// [_submitControl] and ownership moves to the in-flight record (release
/// at its three death exits; a NativeFinalizer is the best-effort
/// backstop). Cancellation = `USBDeviceAbortPipeZero` (returns only after
/// the kernel stops touching the user buffer). ep0 completion order is
/// NOT guaranteed. Timeouts: dual-value TO (0 = never),
/// `kIOUSBTransactionTimeout` → `UsbControlTimeoutException`.
///
/// reset / setConfiguration use lazy exclusivity (open degrades to
/// non-exclusive; operations lazily reopen `USBDeviceOpen` first); reset
/// is really `USBDeviceReEnumerate(0)` — the `ResetDevice` slot is a
/// no-op since 10.11. Both take effect system-side at helper FFI return,
/// before the reply arrives: the send side raises an
/// invalidation-in-flight flag so operations arriving in the window are
/// rejected with `UsbHandleInvalidatedException`, not Disconnected. Once
/// effective the kernel has re-enumerated and old interface objects are
/// destroyed — claims are orphaned (marked returned; dispose never
/// touches destroyed objects).
///
/// claim: CreateInterfaceIterator finds the interface service, then the
/// interface 700 user client; the event source is wired before
/// `USBInterfaceOpen` so pre-open failures need no rollback branch. The
/// alt family goes through interface vtable primitives on the helper.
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
import '../control_flight.dart';
import '../control_request_type.dart';
import '../descriptor_two_phase.dart';
import 'iokit_c.dart';
import 'macos_backend.dart';
import 'macos_control_plane.dart';
import 'macos_registry.dart';

/// Registry property snapshot (descriptor rebuild source; IOKit keys).
typedef MacRegistryProps = Map<String, Object?>;

class MacOsDeviceHandle implements BackendDeviceHandle {
  MacOsDeviceHandle._(
    this._backend,
    this._registryId,
    this._device,
    this._props,
    this._openedExclusive,
    this._deviceEventSourceAddress,
  );

  /// Platform capability (contract): TO variants do not work for interrupt
  /// endpoints — macOS is the only platform where the convenience-layer
  /// timeout exclusivity clause applies.
  @override
  bool get interruptTimedExclusive => true;

  /// Platform capability (contract): pooled malloc memory is locked via
  /// IOMemoryDescriptor and handed to controller DMA with no kernel bounce
  /// copy — `isZeroCopy = true`.
  @override
  bool get bufferDmaDirect => true;

  /// Slot factory (contract): null — plain malloc is already DMA-direct.
  @override
  PoolSlotFactory? get bufferSlotFactory => null;

  final MacOsBackend _backend;

  /// Control-plane shard key: registry entry ID at open time
  /// (`BackendDeviceId.nativeKey`). Routing, not identity — a reset
  /// re-enumeration necessarily changes the id (a new open lands in a new
  /// shard) while this handle keeps its key until teardown (ids are
  /// monotonic within a boot, never reused).
  final int _registryId;

  /// This device's control-plane shard channel (re-resolved per call — an
  /// idle shard is evicted by the host, and caching the channel across
  /// idle periods would bypass the mutual-exclusion surface).
  MacOsControlChannel get _deviceControl =>
      _backend.controlPlane.forDevice(_registryId);

  final UsbDevice650 _device;

  /// Raw device interface address (control-plane calls cross isolates as ints).
  int get _deviceRawAddress => _device.rawAddress;

  /// Registry property snapshot from open time (before user client creation).
  final MacRegistryProps _props;

  /// Whether `USBDeviceOpen` succeeded (lazy exclusivity: failure still
  /// allows the read-only path). Mutable: a successful lazy reopen sets
  /// it (the upgrade travels back with the reply, including via
  /// `ControlFailed.exclusiveUpgraded`).
  bool _openedExclusive;

  /// Registry-rebuilt device descriptor blob (cached once at open).
  late final Uint8List _deviceDescriptorBytes = _rebuildDeviceDescriptor();

  bool _disposed = false;

  /// reset / setConfiguration has taken effect: set in the reply-apply
  /// section — the system-side effect holds from helper FFI return, before
  /// the reply reaches the owning isolate; the in-flight window is closed
  /// by [_invalidationInFlight]. Operations arriving afterwards are
  /// stopped by [_guardInvalidated] — otherwise the old object's
  /// NoDevice / NotOpen codes would surface as Disconnected, conflating
  /// invalidation with disconnection.
  bool _invalidated = false;

  /// A reset / setConfiguration request is in flight: raised on the send
  /// side, cleared at termination (reply applied / failure / late apply).
  /// Operations arriving inside the window are rejected with
  /// HandleInvalidated — the system-side re-enumeration may already be
  /// effective before this layer can set [_invalidated].
  bool _invalidationInFlight = false;

  /// Disposed guard (core close orchestration first; backend backstop).
  void _guardDisposed() {
    if (_disposed) {
      throw StateError('dusb: handle already closed (macOS backend)');
    }
  }

  /// Invalidated-IO guard (device-level operations arriving after a reset
  /// / setConfiguration took effect or is in flight — the system side has
  /// destroyed or will destroy the old objects; they must not re-enter).
  void _guardInvalidated() {
    if (_invalidated || _invalidationInFlight) {
      throw const UsbHandleInvalidatedException(
        'dusb: handle IO invalidated by reset/setConfiguration — the '
        'system-side objects were destroyed by the re-enumeration (macOS '
        'backend)',
      );
    }
  }

  /// Interfaces claimed by this handle (the anchor for dispose close-out
  /// and best-effort finalizer token liveness — still reachable after the
  /// public-side objects die).
  final List<MacOsInterfaceHandle> _claims = [];

  /// Control-plane flight ledger (the shared dispose mutual-exclusion
  /// skeleton: roundTrip / sweep / await). The channel closure re-resolves
  /// the shard per call; the invalidation-window hooks are one flag pair.
  late final ControlFlightLedger<MacOsControlCall, MacOsControlResult>
  _flightLedger = ControlFlightLedger<MacOsControlCall, MacOsControlResult>(
    (call) => _deviceControl.call(call),
    invalidationWindow: (
      open: () => _invalidationInFlight = true,
      close: () => _invalidationInFlight = false,
    ),
  );

  /// Device async completion event source (CFRunLoopSourceRef; +1 to this
  /// handle — removeSource + CFRelease at teardown). Created by the helper
  /// open chain via [MacOsDeviceHandle.create]; the run loop carrier for
  /// `DeviceRequestAsyncTO` completions. null = absent or detached.
  int? _deviceEventSourceAddress;

  /// Native teardown completion: completes once the device Close+Release
  /// has landed on the helper queue (async on macOS).
  final Completer<void> _nativeReleasedCompleter = Completer<void>();

  /// Call surface for whole-pipe ep0 cancellation (`USBDeviceAbortPipeZero`)
  /// — a test seam: the real form calls the vtable directly (synchronous
  /// retirement: on return the kernel has stopped touching the user
  /// buffer). Shared by [cancelPendingControlTransfers] and
  /// [_cancelControlFromInterface]. @visibleForTesting semantics are
  /// caller-disciplined.
  @visibleForTesting
  late void Function() abortPipeZeroForTesting = () =>
      _device.usbDeviceAbortPipeZero();

  /// Raw `USBDeviceReEnumerate(0)` injection surface — a fault-injection
  /// test seam: calls the vtable directly, **bypassing the reset close-out
  /// state machine** (no Invalidated synthesis, no lazy reopen) — in-flight
  /// transfers complete with the kernel's raw codes (a suspended bulk read
  /// reports `kIOReturnNotResponding` → Fault family). Library paths never
  /// go through this seam. Returns the IOReturn (0 = success);
  /// @visibleForTesting semantics are caller-disciplined.
  @visibleForTesting
  late int Function() reEnumerateForTesting = () => _device.reEnumerate();

  /// Targeted cancellation of an interface's in-flight control transfers:
  /// AbortPipeZero is sent only when [origin] has pending control
  /// (idempotent-quiet — [MacOsBackend.hasPendingControlFrom]; device-level
  /// and other-interface origins do not trigger). macOS has no
  /// single-transfer cancel primitive, so this truly cancels **every**
  /// in-flight control transfer of the handle — each ends Cancelled
  /// (first-settler wins). Not sent once disposed — close step (1) and the
  /// teardown's `finalizeControl` already carry that face.
  void _cancelControlFromInterface(MacOsInterfaceHandle origin) {
    if (_disposed) return;
    if (!_backend.hasPendingControlFrom(origin)) return;
    abortPipeZeroForTesting();
  }

  /// Event source teardown (dispose / invalidated paths; the counterpart
  /// of the open chain's creation — creation runs helper-side, teardown
  /// here).
  void detachDeviceEventSource() {
    final address = _deviceEventSourceAddress;
    _deviceEventSourceAddress = null;
    if (address == null) return;
    _releaseEventSource(address);
  }

  /// Event source teardown primitive: removeSource + CFRelease (no extra
  /// Invalidate — the +1 belongs to the creator; the user client's
  /// destruction does not return it). Removal goes through the host's
  /// counting layer (the last source at zero quenches the pump). Shared by
  /// [detachDeviceEventSource] and [MacOsInterfaceHandle._detachEventSource].
  void _releaseEventSource(int address) {
    _backend.removeEventSource(address);
    cfRelease(Pointer<Void>.fromAddress(address));
  }

  /// Assembly factory (the end of openDevice — the FFI half already ran
  /// helper-side; this only assembles owning-side state). [registryId] is
  /// the control-plane shard key (registry entry ID at open,
  /// `id.nativeKey`). [deviceEventSourceAddress] is null only in test form
  /// (a real open always carries an event source — fail fast).
  static MacOsDeviceHandle create({
    required MacOsBackend backend,
    required int registryId,
    required int deviceRawAddress,
    required MacRegistryProps props,
    required bool openedExclusive,
    int? deviceEventSourceAddress,
  }) => MacOsDeviceHandle._(
    backend,
    registryId,
    UsbDevice650.fromRaw(Pointer.fromAddress(deviceRawAddress)),
    props,
    openedExclusive,
    deviceEventSourceAddress,
  );

  // ----- Control-plane round trips (the dispose mutual-exclusion skeleton
  //       lives in control_flight.dart — [_flightLedger]; this layer keeps
  //       guards, state application, and enqueueing) -----

  /// Interface teardown enqueue (the FFI half of
  /// [MacOsInterfaceHandle.release]; errors ignored). Shard FIFO ordering:
  /// after this device's earlier requests, before the device teardown
  /// enqueued later. [done] is the interface-level nativeReleased surface
  /// (completes on reply or failure — ordering only, not success).
  void _queueInterfaceTeardown(int interfaceRaw, [Completer<void>? done]) {
    unawaited(
      _deviceControl
          .call(ControlReleaseInterface(interfaceRaw: interfaceRaw))
          .then(
            (_) {
              if (done != null && !done.isCompleted) done.complete();
            },
            onError: (_) {
              if (done != null && !done.isCompleted) done.complete();
            },
          ),
    );
  }

  // ----- BackendDeviceHandle: descriptor family -----

  @override
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async {
    _guardDisposed();
    _guardInvalidated();
    switch (descriptorType) {
      case usbDescriptorTypeDevice:
        if (descriptorIndex == 0) {
          return Uint8List.fromList(_deviceDescriptorBytes);
        }
        // Non-zero-index device descriptors are not kernel-cached — go
        // through the generic ep0 read.
        return _readDescriptorTwoPhase(
          descriptorType,
          descriptorIndex,
          language,
          timeout,
        );
      case usbDescriptorTypeConfiguration:
        final (kr, blob) = _device.copyConfigurationBlob(descriptorIndex);
        if (blob == null) {
          // Fail fast: an unreadable kernel cache is abnormal — silently
          // skipping the entry would desync the descriptor tree from the
          // claim view.
          throw UsbUnknownException(
            'dusb: GetConfigurationDescriptorPtr($descriptorIndex) failed '
            '(IOReturn 0x${kr.toRadixString(16)})',
            osErrorCode: kr,
          );
        }
        return blob;
      case usbDescriptorTypeString:
        return _readStringDescriptor(descriptorIndex, language, timeout);
      default:
        // BOS / vendor descriptors: direct ep0 GET_DESCRIPTOR.
        return _readDescriptorTwoPhase(
          descriptorType,
          descriptorIndex,
          language,
          timeout,
        );
    }
  }

  /// Generic two-phase descriptor read: read a 2 / 5-byte header first for
  /// the declared full length, then the full length (a blind 255-byte read
  /// is rejected by some devices — BOS lengths vary widely). Header-length
  /// decisions live in [descriptor_two_phase.dart]; each phase is an
  /// independent ep0 submission awaited serially.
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

  /// String-descriptor two-phase read (type-3 [_readDescriptorTwoPhase]).
  Future<Uint8List> _readStringDescriptor(
    int index,
    int language,
    Duration? timeout,
  ) => _readDescriptorTwoPhase(
    usbDescriptorTypeString,
    index,
    language,
    timeout,
  );

  /// Async ep0 GET_DESCRIPTOR — completion codes map to the device-level
  /// exception family (a missing index surfaces as [UsbStallException]).
  /// Buffer allocation / release belong to [_submitControl] and the
  /// record-death points — this layer never touches pointers.
  Future<Uint8List> _ep0GetDescriptor(
    int type,
    int index,
    int language,
    int length,
    Duration? timeout,
  ) async {
    final (kr, _, data) = await _submitControl(
      bmRequestType: 0x80, // IN | Standard | Device
      bRequest: 6, // GET_DESCRIPTOR
      wValue: (type << 8) | index,
      wIndex: language,
      wLength: length,
      isIn: true,
      timeout: timeout,
      what: 'GET_DESCRIPTOR(type $type, index $index)',
    );
    if (isControlSuccess(kr)) {
      return data!; // Dispatch copied min(lenDone, length) bytes out first.
    }
    throw mapControlTransferFailure(
      kr,
      'GET_DESCRIPTOR(type $type, index $index)',
    );
  }

  /// Rebuilds the 18-byte device descriptor from registry fields (a
  /// missing field means an incomplete enumeration state — open fails).
  /// Key set = [descriptorRebuildKeys]; changing the field surface must
  /// update that table (enumeration-visible ⇒ rebuild succeeds).
  Uint8List _rebuildDeviceDescriptor() {
    int prop(String key) {
      final v = _props[key];
      if (v is! int) {
        throw UsbUnknownException(
          'dusb: registry property "$key" missing; cannot rebuild the device descriptor',
        );
      }
      return v;
    }

    final out = Uint8List(18);
    out[0] = 18; // bLength
    out[1] = usbDescriptorTypeDevice;
    void le16(int offset, int value) {
      out[offset] = value & 0xff;
      out[offset + 1] = value >> 8;
    }

    le16(2, prop('bcdUSB'));
    out[4] = prop('bDeviceClass');
    out[5] = prop('bDeviceSubClass');
    out[6] = prop('bDeviceProtocol');
    out[7] = prop('bMaxPacketSize0');
    le16(8, prop('idVendor'));
    le16(10, prop('idProduct'));
    le16(12, prop('bcdDevice'));
    out[14] = prop('iManufacturer');
    out[15] = prop('iProduct');
    out[16] = prop('iSerialNumber');
    out[17] = prop('bNumConfigurations');
    return out;
  }

  // ----- BackendDeviceHandle: control transfers -----

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) => _controlTransferIn(request, length, timeout: timeout);

  /// Control transfer IN shared by device and interface levels (non-null
  /// [origin] marks an interface-level source — the release targeted-
  /// cancellation criterion; guards surface as Future errors).
  Future<Uint8List> _controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
    MacOsInterfaceHandle? origin,
  }) async {
    _guardDisposed();
    _guardInvalidated();
    // The core has already rejected Duration.zero and argument-domain
    // issues. Native buffer allocation / release belong to _submitControl.
    final (kr, _, data) = await _submitControl(
      bmRequestType: assembleControlRequestType(request, isIn: true),
      bRequest: request.request,
      wValue: request.value,
      wIndex: request.index,
      wLength: length,
      isIn: true,
      timeout: timeout,
      origin: origin,
      what: _describeControl(request, 'IN'),
    );
    if (isControlSuccess(kr)) {
      return data!; // Dispatch copied min(lenDone, length) bytes out first.
    }
    throw mapControlTransferFailure(kr, _describeControl(request, 'IN'));
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) => _controlTransferOut(request, data: data, timeout: timeout);

  /// OUT half of [_controlTransferIn].
  Future<int> _controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
    MacOsInterfaceHandle? origin,
  }) async {
    _guardDisposed();
    _guardInvalidated();
    final out = data ?? Uint8List(0); // zero-length data stage
    final (kr, lenDone, _) = await _submitControl(
      bmRequestType: assembleControlRequestType(request, isIn: false),
      bRequest: request.request,
      wValue: request.value,
      wIndex: request.index,
      wLength: out.length,
      isIn: false,
      outbound: out,
      timeout: timeout,
      origin: origin,
      what: _describeControl(request, 'OUT'),
    );
    if (isControlSuccess(kr)) {
      return lenDone; // OUT: bytes ACKed by the device
    }
    throw mapControlTransferFailure(kr, _describeControl(request, 'OUT'));
  }

  /// Async ep0 control-transfer submission core: register for
  /// reconciliation (backend control table, refcon = base + key —
  /// disjunct from the pipe-IO transferId range) → attach the best-effort
  /// finalizer → `DeviceRequestAsyncTO` → completion dispatches through
  /// the pump (arg0 = bytes done; IN data is copied out **before** the
  /// release). **The native buffer is allocated here and ownership moves
  /// to the record** — release happens at the record's three death exits
  /// (real completion / synthetic termination / submit failure); failure
  /// paths before registration allocate nothing. A submit failure removes
  /// the record (= death release) and throws the mapped exception from
  /// the async body (→ Future error, the device-level convention).
  ///
  /// Submission needs the callback pointer inside the pump isolate —
  /// await pump readiness first (the event source attach flushes with
  /// readiness, before any completion delivery); guards are re-checked
  /// after the await window in case close / invalidate arrived meanwhile.
  Future<(int, int, Uint8List?)> _submitControl({
    required int bmRequestType,
    required int bRequest,
    required int wValue,
    required int wIndex,
    required int wLength,
    required bool isIn,
    Uint8List? outbound,
    required Duration? timeout,
    MacOsInterfaceHandle? origin,
    required String what,
  }) async {
    final pump = _backend.ensurePump();
    var callbackAddress = pump.ioCallbackAddress;
    if (callbackAddress == null) {
      try {
        await pump.ready;
      } on Object {
        throw UsbUnknownException(
          'dusb: $what failed — event pump spawn failed; the control-transfer completion channel is unavailable',
        );
      }
      callbackAddress = pump.ioCallbackAddress;
      if (callbackAddress == null) {
        throw UsbUnknownException(
          'dusb: $what failed — event pump ready but the completion callback is missing (internal inconsistency)',
        );
      }
    }
    // Re-check guards after the await window. Closed: this call started
    // before close, so it terminates within the close cancel scope
    // (Cancelled) — not _guardDisposed's StateError (that guards
    // post-close arrivals; an in-flight call ends as a UsbException via
    // the Future).
    if (_disposed) {
      throw UsbTransferCancelledException(
        'dusb: handle closed — control transfers in dispatch settle as '
        'Cancelled (macOS backend)',
      );
    }
    _guardInvalidated();
    // Native data buffer (wLength=0 takes 1 byte to avoid a null pointer;
    // filled for OUT) — ownership moves to the record on allocation. An
    // exception during the fill (before the handoff) releases in place.
    final data = calloc<Uint8>(wLength == 0 ? 1 : wLength);
    try {
      if (outbound != null && outbound.isNotEmpty) {
        data.asTypedList(outbound.length).setAll(0, outbound);
      }
    } on Object {
      calloc.free(data);
      rethrow;
    }
    final completer = Completer<(int, int, Uint8List?)>();
    final key = _backend.registerControl(this, data, wLength, isIn, (
      kr,
      lenDone,
      copied,
      error,
    ) {
      if (error != null) {
        completer.completeError(error);
        return;
      }
      completer.complete((kr!, lenDone, copied));
    }, origin: origin);
    // Attach the keyed best-effort finalizer before the real submit (the
    // record is strongly reachable in the table — no GC window); the
    // detach key must be the one given here (see `_PendingControl`).
    _backend.attachControlBufferFinalizer(key);
    final int kr;
    try {
      kr = _device.deviceRequestAsyncTO(
        bmRequestType: bmRequestType,
        bRequest: bRequest,
        wValue: wValue,
        wIndex: wIndex,
        wLength: wLength,
        data: data,
        timeoutMs: kernelTimeoutMs(timeout),
        callback: Pointer<NativeFunction<IoAsyncCallback1Native>>.fromAddress(
          callbackAddress,
        ),
        refcon: Pointer<Void>.fromAddress(kControlRefconBase + key),
      );
    } on Object {
      // FFI sync-section exception (argument-level catastrophe): every
      // post-registration exception path goes through the record-death
      // point, keeping ownership single-sourced.
      _backend.removeControl(key);
      rethrow;
    }
    if (kr != kIOReturnSuccess) {
      // Submit failure = the kernel never accepted it, the buffer was never touched.
      _backend.removeControl(key);
      throw mapControlTransferFailure(kr, what);
    }
    return completer.future;
  }

  /// Human-readable description of a failed control transfer (exception message).
  static String _describeControl(UsbControlRequest request, String dir) =>
      'control $dir(request 0x${request.request.toRadixString(16)}, '
      'value 0x${request.value.toRadixString(16)}, '
      'index 0x${request.index.toRadixString(16)})';

  // ----- BackendDeviceHandle: configuration family -----

  @override
  Future<void> setConfiguration(int configurationValue) async {
    // Async body: guards and the Busy precondition surface as Future errors.
    _guardDisposed();
    _guardInvalidated();
    // This handle already claimed → Busy (the in-process face of the
    // system-level precondition; other holders are caught by the lazy
    // reopen / completion-code mapping).
    if (_claims.isNotEmpty) {
      throw UsbBusyException(
        'dusb: setConfiguration precondition violated — this handle already '
        'claims ${_claims.length} interface(s)',
      );
    }
    return _flightLedger.roundTrip<void>(
      ControlSetConfiguration(
        deviceRaw: _deviceRawAddress,
        openedExclusive: _openedExclusive,
        configurationValue: configurationValue,
      ),
      cancelScope: true, // close cancel scope (one of the handle-level five)
      invalidating: true,
      apply: (reply) {
        if (reply is ControlFailed) {
          if (reply.exclusiveUpgraded) _openedExclusive = true;
          throw reply.error;
        }
        reply as ControlExclusiveDone;
        _openedExclusive = reply.openedExclusive;
        _orphanClaims();
        _invalidated = true; // Set in the reply-apply section (window closed)
      },
      lateSideEffects: _applyLateInvalidation,
    );
  }

  @override
  Future<void> reset() async {
    _guardDisposed();
    _guardInvalidated();
    // reset has no claim precondition (only its close-out is specified):
    // exclusive opening is covered by the lazy reopen. Outside the close
    // cancel scope (natural termination — the effect's disposal semantics
    // live in apply; dispose's in-flight wait lands it before teardown).
    return _flightLedger.roundTrip<void>(
      ControlReset(
        deviceRaw: _deviceRawAddress,
        openedExclusive: _openedExclusive,
      ),
      cancelScope: false,
      invalidating: true,
      apply: (reply) {
        if (reply is ControlFailed) {
          if (reply.exclusiveUpgraded) _openedExclusive = true;
          throw reply.error;
        }
        reply as ControlExclusiveDone;
        _openedExclusive = reply.openedExclusive;
        // ReEnumerate taking effect = port reset + terminate+rematch: the
        // kernel-side re-enumeration destroys the interface objects —
        // orphan the claims (marked returned by the re-enumeration itself).
        _orphanClaims();
        _invalidated = true; // Set in the reply-apply section (window closed)
      },
    );
  }

  /// Late successful application after dispose swept a setConfiguration
  /// (the kernel-side re-enumeration already happened — library state must
  /// follow; the user side already ended Cancelled and is not rewritten).
  void _applyLateInvalidation(MacOsControlResult reply) {
    if (reply is ControlExclusiveDone) {
      _openedExclusive = reply.openedExclusive;
      _orphanClaims();
      _invalidated = true;
    } else if (reply is ControlFailed && reply.exclusiveUpgraded) {
      _openedExclusive = true;
    }
  }

  /// Orphan the interface objects after a re-enumeration: the kernel-side
  /// IOUSBHostInterface objects are destroyed — mark returned and clear
  /// the table (release's idempotent branch absorbs the later close /
  /// Finalizer touches without hitting destroyed vtables).
  void _orphanClaims() {
    // Batch-terminate in-flight control transfers (type separation):
    // system-side objects are destroyed and no in-flight retirement time
    // is documented — terminate immediately with the invalidated synthesis
    // (never hangs; late genuine callbacks are dropped, first-settler
    // wins). Buffers release with the record death (ReEnumerate has
    // returned — the system boundary is past).
    _backend.finalizeControl(
      (h) => identical(h, this),
      UsbTransferInvalidatedException(
        'dusb: handle IO invalidated by reset/setConfiguration — in-flight '
        'control transfers settle as invalidated (macOS backend)',
      ),
    );
    // Batch-terminate in-flight transfers (isomorphic to disconnect, type
    // separation): destroyed system-side objects leave no documented
    // retirement time — terminate immediately with the invalidated
    // synthesis (never hangs; first-settler wins).
    _backend.finalizeIo(
      (owner) => identical(owner._owner, this),
      BackendTransferError.invalidated,
    );
    // Drain gated queued submissions too (their record termination was
    // handled above; keeps the readiness flush from touching destroyed
    // interfaces).
    _backend.purgeGated((owner) => identical(owner._owner, this));
    // Detach the device event source (the device object is destroyed).
    detachDeviceEventSource();
    for (final claimed in _claims) {
      claimed._orphan();
    }
    _claims.clear();
  }

  @override
  Future<void> detachKernelDriver(int interfaceNumber) async {
    // Async body: the invalidated guard (in-flight flag included) delivers
    // as a Future error — synchronous pass-through is a regression.
    _guardDisposed();
    _guardInvalidated();
    // macOS has no per-interface detach — a no-op success. Still routed
    // through the helper queue for uniform control-plane ordering.
    return _flightLedger.roundTrip<void>(
      ControlDetachKernelDriver(interfaceNumber: interfaceNumber),
      cancelScope: false,
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
      },
    );
  }

  @override
  Future<void> attachKernelDriver(int interfaceNumber) async {
    _guardDisposed();
    _guardInvalidated();
    // Same as above: no-op, routed symmetrically.
    return _flightLedger.roundTrip<void>(
      ControlAttachKernelDriver(interfaceNumber: interfaceNumber),
      cancelScope: false,
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
      },
    );
  }

  @override
  void cancelPendingControlTransfers() {
    // AbortPipeZero = whole-pipe ep0 cancellation: each in-flight transfer
    // completes with kIOReturnAborted through the device event source →
    // UsbTransferCancelledException. Sent only when something is in flight
    // (idempotent-quiet — repeated touches make zero system calls).
    // Synchronous retirement (IOKit AbortPipe family contract): on return
    // the kernel has stopped accessing the user buffer, so every later
    // termination path releases buffers past the system boundary.
    //
    // Control-plane half of close step (1): cancel-scope members without
    // an ep0 carrier (setConfiguration / setAltSetting / queryAltSetting)
    // are cancelled here **synchronously** (synthetic Cancelled,
    // first-settler wins); their real replies are **waited** for and
    // merged into nativeReleased (FIFO guarantees it lands after all
    // earlier requests). Idempotent.
    if (_disposed) return;
    _flightLedger.sweepCancelScope();
    if (_backend.hasPendingControl(this)) {
      abortPipeZeroForTesting();
    }
  }

  // ----- BackendDeviceHandle: claim chain -----

  @override
  Future<BackendInterfaceHandle> claimInterface(
    int interfaceNumber, {
    bool detachKernelDriver = false,
  }) {
    _guardDisposed();
    _guardInvalidated();
    // The detach flag is meaningless on macOS (no per-interface detach;
    // only the Linux backend consumes it). The FFI half (iterator + user
    // client + event source + USBInterfaceOpen + pipe table) runs
    // helper-side; this layer only guards and applies.
    return _flightLedger.roundTrip<BackendInterfaceHandle>(
      ControlClaim(
        deviceRaw: _deviceRawAddress,
        interfaceNumber: interfaceNumber,
      ),
      cancelScope: false, // Outside the close cancel scope (natural
      // termination — a success must enter the table for dispose's claims
      // snapshot; late-success teardown is in lateSideEffects)
      apply: (reply) => _applyClaimReply(reply, interfaceNumber),
      lateSideEffects: (reply) {
        // Late claim success after dispose swept (helper-side open
        // happened): enqueue the interface teardown and return the source
        // +1 (never pumped — attach lived in _applyClaimReply, now
        // unreachable); the user side already ended Cancelled.
        if (reply is ControlClaimed) {
          _queueInterfaceTeardown(reply.interfaceRaw);
          cfRelease(Pointer<Void>.fromAddress(reply.eventSourceAddress));
        }
      },
    );
  }

  /// Claim reply application (build the handle + count the source + enter
  /// the table). If counting throws (OOM-scale catastrophe): return the
  /// source +1 and enqueue the interface teardown before rethrowing — the
  /// wiring unit stays self-consistent (failure = no source left behind,
  /// no kernel occupancy left behind).
  BackendInterfaceHandle _applyClaimReply(
    MacOsControlResult reply,
    int interfaceNumber,
  ) {
    if (reply is ControlFailed) throw reply.error;
    reply as ControlClaimed;
    try {
      _backend.addEventSource(reply.eventSourceAddress);
    } on Object {
      cfRelease(Pointer<Void>.fromAddress(reply.eventSourceAddress));
      _queueInterfaceTeardown(reply.interfaceRaw);
      rethrow;
    }
    final claimed = MacOsInterfaceHandle._fromClaim(
      this,
      reply,
      interfaceNumber,
    );
    _claims.add(claimed);
    return claimed;
  }

  @override
  Future<void> get nativeReleased => _nativeReleasedCompleter.future;

  @override
  void dispose() {
    if (_disposed) return; // Idempotent (contract).
    _disposed =
        true; // The reject guard is live now (new requests: StateError).
    // Teardown is enqueued asynchronously; the best-effort finalizer path
    // does not wait (process teardown — the OS reclaims).
    unawaited(_disposeTeardown());
  }

  /// Teardown orchestration: sweep the close cancel scope (idempotent —
  /// core step (1) already swept; backstops the Finalizer bypass) → wait
  /// for in-flight control planes → own-side bookkeeping → enqueue
  /// interface teardowns + the device teardown (shard FIFO: all after
  /// this device's earlier requests) → after the reply arrives (system
  /// boundary past) finalize control records → complete nativeReleased.
  Future<void> _disposeTeardown() async {
    _flightLedger.sweepCancelScope();
    await _flightLedger.awaitInFlight();
    // Residual in-flight transfers end with a synthetic Cancelled (the
    // core close orchestration should have waited first — this backstops
    // the Finalizer bypass).
    _backend.finalizeIo(
      (owner) => identical(owner._owner, this),
      BackendTransferError.cancelled,
    );
    detachDeviceEventSource();
    // Closing the handle auto-releases claims kernel-side — mirror that
    // here: explicitly close claimed interfaces (including best-effort
    // finalizer leftovers; orphans only do bookkeeping). try/finally keeps
    // the trailing close-out always reachable.
    try {
      for (final claimed in List.of(_claims)) {
        claimed.release();
      }
    } finally {
      // The device teardown (Close if exclusive + Release) goes into this
      // device's shard queue — FIFO ordering: earlier requests and
      // interface teardowns have already landed. Failures are ignored
      // (channel death — the OS reclaims at process exit).
      try {
        await _deviceControl.call(
          ControlDisposeDevice(
            deviceRaw: _deviceRawAddress,
            openedExclusive: _openedExclusive,
          ),
        );
      } on Object {
        // The channel seam promises call never throws (ControlFailed
        // carrier); this guards the Future's own unexpected error face.
      }
      // Residual in-flight control transfers end with a synthetic
      // Cancelled: buffers release with the record death — the release
      // must stay past the boundary where the kernel stops accessing them
      // (the core close path retires AbortPipeZero first; this path has
      // the device teardown reply back; a finalizer race defers to process
      // exit at worst).
      _backend.finalizeControl(
        (h) => identical(h, this),
        UsbTransferCancelledException(
          'dusb: handle dispose — in-flight control transfers settle as '
          'Cancelled (macOS backend)',
        ),
      );
      if (!_nativeReleasedCompleter.isCompleted) {
        _nativeReleasedCompleter.complete();
      }
    }
  }
}

/// Endpoint address → pipeRef map entry (built at claim / rebuilt after
/// alt switches).
final class MacPipeEntry {
  const MacPipeEntry(this.pipeRef, this.transferType);

  final int pipeRef;
  final int transferType;
}

/// macOS backend handle for a claimed interface: claim / release / dispose,
/// the alt-setting family (interface vtable primitives), interface-level
/// control transfers (forwarded to the device-level ep0), the pipe table +
/// async event source + bulk/interrupt submission, and clearHalt. The alt
/// family / clearHalt / teardown FFI runs on control-plane helpers; the
/// `read/writePipeAsync` submission surface stays on the owning isolate.
class MacOsInterfaceHandle implements BackendInterfaceHandle {
  MacOsInterfaceHandle._(
    this._owner,
    this._interface,
    this.interfaceNumber,
    this._eventSourceAddress,
  );

  /// Post-claim assembly: the pipe table is read by the helper claim chain
  /// and assembled from the snapshot; the event source address arrives
  /// with the reply (created before `USBInterfaceOpen`).
  static MacOsInterfaceHandle _fromClaim(
    MacOsDeviceHandle owner,
    ControlClaimed reply,
    int interfaceNumber,
  ) {
    final claimed = MacOsInterfaceHandle._(
      owner,
      UsbInterface700.fromRaw(Pointer.fromAddress(reply.interfaceRaw)),
      interfaceNumber,
      reply.eventSourceAddress,
    );
    claimed._replacePipes(reply.pipes);
    return claimed;
  }

  final MacOsDeviceHandle _owner;
  final UsbInterface700 _interface;

  /// Raw interface address (control-plane calls cross isolates as ints).
  int get _interfaceRawAddress => _interface.rawAddress;

  /// vtable carrier for the backend submit path ([MacOsBackend._executeSubmit]).
  UsbInterface700 get rawInterface => _interface;

  @override
  final int interfaceNumber;

  bool _released = false;

  /// Endpoint address (with direction bit) → pipe map for the current alt
  /// setting (rebuilt by [_replacePipes] after an alt switch).
  final Map<int, MacPipeEntry> _pipes = {};

  /// Async completion event source (CFRunLoopSourceRef; +1 to this
  /// interface — removeSource + CFRelease at return). Created helper-side
  /// before `USBInterfaceOpen`; null = already returned.
  int? _eventSourceAddress;

  /// Endpoint → pipe lookup (null when unmapped — alt race / descriptor
  /// mismatch; submit fails explicitly).
  MacPipeEntry? pipeFor(int endpointAddress) => _pipes[endpointAddress];

  /// Pipe table assembly / rebuild (from a helper-read snapshot): once at
  /// claim, once per alt-switch reply. **Never touches the event source** —
  /// it lives with the interface user client; recreating it would leak (+1
  /// with no invalidate is never returned).
  void _replacePipes(List<MacPipeSnapshot> pipes) {
    _pipes.clear();
    for (final p in pipes) {
      _pipes[p.endpointAddress] = MacPipeEntry(p.pipeRef, p.transferType);
    }
  }

  /// Event source teardown (return / orphan paths): removeSource + CFRelease
  /// via the shared [_owner._releaseEventSource].
  void _detachEventSource() {
    final address = _eventSourceAddress;
    _eventSourceAddress = null;
    if (address == null) return;
    _owner._releaseEventSource(address);
  }

  // ----- BackendInterfaceHandle: alt family + interface-level control -----

  @override
  Future<int> queryAltSetting() async {
    _guardReleased();
    return _owner._flightLedger.roundTrip<int>(
      ControlQueryAlt(
        interfaceRaw: _interfaceRawAddress,
        interfaceNumber: interfaceNumber,
      ),
      cancelScope: true, // close cancel scope (interface-level member)
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
        return (reply as ControlAltValue).alternateSetting;
      },
    );
  }

  @override
  Future<void> setAltSetting(int alternateSetting) async {
    _guardReleased();
    return _owner._flightLedger.roundTrip<void>(
      ControlSetAlt(
        interfaceRaw: _interfaceRawAddress,
        interfaceNumber: interfaceNumber,
        alternateSetting: alternateSetting,
      ),
      cancelScope: true, // close cancel scope (interface-level member)
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
        // The pipe set is kernel-reassigned after re-negotiation — the
        // helper read the new table, assemble here (the event source lives
        // with the interface; in-flight transfers were already stopped by
        // the core's Busy check).
        _replacePipes((reply as ControlAltApplied).pipes);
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
    // Interface-level control transfers = the device-level ep0 (the low
    // wIndex byte still carries the interface number — IOKit has no
    // interface-level control carrier). origin = this marks ownership for
    // the release targeted whole-pipe cancellation.
    return _owner._controlTransferIn(
      request,
      length,
      timeout: timeout,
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
    return _owner._controlTransferOut(
      request,
      data: data,
      timeout: timeout,
      origin: this,
    );
  }

  /// Post-release primitive guard (the core already freezes the interface;
  /// backend-side backstop, aligned with the fake contract).
  void _guardReleased() {
    if (_released) {
      throw StateError(
        'dusb: interface $interfaceNumber already released (macOS backend)',
      );
    }
  }

  /// Re-enumeration orphaning (reset / setConfiguration took effect — the
  /// kernel-side interface objects are destroyed): equivalent to returned;
  /// release's idempotent branch skips the vtable on that basis. In-flight
  /// batch termination is carried by [MacOsDeviceHandle]'s invalidated
  /// synthesis. No system-side return — nativeReleased completes at once.
  void _orphan() {
    _released = true;
    _detachEventSource();
    if (!_nativeReleasedCompleter.isCompleted) {
      _nativeReleasedCompleter.complete();
    }
  }

  // ----- Transfer submission and cancellation -----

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
    // endpointType is ignored (the pipe assembly already fixed the type —
    // ReadPipeAsyncTO/WritePipeAsync route by pipe object).
    return _owner._backend.submitIo(
      this,
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      timeout: timeout,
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
    return _owner._backend.submitIo(
      this,
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      timeout: timeout,
      isIn: false,
      onCompleted: onCompleted,
    );
  }

  @override
  void cancelEndpoint(int endpointAddress) {
    // AbortPipe cancels the whole pipe (exactly endpoint semantics) —
    // in-flight transfers each complete with kIOReturnAborted through the
    // pump; submissions still inside the readiness gate are not held by
    // the system and get a separate synthetic Cancelled (the core's waits
    // close on this).
    final pipe = _pipes[endpointAddress];
    if (pipe != null && !_released) {
      _interface.abortPipe(pipe.pipeRef);
    }
    _owner._backend.cancelGated(this, endpointAddress);
  }

  @override
  void cancelTransfer(int transferId) {
    // macOS has no single-transfer cancel primitive — always a no-op
    // (contract; bulk convenience-layer timeouts ride the kernel TO
    // variants).
  }

  @override
  void abandonTransfer(int transferId) {
    // Always a no-op: the kernel always settles cancels (AbortPipe /
    // kernel timeouts complete through the pump), so the real callback
    // still empties the table after a synthesized settlement — no
    // permanently-stuck IRP exists here.
  }

  @override
  Future<void> clearHalt(int endpointAddress) async {
    _guardReleased();
    // No pipeRef mapping (alt race / descriptor mismatch) — same root
    // cause as the submit path's BadArgument: surface as Unknown with the
    // code via a Future error (no system entry, no helper round trip).
    final pipe = _pipes[endpointAddress];
    if (pipe == null) {
      throw UsbUnknownException(
        'dusb: endpoint 0x${endpointAddress.toRadixString(16)} has no pipe '
        'mapping (alt race / descriptor mismatch); clearHalt never reaches '
        'the system',
        osErrorCode: kIOReturnBadArgument,
      );
    }
    return _owner._flightLedger.roundTrip<void>(
      ControlClearHalt(
        interfaceRaw: _interfaceRawAddress,
        pipeRef: pipe.pipeRef,
        endpointAddress: endpointAddress,
      ),
      cancelScope: false,
      apply: (reply) {
        if (reply is ControlFailed) throw reply.error;
      },
    );
  }

  /// Interface-level nativeReleased: completes on the enqueued teardown's
  /// reply, or on orphaning (no system-side return).
  final Completer<void> _nativeReleasedCompleter = Completer<void>();

  @override
  Future<void> get nativeReleased => _nativeReleasedCompleter.future;

  @override
  void release() {
    if (_released) {
      return; // Idempotent (Finalizer + explicit release both reach here).
    }
    _released = true;
    _owner._claims.remove(this);
    _detachEventSource();
    // Defensive close-out: the core should have cancelAll + waited — this
    // backstops the Finalizer bypass; residual in-flight transfers end
    // Cancelled and gated queued submissions are drained too.
    _owner._backend.finalizeIo(
      (owner) => identical(owner, this),
      BackendTransferError.cancelled,
    );
    _owner._backend.purgeGated((owner) => identical(owner, this));
    // Targeted cancellation of this interface's in-flight control
    // transfers: macOS has no single-transfer cancel primitive, so the
    // carrier is an AbortPipeZero whole-pipe true cancel sent only when
    // this interface has control in flight (collateral: the handle's other
    // in-flight control transfers also end Cancelled).
    _owner._cancelControlFromInterface(this);
    // The system-side return (USBInterfaceClose + Release, errors ignored)
    // goes into the helper queue: FIFO ordering means in-flight control
    // requests terminate first and the later device teardown lands after
    // this one — "release completed ⇒ same interface number claimable
    // again" holds by queue order. The seam keeps release's synchronous
    // signature (enqueue + completion split).
    _owner._queueInterfaceTeardown(
      _interfaceRawAddress,
      _nativeReleasedCompleter,
    );
  }
}

// ---------------------------------------------------------------------------
// Error mapping (pure functions; message texts intentionally unchanged).
// ---------------------------------------------------------------------------

/// Maps ep0 control completion codes. STALL / Fault / Cancelled
/// close-outs belong to the transfer family; Timeout / disconnect /
/// unknown fallback to the device-level family. STALL / Fault surface as
/// control-path-specific subtypes (marked UsbControlException); Overrun /
/// NotResponding map to Fault.
UsbException mapControlTransferFailure(int kr, String what) {
  switch (kr) {
    case kIOUSBPipeStalled:
      return UsbControlStallException(
        'dusb: $what rejected by the device with STALL (request unsupported, or missing index)',
        osErrorCode: kr,
      );
    case kIOUSBTransactionTimeout:
      return UsbControlTimeoutException(
        'dusb: $what control transfer timed out',
        osErrorCode: kr,
      );
    case kIOReturnNoDevice:
    case kIOReturnNotOpen:
      return UsbDisconnectedException(
        'dusb: device disconnected during $what',
        osErrorCode: kr,
      );
    case kIOReturnAborted:
      return UsbTransferCancelledException(
        'dusb: $what cancelled (AbortPipeZero teardown)',
        osErrorCode: kr,
      );
    case kIOReturnOverrun:
    case kIOReturnNotResponding:
      return UsbControlFaultException(
        'dusb: $what link error (overrun / device not responding)',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: $what failed (IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}
