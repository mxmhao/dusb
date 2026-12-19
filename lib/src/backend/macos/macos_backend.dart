/// macOS backend: IOKit legacy COM path for enumeration and device
/// open. Enumeration reads registry properties only (no device open,
/// as in nusb); descriptors and ep0 live in [MacOsDeviceHandle].
/// Transfer completions come back through [MacOsEventPump];
/// submissions go through a readiness gate (queued in submit order
/// while the pump incubates). Hotplug notifications share the pump.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../backend.dart';
import '../../bus.dart';
import '../../exceptions.dart';
import 'iokit_c.dart';
import 'macos_control_plane.dart';
import 'macos_device_handle.dart';
import 'macos_probe.dart';
import 'macos_pump.dart';
import 'macos_registry.dart';

/// macOS hook point for `_createPlatformBackend`.
UsbBackend createMacOsBackend() => MacOsBackend();

/// Refcon base for control transfers: reconciliation keys and pipe-IO
/// transfer ids both travel as pointers in refcon — base 2^62 keeps the
/// intervals disjoint; completion dispatch routes by interval.
const int kControlRefconBase = 1 << 62;

/// Whether the refcon falls in the control-transfer interval.
bool isControlRefcon(int refcon) => refcon >= kControlRefconBase;

/// Control completion success check (Underrun also counts as success —
/// a short read is not a failure).
bool isControlSuccess(int kr) =>
    kr == kIOReturnSuccess || kr == kIOReturnUnderrun;

/// Kernel timeout in whole ms (0 = never): sub-millisecond positive
/// durations round up to 1ms (`Duration.zero` is already intercepted by
/// the core as an immediate timeout).
int kernelTimeoutMs(Duration? timeout) {
  if (timeout == null) return 0;
  final ms = timeout.inMilliseconds;
  return ms == 0 ? 1 : ms;
}

/// In-flight IO record (reconciliation face; registered on submit,
/// removed on completion or synthetic settlement).
final class _PendingIo {
  _PendingIo(this.owner, this.onCompleted);

  final MacOsInterfaceHandle owner;
  final void Function(BackendTransferCompletion) onCompleted;
}

/// In-flight control transfer record (owner = the device handle; kept
/// apart from the pipe-IO table via the [kControlRefconBase] interval).
/// The native data buffer's **ownership moves with the record**.
/// Invariant "record alive ⇔ buffer alive": the buffer is freed only at
/// the record's destruction points (real completion / synthetic
/// settlement / submit failure), each after the relevant system
/// boundary, so kernel-side access has already stopped.
///
/// The [NativeFinalizer] backstop is keyed: `detach(key)` removes by
/// the detach key given at attach — keyless attachments cannot be
/// removed, and a keyless attach mixed with a manual free double-frees.
final class _PendingControl implements Finalizable {
  _PendingControl(
    this.handle,
    this.data,
    this.length,
    this.isIn,
    this.onResult, {
    this.origin,
  });

  final MacOsDeviceHandle handle;

  /// Interface-level origin for forwarded control requests (null =
  /// device-level); release-time AbortPipeZero targets by this origin.
  final MacOsInterfaceHandle? origin;

  /// Native data buffer (1 placeholder byte for wLength=0; freed only
  /// at the record's destruction points — see the class doc).
  final Pointer<Uint8> data;

  /// Data-stage byte bound (clamp for the IN copy-out).
  final int length;

  /// Direction (IN copies out before destruction; OUT has no
  /// copy-out).
  final bool isIn;

  /// The keyed finalizer backstop is attached (released entries detach
  /// first; attachment happens at the real submit segment only).
  bool finalizerAttached = false;

  /// Buffer already freed with the record (idempotence defense +
  /// exactly-once test assertion face).
  bool released = false;

  /// Result delivery (owning event loop): real completion `(kr,
  /// lenDone, data, null)` / synthetic settlement `(null, 0, null,
  /// error)`; [data] is the IN copy-out, taken before the buffer is
  /// freed.
  final void Function(
    int? kr,
    int lenDone,
    Uint8List? data,
    UsbException? error,
  )
  onResult;
}

/// Test-facing name for the private control-record type (anchor for
/// destruction-point release assertions).
@visibleForTesting
typedef ControlRecordForTesting = _PendingControl;

/// libc free (same allocator family as package:ffi `calloc` on posix).
/// A [NativeFinalizer] callback must be a pure native function pointer —
/// the Dart-side `calloc.free` method is not usable here, so the symbol
/// is bound directly.
@Native<Void Function(Pointer<Void>)>(symbol: 'free')
external void _libcFree(Pointer<Void> ptr);

/// Best-effort NativeFinalizer for control buffers: frees the buffer if
/// a record is GC'd — leak backstop, not a correctness guarantee (the
/// normal path is always one of the three destruction points). Lazily
/// constructed; pure-logic tests never touch it.
final NativeFinalizer _controlBufferFinalizer = NativeFinalizer(
  Native.addressOf(_libcFree),
);

/// A submission queued behind the readiness gate.
final class _GatedIo {
  _GatedIo({
    required this.interface,
    required this.transferId,
    required this.endpointAddress,
    required this.buffer,
    required this.length,
    required this.timeoutMs,
    required this.isIn,
  });

  final MacOsInterfaceHandle interface;
  final int transferId;
  final int endpointAddress;
  final Pointer<Uint8> buffer;
  final int length;

  /// Kernel timeout in ms (0 = no limit / non-TO variant).
  final int timeoutMs;
  final bool isIn;
}

class MacOsBackend implements UsbBackend {
  /// Control-plane host (real form = [MacOsControlHost] — an
  /// enumeration-lane queue plus one shard per device; test form = an
  /// in-process scripted host).
  late final MacOsControlPlane _controlPlaneFinal =
      controlPlaneForTesting ?? MacOsControlHost();

  /// Test-injected control-plane channel (null = the real host).
  final MacOsControlPlane? controlPlaneForTesting;

  /// Control-plane channel (device-handle access face).
  MacOsControlPlane get controlPlane =>
      controlPlaneForTesting ?? _controlPlaneFinal;

  /// Constructor (test injection seam: [controlPlaneForTesting]).
  MacOsBackend({this.controlPlaneForTesting});

  // ----- Event pump and completion dispatch -----

  /// Event pump host (active-source counting + pump-generation
  /// lifecycle; the host exists from construction, the pump spawns
  /// lazily).
  late final MacOsEventPumpHost _pumpHost = MacOsEventPumpHost(
    onCompletion: _dispatchCompletion,
    // Hotplug entry: the probe-request relay face (event delivery
    // happens in its result branches).
    onProbeRequest: _onHotplugProbeRequest,
    onReady: (_) => _flushGated(),
    onPumpFailed: (Object e) {
      _pumpFailed = true;
      // Pump spawn failure: gated and in-flight submissions fail
      // other-class on the completion side (async delivery — never call
      // back inside the primitive's synchronous segment). The failed
      // generation stays in the slot; no automatic respawn.
      finalizeIo((_) => true, BackendTransferError.other);
      purgeGated((_) => true);
      _failAllQueuedWatches(
        StateError(
          'dusb: event pump spawn failed; hotplug registration unavailable',
        ),
      );
    },
    onIdleShutdown: _onPumpIdleShutdown,
  );

  /// Batch failure settlement for queued watches (spawn failure /
  /// quench aftercare).
  void _failAllQueuedWatches(StateError error) {
    for (final w in List.of(_watchQueue)) {
      _failWatch(w, error);
    }
    _watchQueue.clear();
  }

  /// Drain-to-zero aftercare. The **watch queue may legally be
  /// non-empty** (a watch registered during incubation can legitimately
  /// meet a quench — e.g. open → watch → close; settles as a
  /// registration failure); the **gate queue must be empty** (quench
  /// presupposes in-flight transfers settled — a gated submission then
  /// is an orchestration violation, settled cancelled defensively).
  void _onPumpIdleShutdown() {
    _failAllQueuedWatches(
      StateError(
        'dusb: event pump has gone dark (active sources at zero); hotplug registration unavailable',
      ),
    );
    finalizeIo((_) => true, BackendTransferError.cancelled);
    purgeGated((_) => true);
  }

  /// Pump spawn-failure marker (gated and new submissions fail
  /// other-class, delivered on the completion side).
  bool _pumpFailed = false;

  /// dispose already ran (BackendWatchFailed is not delivered on a
  /// torn-down backend).
  bool _disposed = false;

  /// Completion dispatch table (transferId → record).
  final Map<int, _PendingIo> _pendingIo = {};

  /// In-flight control reconciliation table (key → record).
  final Map<int, _PendingControl> _pendingControl = {};

  /// Control reconciliation key allocator (monotonic from 1).
  int _controlSeq = 0;

  /// Readiness gate queue (submit order preserved).
  final Queue<_GatedIo> _gatedIo = Queue();

  /// Pump touch (lazy spawn on first claim / watch / control transfer;
  /// a touch after quench respawns). The pure-registry listDevices path
  /// never touches the pump; string queries and post-open control
  /// transfers do.
  MacOsEventPump ensurePump() => _pumpHost.ensurePump();

  /// Event-source attach (counted; device/interface/watch sources).
  void addEventSource(int address) => _pumpHost.addSource(address);

  /// Event-source detach (-1; idempotent).
  void removeEventSource(int address) => _pumpHost.removeSource(address);

  /// Pump spawn entry (test surface for [resetBackend] regression).
  @visibleForTesting
  MacOsEventPump ensureEventPumpForTesting() => ensurePump();

  /// Non-touching observation of the active pump (test surface; does
  /// not spawn).
  @visibleForTesting
  MacOsEventPump? get pumpForTesting => _pumpHost.pump;

  /// Direct dispatch entry (test surface; assertion carrier for
  /// "copy out before free").
  @visibleForTesting
  void dispatchCompletionForTesting(int refcon, int kr, int bytes) =>
      _dispatchCompletion(refcon, kr, bytes);

  void _flushGated() {
    while (_gatedIo.isNotEmpty) {
      _executeSubmit(_gatedIo.removeFirst());
    }
  }

  /// Dequeue gated submissions (their records are settled separately by
  /// [finalizeIo] with the same predicate — always paired; this only
  /// clears the queue). Used by orphaning / release / dispose /
  /// pump-failure paths so a flush never touches a destroyed
  /// interface's vtable.
  void purgeGated(bool Function(MacOsInterfaceHandle owner) test) {
    final remaining = Queue<_GatedIo>();
    while (_gatedIo.isNotEmpty) {
      final g = _gatedIo.removeFirst();
      if (!test(g.interface)) remaining.add(g);
    }
    _gatedIo.addAll(remaining);
  }

  /// Transfer submit entry: register → readiness gate → vtable async
  /// submit. The return value is the acceptance signal: false = the
  /// real submit failed synchronously (a completion is delivered
  /// synthetically, no FIFO slot taken); true = accepted (queued or
  /// submitted — completion responsibility taken).
  bool submitIo(
    MacOsInterfaceHandle interface, {
    required int transferId,
    required int endpointAddress,
    required Pointer<Uint8> buffer,
    required int length,
    required Duration? timeout,
    required bool isIn,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    _pendingIo[transferId] = _PendingIo(interface, onCompleted);
    final pump = ensurePump();
    final gated = _GatedIo(
      interface: interface,
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      timeoutMs: kernelTimeoutMs(timeout),
      isIn: isIn,
    );
    if (_pumpFailed) {
      // Pump spawn failure: completion-side delivery, asynchronous (a
      // submit primitive must never call back in its synchronous
      // segment).
      _completeAsync(transferId: transferId, error: BackendTransferError.other);
      return false;
    }
    if (pump.isReady) {
      return _executeSubmit(gated);
    }
    _gatedIo.add(gated);
    return true;
  }

  /// The real submit (after readiness; shared by gate flush and the
  /// direct path). A failed submit completes in place (the Future would
  /// hang otherwise). Returns the acceptance result.
  bool _executeSubmit(_GatedIo g) {
    // Settled synthetically while queued (release / orphaning / late
    // flush after pump failure) — no record means skip, never touch a
    // possibly destroyed interface's vtable.
    if (!_pendingIo.containsKey(g.transferId)) return false;
    final pump = _pumpHost.pump;
    if (pump == null || !pump.isReady) {
      // Structurally unreachable (the claim source keeps the pump alive
      // and ready until the flush) — defense under the quench model:
      // fail on the completion side; never touch a dead isolate's
      // callback address (dangling trampoline).
      _completeAsync(
        transferId: g.transferId,
        error: BackendTransferError.other,
      );
      return false;
    }
    final ioCallbackAddress = pump.ioCallbackAddress;
    if (ioCallbackAddress == null) {
      // The getter returns null after listener close (dead pump) —
      // same-family defense as the isReady guard above; explicit
      // completion-side failure instead of a null dereference.
      _completeAsync(
        transferId: g.transferId,
        error: BackendTransferError.other,
      );
      return false;
    }
    final callback =
        Pointer<NativeFunction<IoAsyncCallback1Native>>.fromAddress(
          ioCallbackAddress,
        );
    final refcon = Pointer<Void>.fromAddress(g.transferId);
    final pipe = g.interface.pipeFor(g.endpointAddress);
    int kr;
    if (pipe == null) {
      // No endpoint → pipeRef mapping (alt-setting race / descriptor
      // mismatch) — submit failure (other, BadArgument platform code).
      kr = kIOReturnBadArgument;
    } else if (g.timeoutMs > 0 && pipe.transferType == kUSBBulk) {
      // Bulk kernel-timeout variant (both TO arguments carry the same
      // value).
      kr = g.isIn
          ? g.interface.rawInterface.readPipeAsyncTO(
              pipe.pipeRef,
              g.buffer,
              g.length,
              g.timeoutMs,
              g.timeoutMs,
              callback,
              refcon,
            )
          : g.interface.rawInterface.writePipeAsyncTO(
              pipe.pipeRef,
              g.buffer,
              g.length,
              g.timeoutMs,
              g.timeoutMs,
              callback,
              refcon,
            );
    } else {
      kr = g.isIn
          ? g.interface.rawInterface.readPipeAsync(
              pipe.pipeRef,
              g.buffer,
              g.length,
              callback,
              refcon,
            )
          : g.interface.rawInterface.writePipeAsync(
              pipe.pipeRef,
              g.buffer,
              g.length,
              callback,
              refcon,
            );
    }
    if (kr != kIOReturnSuccess) {
      // Submit-side classification: disconnect codes → Disconnected,
      // everything else other.
      _completeAsync(
        transferId: g.transferId,
        error: mapMacSubmitError(kr),
        platformCode: kr,
      );
      return false;
    }
    return true;
  }

  /// Pump completion dispatch (owning event loop; a late real callback
  /// whose record was already settled is silently dropped — settled
  /// facts are never rewritten). Refcon intervals: the control base
  /// segment indexes [_pendingControl], the rest are pipe-IO ids.
  void _dispatchCompletion(int refcon, int kr, int bytes) {
    if (isControlRefcon(refcon)) {
      final rec = _pendingControl.remove(refcon - kControlRefconBase);
      // A late real callback (record already settled) is silently
      // dropped — same rule as the pipe side (never dereference a
      // freed buffer).
      if (rec == null) return;
      // The IN copy-out happens **before** the buffer is freed (after
      // the free the pointer dangles; the callback's arrival means
      // kernel-side access has stopped).
      Uint8List? data;
      if (rec.isIn && isControlSuccess(kr)) {
        final n = bytes > rec.length ? rec.length : bytes;
        data = Uint8List.fromList(rec.data.asTypedList(n));
      }
      _releaseControlRecord(rec);
      rec.onResult(kr, bytes, data, null);
      return;
    }
    final transferId = refcon;
    final rec = _pendingIo.remove(transferId);
    if (rec == null) return;
    if (kr == kIOReturnSuccess || kr == kIOReturnUnderrun) {
      rec.onCompleted(
        BackendTransferSucceeded(transferId, actualLength: bytes),
      );
      return;
    }
    final error = mapMacTransferCompletionError(kr);
    rec.onCompleted(
      BackendTransferFailed(
        transferId,
        error: error,
        partialLength: bytes,
        platformCode: kr,
      ),
    );
  }

  // ----- Control-transfer reconciliation -----

  /// Registers an in-flight control transfer (submit's synchronous
  /// segment) and returns the reconciliation key (refcon = base + key).
  /// The buffer's **ownership moves to the record** — the caller must
  /// not free it afterwards. A non-null [origin] marks an interface-
  /// level forwarded request (the targeted cancel criterion).
  int registerControl(
    MacOsDeviceHandle handle,
    Pointer<Uint8> data,
    int length,
    bool isIn,
    void Function(int? kr, int lenDone, Uint8List? data, UsbException? error)
    onResult, {
    MacOsInterfaceHandle? origin,
  }) {
    final key = ++_controlSeq;
    _pendingControl[key] = _PendingControl(
      handle,
      data,
      length,
      isIn,
      onResult,
      origin: origin,
    );
    return key;
  }

  /// Keyed finalizer attachment (submit segment, before the real system
  /// call): the `detach: rec` key must be given at attach time
  /// (keyless attachments cannot be removed). Attached between
  /// registration and the real submit — no GC window.
  void attachControlBufferFinalizer(int key) {
    final rec = _pendingControl[key];
    if (rec == null || rec.finalizerAttached) return;
    _controlBufferFinalizer.attach(
      rec,
      Pointer<Void>.fromAddress(rec.data.address),
      detach: rec,
    );
    rec.finalizerAttached = true;
  }

  /// Single-point release at record destruction: detach the keyed
  /// backstop + free the buffer. All three exits go through here, each
  /// after the relevant system boundary (see the class invariant).
  /// Idempotent.
  void _releaseControlRecord(_PendingControl rec) {
    if (rec.released) return;
    rec.released = true;
    if (rec.finalizerAttached) {
      rec.finalizerAttached = false;
      _controlBufferFinalizer.detach(rec);
    }
    calloc.free(rec.data);
  }

  /// Removes a record (submit-failure in-place path — the Future is
  /// settled by the submitter's throw, so the record must not linger: a
  /// late real callback would collide with key reuse). A failed submit
  /// means the buffer was never accessed — destruction is safe.
  void removeControl(int key) {
    final rec = _pendingControl.remove(key);
    if (rec != null) _releaseControlRecord(rec);
  }

  /// In-flight control record table view (release-assertion anchor).
  @visibleForTesting
  Map<int, ControlRecordForTesting> get pendingControlForTesting =>
      _pendingControl;

  /// Whether the handle has in-flight control transfers (the
  /// AbortPipeZero send criterion — none in flight means no call).
  bool hasPendingControl(MacOsDeviceHandle handle) {
    for (final rec in _pendingControl.values) {
      if (identical(rec.handle, handle)) return true;
    }
    return false;
  }

  /// Whether the given interface origin has in-flight control transfers
  /// (the targeted-cancel send criterion; separate from the handle-level
  /// [hasPendingControl] — device-level requests belong to no
  /// interface).
  bool hasPendingControlFrom(MacOsInterfaceHandle origin) {
    for (final rec in _pendingControl.values) {
      if (identical(rec.origin, origin)) return true;
    }
    return false;
  }

  /// Batch synthetic settlement (dispose defense / invalidation
  /// aftercare): remove records + destroy buffers + deliver
  /// asynchronously (never call back inside a primitive's synchronous
  /// segment). Races against late real callbacks resolve first-wins.
  /// Buffers are freed with the record — every call site sits after the
  /// triggering system call returned.
  void finalizeControl(
    bool Function(MacOsDeviceHandle handle) test,
    UsbException error,
  ) {
    for (final key in List.of(_pendingControl.keys)) {
      final rec = _pendingControl[key]!;
      if (test(rec.handle)) {
        _pendingControl.remove(key);
        _releaseControlRecord(rec);
        Timer.run(() => rec.onResult(null, 0, null, error));
      }
    }
  }

  /// Synthetic settlement (cancel / disconnect / invalidation /
  /// teardown defense): remove the record + deliver asynchronously.
  /// Races against late real callbacks resolve first-wins — the late
  /// one is dropped by the record-missing branch of
  /// [_dispatchCompletion].
  void _completeAsync({
    required int transferId,
    required BackendTransferError error,
    int partialLength = 0,
    int? platformCode,
  }) {
    final rec = _pendingIo.remove(transferId);
    if (rec == null) return;
    Timer.run(() {
      rec.onCompleted(
        BackendTransferFailed(
          transferId,
          error: error,
          partialLength: partialLength,
          platformCode: platformCode,
        ),
      );
    });
  }

  /// Batch synthetic settlement (disconnect / invalidation /
  /// release-dispose defense).
  void finalizeIo(
    bool Function(MacOsInterfaceHandle owner) test,
    BackendTransferError error,
  ) {
    for (final id in List.of(_pendingIo.keys)) {
      if (test(_pendingIo[id]!.owner)) {
        _completeAsync(transferId: id, error: error);
      }
    }
  }

  /// Cancels this endpoint's gated submissions (AbortPipe cannot reach
  /// submissions that never entered the kernel; the core's cancelAll /
  /// release / close waits close over this).
  void cancelGated(MacOsInterfaceHandle interface, int endpointAddress) {
    final remaining = Queue<_GatedIo>();
    while (_gatedIo.isNotEmpty) {
      final g = _gatedIo.removeFirst();
      if (identical(g.interface, interface) &&
          g.endpointAddress == endpointAddress) {
        _completeAsync(
          transferId: g.transferId,
          error: BackendTransferError.cancelled,
        );
      } else {
        remaining.add(g);
      }
    }
    _gatedIo.addAll(remaining);
  }

  // ----- Enumeration (watch and list share one probe path — the
  // watch ≡ list coverage invariant) -----

  @override
  Future<List<BackendDeviceInfo>> listDevices() async {
    final out = <BackendDeviceInfo>[];
    _forEachUsbDeviceService((service) {
      final info = probeUsbDevice(service);
      if (info != null) out.add(info);
    });
    return out;
  }

  @override
  List<BackendBusInfo> listBuses() {
    // The four dictionaries are the controllerType criterion (the type
    // comes from the enumeration dictionary, never inferred from
    // properties — as in nusb). Intel UHCI buses are outside the
    // coverage (the same blind spot as nusb).
    const dicts = [
      ('AppleUSBXHCI', UsbControllerType.xhci),
      ('AppleUSBEHCI', UsbControllerType.ehci),
      ('AppleUSBOHCI', UsbControllerType.ohci),
      ('AppleUSBVHCI', UsbControllerType.vhci),
    ];
    final out = <BackendBusInfo>[];
    for (final (name, type) in dicts) {
      _forEachMatchingService(name, (service) {
        final bus = probeControllerBus(service, type);
        if (bus != null) out.add(bus);
      });
    }
    return out;
  }

  /// Enumerates `IOUSBDevice` matching services, invoking the body per
  /// service and releasing each reference (the dictionary's +1 is
  /// consumed by getMatchingServices; the iterator and each handle's
  /// +1 are released via IOObjectRelease).
  void _forEachUsbDeviceService(void Function(int service) body) =>
      _forEachMatchingService('IOUSBDevice', body);

  /// Enumerates matching services by class name (the parameterized
  /// form reused by the listBuses dictionaries; same ownership rules).
  void _forEachMatchingService(
    String className,
    void Function(int service) body,
  ) {
    final namePtr = className.toNativeUtf8();
    final dict = ioServiceMatching(namePtr);
    calloc.free(namePtr);
    if (dict == nullptr) {
      throw UsbUnknownException('dusb: IOServiceMatching("$className") failed');
    }
    final iter = calloc<Uint32>();
    try {
      final kr = getMatchingServices(kIOMainPortDefault, dict, iter);
      // The dict's +1 was consumed by this call — no CFRelease.
      if (kr != kIOReturnSuccess) {
        throw UsbUnknownException(
          'dusb: IOServiceGetMatchingServices failed '
          '(IOReturn 0x${kr.toRadixString(16)})',
          osErrorCode: kr,
        );
      }
      int service;
      while ((service = iteratorNext(iter.value)) != 0) {
        try {
          body(service);
        } finally {
          objectRelease(service);
        }
      }
    } finally {
      // The iterator's own +1 is released in the finally: a body throw
      // does not leak (equivalent to nusb's IoServiceIterator Drop).
      // On failure the handle is unset (calloc zeroes → 0) and 0 is
      // skipped.
      if (iter.value != 0) objectRelease(iter.value);
      calloc.free(iter);
    }
  }

  // ----- Device open -----

  /// fd adoption: macOS has no usbfs fd form — rejected (`from_fd` is
  /// a Linux-only member).
  @override
  Future<BackendFdAdoption> openDeviceFromFd(int fd) async {
    throw UnsupportedError(
      'dusb: openFromFd is Linux / Android only (macOS has no usbfs fd form)',
    );
  }

  @override
  Future<BackendDeviceHandle> openDevice(BackendDeviceId id) async {
    final service = _requireService(id);
    try {
      final props = readRegistryProperties(service);
      // The open-chain FFI (user client creation with the NoResources
      // real-sleep retry, USBDeviceOpen lazy exclusivity, device event
      // source creation — with all rollback branches) runs on the
      // control-plane helper isolate: a kernel-level hang hangs only
      // the helper. Routing targets the device's shard — one hung
      // device blocks only its own shard. The service handle's +1
      // belongs to this caller; the helper only uses it.
      final reply = await controlPlane
          .forDevice(id.nativeKey)
          .call(ControlOpen(service: service));
      if (reply is ControlFailed) throw reply.error;
      reply as ControlOpened;
      final handle = MacOsDeviceHandle.create(
        backend: this,
        registryId: id.nativeKey,
        deviceRawAddress: reply.deviceRaw,
        props: props,
        openedExclusive: reply.openedExclusive,
        deviceEventSourceAddress: reply.eventSourceAddress,
      );
      // Attach the device event source to the pump (counted; the
      // source was already created by the helper — this is wiring, and
      // the pump's pending queue covers the not-ready case). An
      // unexpected throw here fails the open — handle.dispose() runs
      // the full rollback.
      try {
        _pumpHost.addSource(reply.eventSourceAddress);
      } on Object {
        handle.dispose();
        rethrow;
      }
      return handle;
    } finally {
      objectRelease(service);
    }
  }

  /// Finds the service with the given registry entry ID (null if
  /// absent). On a hit, `IOObjectRetain` lends a +1 — the iterator loop
  /// releases the original, the lent reference by the caller's finally.
  int? _findServiceByRegistryId(int registryId) {
    int? found;
    _forEachUsbDeviceService((service) {
      if (found != null) return;
      if (registryEntryIdOf(service) == registryId) {
        objectRetain(service);
        found = service;
      }
    });
    return found;
  }

  /// Re-finds the service by registry entry ID (the device may be
  /// gone between snapshot and action); a miss ends as Disconnected.
  /// Registry reads have no hang face — they stay on the owning
  /// isolate.
  int _requireService(BackendDeviceId id) {
    final service = _findServiceByRegistryId(id.nativeKey);
    if (service == null) {
      throw UsbDisconnectedException(
        'dusb: device not in the enumeration face (registry entry ID '
        '0x${id.nativeKey.toRadixString(16)} — unplugged or re-enumerated)',
      );
    }
    return service;
  }

  // ----- Descriptor queries for unopened devices -----

  @override
  Future<Uint8List> getDescriptorFor(
    BackendDeviceId id, {
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async {
    // Temporary open + immediate dispose (coexists with a user-held
    // handle — macOS device-level open is non-exclusive). The open and
    // dispose FFI halves both go through the control plane; the
    // dispose's teardown choreography is fire-and-forget.
    final handle = await openDevice(id);
    try {
      return await handle.getDescriptor(
        descriptorType: descriptorType,
        descriptorIndex: descriptorIndex,
        language: language,
        timeout: timeout,
      );
    } finally {
      handle.dispose();
    }
  }

  @override
  Future<int> getActiveConfigurationValue(
    BackendDeviceId id, {
    Duration? timeout,
  }) async {
    // vtable GetConfiguration (a kernel-cache read) + the nusb-style
    // guess fallback, routed through the device's control-plane shard
    // (the user-client hang face must not sit in the enumeration-lane
    // queue blocking watch/list). [timeout] is ignored: a kernel-cache
    // read has no IO and no timeout semantics. An unplug during the
    // query settles as Disconnected; the cached value may lag the
    // device's actual state.
    final service = _requireService(id);
    try {
      final reply = await controlPlane
          .forDevice(id.nativeKey)
          .call(ControlGetConfiguration(service: service));
      if (reply is ControlFailed) throw reply.error;
      return (reply as ControlConfigurationValue).configurationValue;
    } finally {
      objectRelease(service); // same as ControlOpen: the helper only uses it
    }
  }

  // ----- Hotplug (double registration via
  // IOServiceAddMatchingNotification, notification sources on the
  // shared pump; the arm iterator is drained and discarded; probe/key
  // reads run on the enumeration-lane queue) -----

  /// Hotplug probe relay (the owning-side routing face): the pump's
  /// handed-off service +1 goes with the request into the
  /// **enumeration-lane queue** — deliberately not any device's
  /// control-plane shard, so a single hung device cannot block
  /// watch/list. Results arrive as `BackendDeviceArrived` /
  /// `BackendDeviceLeft`; delivery order = request order = pump
  /// callback trigger order.
  ///
  /// Per-entry silent-skip semantics: a null probe (missing keys / dead
  /// entry), a missing nativeKey, and mapped [ControlFailed] are all
  /// non-events. On [ControlFailed.notExecuted] the helper's
  /// finally-release will not happen — reap the handed-off +1 here (an
  /// in-flight request ended early by dispose has notExecuted = false:
  /// the helper FIFO still releases it — no double release).
  void _onHotplugProbeRequest(PumpHotplugProbeRequest request) {
    final service = request.service;
    controlPlane.probes
        .call(
          request.arrived
              ? ControlProbeArrived(service: service)
              : ControlProbeLeft(service: service),
        )
        .then((reply) {
          switch (reply) {
            case ControlFailed(notExecuted: true):
              objectRelease(service); // never reached the helper — reap here
            case ControlProbed(:final info?):
              if (request.arrived) _dispatchHotplug(BackendDeviceArrived(info));
            case ControlProbedLeft(:final nativeKey?):
              if (!request.arrived) {
                _dispatchHotplug(
                  BackendDeviceLeft(
                    BackendDeviceId(
                      portChain: reply.portChain,
                      nativeKey: nativeKey,
                    ),
                  ),
                );
              }
            case _:
              break; // probe null / missing nativeKey — silent skip
          }
        });
  }

  /// Direct relay entry (test surface — bypasses the pump message
  /// path).
  @visibleForTesting
  void relayHotplugProbeForTesting(PumpHotplugProbeRequest request) =>
      _onHotplugProbeRequest(request);

  /// Active watch registrations.
  final List<_MacOsWatch> _watches = [];

  /// Registrations queued while the pump incubates (IOKit registration
  /// needs the callback pointer created inside the pump isolate).
  final List<_MacOsWatch> _watchQueue = [];

  void _dispatchHotplug(BackendHotplugEvent event) {
    for (final w in List.of(_watches)) {
      if (w.active) w.onEvent(event);
    }
  }

  /// Registration-failure delivery (never inside the primitive's
  /// synchronous segment — Timer.run async).
  void _failWatch(_MacOsWatch w, Object error) {
    w.active = false;
    _watches.remove(w);
    _watchQueue.remove(w);
    Timer.run(() {
      if (!_disposed) w.onEvent(BackendWatchFailed(error));
    });
  }

  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) {
    final watch = _MacOsWatch(this, onEvent);
    final pump = ensurePump();
    if (pump.isReady) {
      // Pump ready: complete the IOKit registration in the synchronous
      // segment (a synchronous throw is the registration-failure
      // channel).
      _registerWatchIoKit(watch, pump);
    } else if (_pumpFailed) {
      throw StateError(
        'dusb: event pump spawn failed; hotplug registration unavailable',
      );
    } else {
      // Pump incubating: queue for registration on ready (arrival
      // events before readiness do not exist anyway — the incremental
      // semantics anchor at registration completion; no events lost).
      _watchQueue.add(watch);
      pump.ready.then((_) {
        if (watch.active && _watchQueue.remove(watch)) {
          _registerWatchIoKit(watch, pump);
        }
      }, onError: (Object e) => _failWatch(watch, e));
    }
    return watch;
  }

  /// IOKit registration sequence (owning synchronous segment; failures
  /// throw, an inactive watch is silent): notification port → double
  /// registration (FirstMatch / Terminate) → arm iterator drained and
  /// discarded (no replay) → source attached to the pump. Dictionary
  /// references are consumed by AddMatchingNotification; the iterators
  /// and port are released by [_MacOsWatch.stop].
  void _registerWatchIoKit(_MacOsWatch watch, MacOsEventPump pump) {
    if (!watch.active) return; // cancel beat registration — plain exit
    final port = ioNotificationPortCreate(kIOMainPortDefault);
    if (port == nullptr) {
      _failWatch(watch, StateError('dusb: IONotificationPortCreate failed'));
      return;
    }
    try {
      final callback =
          Pointer<NativeFunction<IoServiceMatchingCallbackNative>>.fromAddress(
            pump.hotplugCallbackAddress!,
          );
      var firstMatch = 0;
      try {
        firstMatch = _addMatchingNotification(
          port,
          kIOFirstMatchNotification,
          callback,
          Pointer<Void>.fromAddress(1),
        );
        final terminated = _addMatchingNotification(
          port,
          kIOTerminatedNotification,
          callback,
          Pointer<Void>.fromAddress(2),
        );
        final source = ioNotificationPortGetRunLoopSource(port);
        // Source attach goes through the host (counted — the watch
        // source is one of the counting members; the pump parameter
        // here is only the callback-address carrier).
        _pumpHost.addSource(source.address);
        watch
          .._port = port.address
          .._iterFirstMatch = firstMatch
          .._iterTerminated = terminated
          .._source = source.address
          ..registered = true;
        firstMatch = 0; // ownership handed to the watch
        _watches.add(watch);
      } finally {
        // Half-registered (second registration / source attach
        // failed): release the already-returned iterator +1 in place
        // (not yet owned by the watch).
        if (firstMatch != 0) objectRelease(firstMatch);
      }
    } catch (e) {
      ioNotificationPortDestroy(port);
      _failWatch(watch, e);
    }
  }

  /// One matching-notification registration: returns the armed
  /// iterator (already drained — only a drained iterator arms later
  /// events; draining is what makes the registration incremental
  /// rather than a replay).
  int _addMatchingNotification(
    Pointer<Void> port,
    Pointer<Utf8> notificationType,
    Pointer<NativeFunction<IoServiceMatchingCallbackNative>> callback,
    Pointer<Void> refcon,
  ) {
    final className = 'IOUSBDevice'.toNativeUtf8();
    final dict = ioServiceMatching(className);
    calloc.free(className);
    final iter = calloc<Uint32>();
    try {
      final kr = ioServiceAddMatchingNotification(
        port,
        notificationType,
        dict, // its +1 consumed by this call (CF_RELEASES_ARGUMENT)
        callback,
        refcon,
        iter,
      );
      if (kr != kIOReturnSuccess) {
        throw StateError(
          'dusb: IOServiceAddMatchingNotification failed '
          '(IOReturn 0x${(kr & 0xffffffff).toRadixString(16)})',
        );
      }
      // Drain the armed iterator: existing devices are silently let go
      // here (no replay), IOObjectRelease returns each +1; the
      // iterator's own +1 is released by watch.stop.
      int service;
      while ((service = iteratorNext(iter.value)) != 0) {
        objectRelease(service);
      }
      return iter.value;
    } finally {
      calloc.free(iter);
    }
  }

  /// Watch teardown (stop / dispose paths): detach the source →
  /// release both iterators → destroy the notification port (the last
  /// source detaching quenches the pump). Idempotent.
  void _teardownWatch(_MacOsWatch watch) {
    final source = watch._source;
    if (source != null) {
      _pumpHost.removeSource(source);
      watch._source = null;
    }
    final firstMatch = watch._iterFirstMatch;
    if (firstMatch != null) {
      objectRelease(firstMatch);
      watch._iterFirstMatch = null;
    }
    final terminated = watch._iterTerminated;
    if (terminated != null) {
      objectRelease(terminated);
      watch._iterTerminated = null;
    }
    final port = watch._port;
    if (port != null) {
      ioNotificationPortDestroy(Pointer<Void>.fromAddress(port));
      watch._port = null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    // Teardown defense: leftover records settle as Cancelled (the
    // core's orchestration should have gone first — this sweeps
    // finalizer-bypass strays). Control transfers likewise: buffers
    // are freed with the records — the resetBackend precondition is
    // that handles are already destroyed, their Close/Release
    // boundaries passed, so the release is safe.
    finalizeControl(
      (_) => true,
      UsbTransferCancelledException(
        'dusb: backend teardown — in-flight control transfers settle at teardown',
      ),
    );
    finalizeIo((_) => true, BackendTransferError.cancelled);
    purgeGated((_) => true);
    // Tear down all watches (stop is idempotent by contract).
    for (final w in List.of(_watches)) {
      w.stop();
    }
    _watchQueue.clear();
    // Hard pump teardown (resetBackend path only — production relies
    // on drain-to-zero; ignores the count and clears the source table.
    // Cross-thread CFRunLoopStop is legal). The onIdleShutdown
    // aftercare fires as a no-op — everything is already cleared here.
    _pumpHost.dispose();
    // Hard control-plane teardown: queued/in-flight requests fail (a
    // disaster backstop — the core should have closed first); the
    // helper exits naturally on stop.
    controlPlane.dispose();
  }
}

/// One watch registration: the IOKit notification resource holder
/// ([stop] idempotent; teardown per [MacOsBackend._teardownWatch]).
final class _MacOsWatch implements BackendWatchHandle {
  _MacOsWatch(this._backend, this.onEvent);

  final MacOsBackend _backend;

  /// Event delivery target (dropped once active=false after cancel).
  final void Function(BackendHotplugEvent) onEvent;

  /// Active flag (post-stop events dropped — the race-window clause).
  bool active = true;

  /// IOKit registration completed (false = queued / failed).
  bool registered = false;

  int? _port; // IONotificationPortRef address
  int? _iterFirstMatch; // the two registration iterators (+1, freed by stop)
  int? _iterTerminated;
  int? _source; // run loop source address (Get rule — never released)

  @override
  void stop() {
    if (!active) return;
    active = false;
    _backend._watches.remove(this);
    _backend._watchQueue.remove(this);
    if (registered) _backend._teardownWatch(this);
  }
}

// ---------------------------------------------------------------------------
// Registry property reads (macos_registry.dart) and the enumeration
// probe (macos_probe.dart) are shared modules; the NoResources
// real-sleep retry (sleepMillis) lives in iokit_c.dart and runs on the
// control-plane helper with the open chain.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Transfer-family error mapping (pure functions extracted verbatim from
// the dispatch/submit paths; cross-platform pure-logic test anchors).
// ---------------------------------------------------------------------------

/// Pipe-IO **completion-side** error mapping (STALL / disconnect /
/// cancel / timeout / fault (Overrun·NotResponding) / fallback).
BackendTransferError mapMacTransferCompletionError(int kr) => switch (kr) {
  kIOUSBPipeStalled => BackendTransferError.stall,
  kIOReturnNoDevice || kIOReturnNotOpen => BackendTransferError.disconnected,
  kIOReturnAborted => BackendTransferError.cancelled,
  kIOUSBTransactionTimeout => BackendTransferError.timedOut,
  kIOReturnOverrun || kIOReturnNotResponding => BackendTransferError.fault,
  _ => BackendTransferError.unknown,
};

/// Pipe-IO **submit-side** error mapping (disconnect codes →
/// Disconnected, everything else other). NotReady counts as disconnect
/// — the device-unavailable class (real unplug and ReEnumerate both
/// surface it at submit time); an intentional refinement over nusb,
/// which leaves it unmapped.
BackendTransferError mapMacSubmitError(int kr) => switch (kr) {
  kIOReturnNoDevice ||
  kIOReturnNotOpen ||
  kIOReturnNotReady => BackendTransferError.disconnected,
  _ => BackendTransferError.other,
};
