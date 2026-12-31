/// Library core: the post-open handle chain.
///
/// The real object chain behind the public API: `claimInterface()` →
/// [UsbInterface] → `endpoint()` → lightweight endpoint views; the
/// release/close two-level explicit contract (frozen from the first
/// call, idempotent) and the Finalizer last-resort cleanup are
/// orchestrated here. Also home to: control transfers and the alt
/// setting family; reset / setConfiguration invalidation (teardown
/// shaped like disconnect but distinctly typed); the per-handle
/// [TransferRegistry] and the endpoint submit family; the macOS
/// interrupt timed-call exclusivity; the handle-level [BufferPool]
/// and the lease half of the two data channels; stream / sink
/// pipeline assembly ([stream_sink.dart]) with kill-before-cancel
/// teardown ordering; and the endpoint-in-hand criterion for
/// setAltSetting.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as ffi;
import 'package:meta/meta.dart';

import 'backend.dart';
import 'buffer_pool.dart';
import 'debug_hints.dart';
import 'descriptors.dart';
import 'device.dart';
import 'endpoint.dart';
import 'exceptions.dart';
import 'interface.dart';
import 'stream_sink.dart';
import 'transfer.dart';
import 'transfer_registry.dart';

/// Wiring point of `_Device.open()` (delegated from enumeration.dart —
/// `_DeviceHandle` is a private implementation class, never leaked by
/// name). The backend open chain may run asynchronously (macOS
/// control-plane helper isolate) — errors surface as Future errors.
/// [speed] is the enumeration-view snapshot pass-through (**required**:
/// a silently-missing value degrading to unknown would be
/// indistinguishable from "unavailable at enumeration time").
Future<UsbDeviceHandle> openBackendDevice(
  UsbBackend backend,
  BackendDeviceId id, {
  required UsbSpeed speed,
}) async {
  return _DeviceHandle.create(await backend.openDevice(id), id, speed: speed);
}

/// Probe-exposure variant of [openBackendDevice]: same open chain,
/// additionally handing the backend handle to the caller (probe
/// injection seams such as `MacOsDeviceHandle
/// .reEnumerateForTesting`). The public API has zero backend
/// concepts, so this never enters the public export face; the
/// visible-for-testing semantics are enforced by call-site
/// discipline (the probe tooling is the exemption precedent).
@visibleForTesting
Future<(UsbDeviceHandle, BackendDeviceHandle)>
openBackendDeviceExposingBackendForTesting(
  UsbBackend backend,
  BackendDeviceId id, {
  required UsbSpeed speed,
}) async {
  final backendHandle = await backend.openDevice(id);
  return (
    await _DeviceHandle.create(backendHandle, id, speed: speed),
    backendHandle,
  );
}

/// Implementation of the public `UsbDeviceHandle.openFromFd`
/// (forwarded from the static member in device.dart). **fd
/// takeover**: after adoption the fd's lifecycle belongs to the
/// handle — `close()` closes it through the backend dispose (on
/// Linux via the control-plane helper queue, FIFO-ordered); the
/// caller must not use it afterwards.
///
/// The open flow shares `_DeviceHandle.create` with the enumeration
/// path: descriptor tree from fd blob reads, active config from an
/// ep0 GET_CONFIGURATION with a bounded timeout (falling back to the
/// single-configuration descriptor value on failure), speed from the
/// construction-time snapshot. Errors surface from the completion
/// side.
Future<UsbDeviceHandle> openFromFdImpl(int fd) async {
  if (fd < 0) {
    throw ArgumentError.value(fd, 'fd', 'file descriptor must not be negative');
  }
  final backend = ensureBackend();
  final adoption = await backend.openDeviceFromFd(fd);
  return _DeviceHandle.create(
    adoption.handle,
    adoption.id,
    speed: adoption.speed,
  );
}

/// Live-handle registry (the addressing face of the disconnect
/// ordering guarantee): when `BackendDeviceLeft` arrives, all
/// in-flight work of that device's handles is synchronously
/// batch-settled before the event is delivered — the two signal
/// sources (terminated notification and NoDevice transfer
/// completions) have no system-guaranteed order; whichever arrives
/// first performs the whole settlement. Key =
/// [BackendDeviceId.nativeKey].
///
/// Entries are [WeakReference]s: holding handles strongly would make
/// them uncollectable, defeating the Finalizer last resort for
/// forgotten closes. GC'd entries (target == null) are cleaned up on
/// the next addressing pass; a dropped handle has no in-flight
/// delivery duty (its records go with the object).
final Map<int, Set<WeakReference<_DeviceHandle>>> _liveHandlesByDevice = {};

/// Disconnect-coordination entry (called by the hotplug core when
/// BackendDeviceLeft arrives, before the state machine rules): every
/// in-flight transfer of that device's handles settles with a
/// synthesized disconnected outcome (late real callbacks are dropped
/// by first-settler-wins in the registry / backend dispatch). A
/// synchronous primitive — must complete before event delivery.
/// Device-level operations settle likewise via the pending-op
/// ledger. New submits after this point never reach the backend —
/// the handle's disconnect flag simulates Disconnected completions
/// in the synchronous section.
void finalizeDisconnectedHandles(BackendDeviceId id) {
  final handles = _liveHandlesByDevice[id.nativeKey];
  if (handles == null) return;
  for (final ref in List.of(handles)) {
    final handle = ref.target;
    if (handle == null) {
      handles.remove(ref); // GC'd: clean the dead entry (see class note)
      continue;
    }
    handle._finalizeByDisconnect();
  }
}

/// The opened-handle implementation.
class _DeviceHandle implements UsbDeviceHandle {
  _DeviceHandle._(this._backendHandle, this._deviceId, this._speed);

  final BackendDeviceHandle _backendHandle;

  /// Device identity (the registry key for disconnect coordination;
  /// see [finalizeDisconnectedHandles]).
  final BackendDeviceId _deviceId;

  /// Enumeration-view speed snapshot (the public `speed` getter's
  /// data source — passed through from open, not a backend query).
  final UsbSpeed _speed;

  /// Set as soon as close is initiated (one rule for in-progress and
  /// completed alike).
  bool _closed = false;

  /// reset / setConfiguration took effect (handle IO invalidated).
  /// Distinct from [_closed]: the reclamation duty survives — close
  /// stays callable and required; the close terminal state takes
  /// precedence (everything else non-transfer throws StateError
  /// synchronously after it).
  bool _invalidated = false;

  /// Disconnect flag (set at the tail of
  /// [_finalizeByDisconnect]): afterwards new submits from this
  /// handle never enter the backend — the synchronous section
  /// simulates Disconnected completions (no FIFO slot, never throws
  /// synchronously). Motivation: the Windows acceptance window
  /// (disconnect delivered, handle not yet closed) where WinUSB
  /// still accepts new bulk submits → the IRP hangs and no cancel
  /// primitive can settle it → the transfer Future and the close /
  /// release orchestration hang together. Setting the flag after the
  /// batch settlement keeps close's wait face empty and bounded.
  /// Distinct from [_invalidated]: disconnect does not enter the
  /// persistent death-state ranking (the reclamation duty continues;
  /// the transfer-face freeze is orthogonal); persistent death
  /// states ([_closed] / [_invalidated] / interface release) are
  /// still ruled on before this flag. Interface-level control
  /// transfers join the refusal (plain Disconnected); device-
  /// level operations stay unflagged (see [_finalizeByDisconnect]).
  bool _disconnected = false;

  /// Current-configuration cache (one GET_CONFIGURATION at open; 0
  /// on query failure — the same tolerance as nusb's
  /// `unwrap_or(0)`. After invalidation the old value keeps
  /// returning: what's invalidated is IO, not snapshot data).
  int _activeConfiguration = 0;

  /// The first close's Future (idempotent cache — a second call
  /// returns the same Future, never throws).
  Future<void>? _closeFuture;

  /// Claimed interfaces (removed on release, invalidated wholesale
  /// on close).
  final List<_Interface> _claims = [];

  /// The per-handle in-flight transfer registry (one per opened
  /// device; torn down at close disposal step 4).
  final TransferRegistry _registry = TransferRegistry();

  /// The handle-level buffer pool (anchored to the handle: allocation
  /// outlives interface releases, close is the sole reclamation
  /// point). `isZeroCopy` comes from the backend capability bit
  /// `bufferDmaDirect`. Assembled during create (the capability bit
  /// is unavailable at construction).
  late final BufferPool _pool;

  /// Batch-cancel orchestration (shared by cancelAll / release /
  /// close teardown): predicate snapshot → mark user-cancelled (the
  /// completion-side typing input) → one cancel primitive per
  /// (backend interface, endpoint) group → wait for the whole
  /// cancelled set to settle. Cancel-primitive errors are swallowed —
  /// disconnect-time cleanup is silent; settlement is backstopped by
  /// backend completions / synthesized settlement.
  Future<void> _cancelInFlight(bool Function(TransferRecord) test) async {
    final snapshot = _registry.snapshotWhere(test);
    if (snapshot.isEmpty) return;
    final groups = <BackendInterfaceHandle, Set<int>>{};
    for (final r in snapshot) {
      r.userCancelled = true;
      (groups[r.backendInterface] ??= {}).add(r.endpointAddress);
    }
    groups.forEach((backend, addresses) {
      for (final address in addresses) {
        try {
          backend.cancelEndpoint(address);
        } catch (_) {}
      }
    });
    await Future.wait([for (final r in snapshot) r.done]);
  }

  /// Last-resort finalizer for a forgotten close: a best-effort
  /// **synchronous subset** at GC time (closing the system handle —
  /// backend dispose includes interface release), no pool reclamation
  /// (old views don't hold handle references; finalizer-freeing pool
  /// memory would break the "readable until close" promise — pool
  /// reclamation belongs to close alone, leak bound = lost slots
  /// until process exit) and no asynchronous waits (nobody can await
  /// a Future inside a finalizer callback). Not guaranteed to run —
  /// never rely on it alone. The callback must not throw — dispose
  /// digests idempotently.
  static final Finalizer<BackendDeviceHandle> _finalizer =
      Finalizer<BackendDeviceHandle>((backendHandle) {
        try {
          backendHandle.dispose();
        } catch (_) {}
      });

  /// The open flow body: read descriptors, parse, assemble caches; a
  /// parse failure ends open with [UsbUnknownException] (device-side
  /// data problem).
  static Future<_DeviceHandle> create(
    BackendDeviceHandle backendHandle,
    BackendDeviceId id, {
    UsbSpeed speed = UsbSpeed.unknown,
  }) async {
    final handle = _DeviceHandle._(backendHandle, id, speed);
    // Pool assembled at open: capability bit + slot factory (Linux
    // mmap backend injects native allocation; other platforms
    // default to calloc).
    handle._pool = BufferPool(
      zeroCopy: backendHandle.bufferDmaDirect,
      slotFactory: backendHandle.bufferSlotFactory,
    );
    _liveHandlesByDevice
        .putIfAbsent(id.nativeKey, () => {})
        .add(WeakReference(handle));
    try {
      final deviceBytes = await backendHandle.getDescriptor(
        descriptorType: usbDescriptorTypeDevice,
        descriptorIndex: 0,
      );
      handle._deviceDescriptor = parseDeviceDescriptor(deviceBytes);
      handle._configurations = [
        for (var i = 0; i < handle._deviceDescriptor.numConfigurations; i++)
          parseConfigurationDescriptor(
            await backendHandle.getDescriptor(
              descriptorType: usbDescriptorTypeConfiguration,
              descriptorIndex: i,
            ),
          ),
      ];
      // Current configuration, determined once: GET_CONFIGURATION
      // (standard request 0x08). Query failure does not block open —
      // single-configuration devices fall back to the descriptor's
      // bConfigurationValue; multi-configuration devices cache 0
      // (indistinguishable from genuinely unconfigured, documented
      // as such). The bounded 200ms timeout (nusb's 50ms with ×4
      // headroom for hub/bus-congested slow paths) keeps the failure
      // path — already backstopped by the fallback — from hanging on
      // a pathological device.
      try {
        final config = await backendHandle.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0x08, // GET_CONFIGURATION
          ),
          1,
          timeout: const Duration(milliseconds: 200),
        );
        if (config.isNotEmpty) handle._activeConfiguration = config[0];
      } on UsbException {
        if (handle._configurations.length == 1) {
          handle._activeConfiguration =
              handle._configurations.single.configurationValue;
        }
        // Multi-config failure: 0 (nothing to guess from).
      }
    } on FormatException catch (e) {
      backendHandle.dispose();
      throw UsbUnknownException(
        'dusb: malformed device descriptor tree, open failed — $e',
      );
    } catch (e) {
      backendHandle.dispose();
      rethrow;
    }
    // Attach the finalizer only after a successful open (failure
    // paths above dispose explicitly).
    _finalizer.attach(handle, backendHandle, detach: handle);
    return handle;
  }

  late UsbDeviceDescriptor _deviceDescriptor;
  late List<UsbConfigurationDescriptor> _configurations;

  // ----- Cached views -----

  @override
  UsbDeviceDescriptor get deviceDescriptor {
    _guardOpen();
    return _deviceDescriptor;
  }

  @override
  UsbSpeed get speed {
    // StateError after close (non-transfer use); invalidated keeps
    // returning the snapshot — invalidated is IO, not snapshot data.
    _guardOpen();
    return _speed;
  }

  @override
  List<UsbConfigurationDescriptor> get configurations {
    _guardOpen();
    return _configurations;
  }

  @override
  int get activeConfigurationNumber {
    // StateError after close; invalidated keeps the cached value.
    _guardOpen();
    return _activeConfiguration;
  }

  // ----- Configuration family -----

  @override
  Future<void> setConfiguration(int configurationValue) {
    // Guard order: close (synchronous StateError) → invalidated
    // (asynchronous HandleInvalidated) → argument domain
    // (synchronous ArgumentError) — terminal states precede the
    // programming-error face, same shape as the control-transfer
    // guard order.
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<void>('setConfiguration($configurationValue)');
    }
    RangeError.checkValueInInterval(
      configurationValue,
      0,
      0xff,
      'configurationValue',
    );
    return _setConfiguration(configurationValue);
  }

  Future<void> _setConfiguration(int configurationValue) async {
    // Preconditions (exclusive open, no claimed interfaces — a
    // system-wide semantic domain) and error mapping belong to the
    // backend (violations end with UsbBusyException).
    await _backendHandle.setConfiguration(configurationValue);
    // At the moment of effect (completion side): write back the
    // cache and invalidate the handle's IO.
    _activeConfiguration = configurationValue;
    _invalidate('setConfiguration');
  }

  @override
  Future<void> reset() {
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<void>('reset');
    }
    return _reset();
  }

  Future<void> _reset() async {
    await _backendHandle.reset();
    _invalidate('reset');
  }

  /// Handle-IO-invalidation orchestration (teardown shaped like
  /// disconnect, distinctly typed): interface objects die with the
  /// handle; active pipelines are killed first (streams/sinks close
  /// with Invalidated); in-flight transfers are batch-settled by the
  /// registry with `UsbTransferInvalidatedException`. [cause] feeds
  /// the later HandleInvalidated messages ('reset' /
  /// 'setConfiguration').
  void _invalidate(String cause) {
    _invalidated = true;
    _invalidatedCause = cause;
    for (final iface in List.of(_claims)) {
      iface._shutdownAllPipelines(
        UsbTransferInvalidatedException(
          'dusb: handle IO invalidated by $cause while transfers were in '
          'flight — pipelines die with their transfers\' terminal type',
        ),
      );
      iface._killByInvalidation();
    }
  }

  /// Invalidation cause (for messages; set together with
  /// [_invalidated]).
  String _invalidatedCause = '';

  /// Device-level operations reaching an invalidated handle end with
  /// [UsbHandleInvalidatedException] as a Future error (async
  /// delivery: the invalidated handle is a side effect of an
  /// operation the affected caller may know nothing about).
  Future<T> _invalidatedError<T>(String what) => Future<T>.error(
    UsbHandleInvalidatedException(
      'dusb: $what never reaches the system — handle IO was invalidated by '
      '${_invalidatedCause.isEmpty ? 'reset/setConfiguration' : _invalidatedCause}',
    ),
  );

  @override
  Future<void> detachKernelDriver(int interfaceNumber) {
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<void>('detachKernelDriver($interfaceNumber)');
    }
    // Meaningful on Linux only; other backends treat it as a no-op
    // success per the contract.
    return _trackDeviceOp(_backendHandle.detachKernelDriver(interfaceNumber));
  }

  @override
  Future<void> attachKernelDriver(int interfaceNumber) {
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<void>('attachKernelDriver($interfaceNumber)');
    }
    return _trackDeviceOp(_backendHandle.attachKernelDriver(interfaceNumber));
  }

  // ----- Descriptor reads -----

  @override
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) {
    // Deliberately not async: the post-close non-transfer guard must
    // throw StateError **synchronously** (inside an async body it
    // would degrade to a Future error — the wrong direction).
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<Uint8List>(
        'getDescriptor(type $descriptorType, index $descriptorIndex)',
      );
    }
    // Descriptor reads ride ep0 control transfers — the same timeout
    // extremes apply.
    final immediate = _immediateControlTimeout(timeout);
    if (immediate != null) return Future<Uint8List>.error(immediate);
    return _trackDeviceOp(
      _backendHandle.getDescriptor(
        descriptorType: descriptorType,
        descriptorIndex: descriptorIndex,
        language: language,
        timeout: timeout,
      ),
    );
  }

  @override
  Future<String> getStringDescriptor(
    int stringIndex, {
    int language = 0x0409,
    Duration? timeout,
  }) {
    _guardOpen(); // synchronous guard, as getDescriptor
    if (_invalidated) {
      // Guard order as the control family: terminal states precede
      // the argument domain.
      return _invalidatedError<String>('getStringDescriptor($stringIndex)');
    }
    if (stringIndex == 0) {
      // Index 0 is the LANGID query in the protocol, not a string —
      // surface the argument error early ("no string index" is the
      // caller's business, visible as index 0 without querying).
      throw ArgumentError.value(
        stringIndex,
        'stringIndex',
        '0 is not a string index',
      );
    }
    // Malformed-descriptor wrapping (handle side:
    // UsbInvalidDescriptorException; the query family and open chain
    // keep Unknown). Non-async face: guards throw synchronously,
    // parsing happens inside the then.
    return getDescriptor(
      descriptorType: usbDescriptorTypeString,
      descriptorIndex: stringIndex,
      language: language,
      timeout: timeout,
    ).then((bytes) {
      try {
        return parseStringDescriptor(bytes);
      } on FormatException catch (e) {
        throw UsbInvalidDescriptorException(
          'dusb: malformed string descriptor, string read failed — $e',
        );
      }
    });
  }

  @override
  Future<List<int>> getStringDescriptorSupportedLanguages({Duration? timeout}) {
    _guardOpen(); // synchronous guard, as getStringDescriptor
    if (_invalidated) {
      return _invalidatedError<List<int>>(
        'getStringDescriptorSupportedLanguages',
      );
    }
    // The LANGID query itself: string index 0 + wIndex 0 (USB 2.0
    // §9.6.7 — index 0's wIndex is always 0, not a language
    // choice). Carried by the getDescriptor family (timeout /
    // cancellation / error mapping all inherited); malformed
    // descriptors wrap as UsbInvalidDescriptorException.
    return getDescriptor(
      descriptorType: usbDescriptorTypeString,
      descriptorIndex: 0,
      language: 0,
      timeout: timeout,
    ).then((bytes) {
      try {
        return parseStringDescriptorLanguages(bytes);
      } on FormatException catch (e) {
        throw UsbInvalidDescriptorException(
          'dusb: malformed LANGID descriptor, LANGID read failed — $e',
        );
      }
    });
  }

  // ----- Control transfers -----

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    required Duration? timeout,
  }) {
    // Synchronous guards (post-close control-class use is
    // non-transfer use); argument domain and timeout extremes also
    // checked synchronously (argument errors are not transfer
    // outcomes). IO outcomes always settle through the Future.
    // Invalidated-state control-class calls are device-level
    // operations → HandleInvalidated.
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<Uint8List>('controlTransferIn');
    }
    _validateControlRequest(request, length: length);
    final immediate = _immediateControlTimeout(timeout);
    if (immediate != null) return Future<Uint8List>.error(immediate);
    return _trackDeviceOp(
      _backendHandle.controlTransferIn(request, length, timeout: timeout),
    );
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    required Duration? timeout,
  }) {
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<int>('controlTransferOut');
    }
    _validateControlRequest(request, data: data);
    final immediate = _immediateControlTimeout(timeout);
    if (immediate != null) return Future<int>.error(immediate);
    return _trackDeviceOp(
      _backendHandle.controlTransferOut(request, data: data, timeout: timeout),
    );
  }

  // ----- Claim chain -----

  @override
  Future<UsbInterface> claimInterface(int interfaceNumber) {
    // Synchronous guard: post-close claim is a device-level
    // operation (synchronous StateError); normal-path errors
    // (NotFound / Busy / IncompatibleDriver) surface as Future
    // errors via the async body.
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<UsbInterface>(
        'claimInterface($interfaceNumber)',
      );
    }
    return _trackDeviceOp(_claim(interfaceNumber, detach: false));
  }

  @override
  Future<UsbInterface> detachAndClaimInterface(int interfaceNumber) {
    _guardOpen();
    if (_invalidated) {
      return _invalidatedError<UsbInterface>(
        'detachAndClaimInterface($interfaceNumber)',
      );
    }
    return _trackDeviceOp(_claim(interfaceNumber, detach: true));
  }

  Future<UsbInterface> _claim(
    int interfaceNumber, {
    required bool detach,
  }) async {
    final altSettings = _altSettingsFor(interfaceNumber);
    // The backend primitive has an async signature (the macOS claim
    // chain runs on the control-plane helper isolate): NotFound /
    // Busy / IncompatibleDriver surface as Future errors; the detach
    // flag is meaningful only to the Linux backend.
    final backendInterface = await _backendHandle.claimInterface(
      interfaceNumber,
      detachKernelDriver: detach,
    );
    final iface = _Interface(this, backendInterface, altSettings);
    _claims.add(iface);
    return iface;
  }

  /// Alternate-setting view source for an interface: located via
  /// [_activeConfiguration]. Unconfigured (0) has no interface face —
  /// claim ends NotFound (the system side has no interface service);
  /// an interface number absent from the current configuration
  /// likewise (interface existence is the backend registry's call;
  /// this is only the configuration-face view's front gate).
  List<UsbInterfaceDescriptor> _altSettingsFor(int interfaceNumber) {
    if (_activeConfiguration != 0) {
      for (final config in _configurations) {
        if (config.configurationValue == _activeConfiguration) {
          final altSettings = [
            for (final i in config.interfaces)
              if (i.interfaceNumber == interfaceNumber) i,
          ];
          if (altSettings.isNotEmpty) return List.unmodifiable(altSettings);
        }
      }
    }
    throw UsbNotFoundException(
      'dusb: current configuration $_activeConfiguration has no interface '
      '$interfaceNumber (device unconfigured, or the interface is not in '
      'the current configuration)',
    );
  }

  @override
  List<UsbInterface> get claimedInterfaces {
    _guardOpen(); // synchronous member: StateError after close
    return List.unmodifiable(_claims);
  }

  // ----- Buffer pool -----

  @override
  UsbBuffer allocateBuffer(int length) {
    // A synchronous member: StateError after close (frozen from the
    // first call); invalidated does not block — pool operations are
    // not IO (the reclamation duty and buffer validity recognize
    // close only).
    _guardOpen();
    return _pool.allocate(length);
  }

  @override
  UsbBufferStats get bufferStats {
    // Production-time observability (leak watching without waiting
    // for the close postmortem); StateError after close as above.
    _guardOpen();
    return _pool.stats;
  }

  // ----- Full teardown -----

  @override
  Future<void> close() {
    // Idempotent: cache the first result — second calls (in progress
    // or completed) return it and never throw; the first call has no
    // synchronous-throw duty either.
    final first = _closeFuture;
    if (first != null) return first;
    _closed = true; // frozen from the first call: set synchronously
    final doing = _dispose();
    _closeFuture = doing;
    return doing;
  }

  /// Disposal order (normative): (1) in-flight settlement → (2) pool
  /// reclamation → (3) close the system handle → (4) tear down the
  /// registry. Cleanup errors during disconnect are silent.
  Future<void> _dispose() async {
    // (1) In-flight settlement: cancel pending control-class
    //     device-level operations (ep0 route — each settles with
    //     Cancelled via its completion; the backend has its own
    //     synthesized-settlement backstop for late arrivals). Kill
    //     active pipelines first (Cancelled; kill precedes the
    //     cancel orchestration — pipelines with a zero in-flight
    //     window don't rely on transfer-settlement mechanics). Then
    //     the equivalent of cancelAll on every endpoint + wait for
    //     settlement.
    _backendHandle.cancelPendingControlTransfers();
    for (final iface in List.of(_claims)) {
      iface._shutdownAllPipelines(
        UsbTransferCancelledException(
          'dusb: handle close teardown — pipelines die with their '
          'transfers\' terminal type',
        ),
      );
    }
    await _cancelInFlight((r) => true);
    for (final iface in List.of(_claims)) {
      iface._killByOwnerClose();
    }
    // (2) Handle-level pool reclamation: freed as a whole (the sole
    //     reclamation point) + the Debug leak report (unreturned
    //     count and capacity). Position fixed: after in-flight
    //     settlement (completion callbacks push lease buffers back
    //     to ready and clear registry references), before the system
    //     handle closes.
    _pool.reclaim();
    // (3) Close the system handle: interface release (the system
    //     side of "closing the handle drops kernel claims" — release
    //     errors silent) + device close.
    for (final iface in List.of(_claims)) {
      iface._releaseBackend();
    }
    _backendHandle.dispose();
    // Native release completion may be asynchronous (Windows TP_IO
    // in-flight drain teardown; macOS control-plane helper Close /
    // Release landing) — await it (under the interface-open
    // exclusivity face, "close returned → reopenable" holds); Linux
    // / fake are always-completed Futures, a zero-hop await.
    await _backendHandle.nativeReleased;
    _finalizer.detach(this);
    // (4) Tear down the in-flight registry (precondition: all
    //     in-flight work settled).
    _registry.dispose();
    // Deregister from disconnect coordination (the handle is
    // settled; later Left events no longer address it).
    final peers = _liveHandlesByDevice[_deviceId.nativeKey];
    if (peers != null) {
      peers.removeWhere(
        (ref) => ref.target == null || identical(ref.target, this),
      );
      if (peers.isEmpty) _liveHandlesByDevice.remove(_deviceId.nativeKey);
    }
  }

  /// Disconnect batch settlement (called per handle by
  /// [finalizeDisconnectedHandles]): every in-flight transfer
  /// settles with a synthesized disconnected outcome (late real
  /// callbacks dropped idempotently); the tail sets the
  /// [_disconnected] flag. Handle / interface state machines are
  /// untouched: the reclamation duty (close / release) continues —
  /// orthogonal to the invalidated marker.
  ///
  /// Flag motivation: "new submits after disconnect classify via the
  /// backend's real error" fails on Windows — inside the acceptance
  /// window WinUSB still accepts new bulk submits → the IRP hangs →
  /// no cancel primitive settles it → the Future and the close /
  /// release orchestration hang together; macOS / Linux (submission
  /// side refuses with disconnect codes) have no such shape, and the
  /// flag is semantically neutral there (one hop earlier into the
  /// same completion-side settlement). Interface-level control
  /// transfers join the flag (the same acceptance window
  /// accepts control IRPs that never complete; plain Disconnected,
  /// matching the ledger settlement type); device-level operations
  /// carry no flag (Windows has no device-level control face;
  /// elsewhere the submit side refuses with real disconnect codes).
  void _finalizeByDisconnect() {
    // Kill active pipelines first (streams/sinks close with
    // Disconnected); the in-flight batch settlement follows — two
    // routes of the same shape, no conflict.
    for (final iface in List.of(_claims)) {
      iface._shutdownAllPipelines(
        UsbTransferDisconnectedException(
          'dusb: device disconnected — pipelines die with their transfers\' '
          'terminal type',
        ),
      );
    }
    for (final record in _registry.snapshotWhere((_) => true)) {
      _registry.settle(
        record.id,
        BackendTransferFailed(
          record.id,
          error: BackendTransferError.disconnected,
        ),
      );
      // The backend's in-flight table is drained in step with the
      // synthesized settlement (abandonTransfer): a submission
      // WinUSB accepted inside the disconnect acceptance window is
      // settled by neither a completion nor any cancel primitive —
      // without abandonment, the drain predicates (deferred
      // interface release / group teardown) stay hostage to that
      // IRP until the 60s forced-teardown gate. A late real
      // callback still reclaims as always (record absent →
      // dropped).
      record.backendInterface.abandonTransfer(record.id);
    }
    // Device-level operations in flight at the disconnect moment
    // settle first too — when the event handler runs, no further
    // callbacks for this device will arrive (the safety-cleanup
    // promise). First settled wins; late real completions / errors
    // are dropped (the same discipline as settled facts never being
    // rewritten).
    final pendingOps = List.of(_pendingDeviceOps.values);
    _pendingDeviceOps.clear();
    for (final done in pendingOps) {
      if (!done.isCompleted) {
        done.completeError(
          UsbDisconnectedException(
            'dusb: device disconnected — in-flight device-level operation settled first',
          ),
        );
      }
    }
    // The disconnect flag must be set last (after the in-flight set
    // is drained) — afterwards the submit family is refused and
    // close's `_cancelInFlight` wait face is always empty. The three
    // batch steps above are untouched (this method only appends).
    _disconnected = true;
  }

  // ----- Pending device-level operation ledger -----
  // Futures of device-level operations (ep0 control family / claim /
  // detach family / clearHalt) are wrapped and registered here: at
  // disconnect batch settlement they complete with a synthesized
  // UsbDisconnectedException. Previously this guarantee rested only
  // on the backend's two signal sources (real platforms: kernel
  // completion codes; fake: the _settleControls model) with no core
  // backstop — neither ordering nor "never hangs" had a structural
  // guarantee (nusb makes no such promise; this ledger delivers the
  // guarantee as a self-imposed strong clause). Scope deliberately
  // excludes reset / setConfiguration / release / close: each has
  // its own teardown state machine, not to be mixed with
  // disconnect-synthesized settlement.
  final Map<int, Completer<Object?>> _pendingDeviceOps = {};
  int _deviceOpSeq = 0;

  /// Wraps a device-level operation Future into the ledger (generic
  /// pass-through; first settled wins, late arrivals dropped).
  Future<T> _trackDeviceOp<T>(Future<T> op) {
    final done = Completer<Object?>();
    final id = _deviceOpSeq++;
    _pendingDeviceOps[id] = done;
    op.then(
      (v) {
        if (_pendingDeviceOps.remove(id) != null) done.complete(v);
      },
      onError: (Object e, StackTrace s) {
        if (_pendingDeviceOps.remove(id) != null) done.completeError(e, s);
      },
    );
    return done.future.then((v) => v as T);
  }

  void _guardOpen() {
    if (_closed) {
      throw StateError('dusb: handle is closed and no longer usable');
    }
  }
}

/// Death-cause classification for the interface death-state lattice.
/// Three values, **declaration order = ranking** (invalidated >
/// closed > released): under combined death states (reset then
/// close — genuinely reachable), [_Interface._deathCause] reports
/// the highest-ranked cause.
enum _InterfaceDeathCause {
  /// Died by handle reset / setConfiguration propagation (the
  /// interface dies with the handle's invalidated IO).
  invalidated,

  /// Died by handle close propagation.
  closed,

  /// Died by its own release.
  released,
}

/// The claimed-interface implementation: cached descriptor views +
/// the lifecycle state machine.
class _Interface implements UsbInterface {
  _Interface(this._owner, this._backend, this._altSettings) {
    _finalizer.attach(this, _backend, detach: this);
  }

  final _DeviceHandle _owner;
  final BackendInterfaceHandle _backend;
  final List<UsbInterfaceDescriptor> _altSettings;

  /// Released by itself (frozen from the first call — returning and
  /// returned follow one rule).
  bool _released = false;

  /// Died by owner close (cause-distinct: self release is idempotent;
  /// release after owner death is a device-level operation throwing
  /// StateError).
  bool _deadByOwner = false;

  /// Died by owner reset / setConfiguration propagation. Distinct
  /// from close propagation: under this cause release succeeds
  /// idempotently (no obstacle on the reclamation path), IO-class
  /// operations end asynchronously with
  /// `UsbHandleInvalidatedException`, and cached getters keep
  /// working (invalidated is IO, not snapshot data).
  bool _deadByInvalidation = false;

  /// Current alt setting. The device-side truth is unknown at claim
  /// time — start from 0 (nusb's default); written back after a
  /// successful `queryAltSetting()` / `setAltSetting()`.
  int _currentAlt = 0;

  /// Endpoint-in-hand registry: the set of addresses for which
  /// `endpoint()` ever succeeded — **sticky** for this interface
  /// object's lifetime, no clearing face (re-claiming the same
  /// number after release yields a new object with a zeroed
  /// registry). The data source of setAltSetting's in-use criterion:
  /// switching alts invalidates old endpoint descriptors — a
  /// surviving same-numbered endpoint would receive later submits
  /// **silently on the new alt's endpoint** (no error, wrong
  /// semantics), a vanished one only fails later with an ambiguous
  /// kernel error; endpoint-in-hand → Busy = fail fast (the Dart
  /// counterpart of nusb's "endpoint opened" bitmap — Dart has no
  /// deterministic destruction, weak-liveness criteria drift with
  /// GC, so "ever acquired" it is). Note: on the public API surface
  /// this criterion strictly envelopes the in-flight criterion
  /// (submission requires `endpoint()`); the in-flight check stays
  /// as defense in depth.
  final Set<int> _endpointsAcquired = {};

  /// Active-pipeline registry (endpoint address → pipeline set):
  /// registered at stream subscription / sink creation, deregistered
  /// at pipeline death. Three consumers: the pipeline-level
  /// exclusivity criterion (paused subscriptions and flushing sinks
  /// both count), the mixed-submission-face hint, and the teardown
  /// orchestration's kill traversal.
  final Map<int, Set<TransferPipeline>> _pipelines = {};

  void _attachPipeline(int endpointAddress, TransferPipeline pipeline) {
    _pipelines.putIfAbsent(endpointAddress, () => {}).add(pipeline);
  }

  void _detachPipeline(int endpointAddress, TransferPipeline pipeline) {
    _pipelines[endpointAddress]?.remove(pipeline);
  }

  bool _hasActivePipelines(int endpointAddress) =>
      (_pipelines[endpointAddress]?.isNotEmpty ?? false);

  /// Kills all active pipelines of one endpoint (external cancelAll
  /// teardown).
  void _shutdownPipelines(int endpointAddress, UsbTransferException cause) {
    final set = _pipelines[endpointAddress];
    if (set == null) return;
    for (final p in List.of(set)) {
      p.pipelineShutdown(cause);
    }
  }

  /// Kills every active pipeline of this interface (release / close /
  /// disconnect / reset·setConfiguration teardown; kill precedes the
  /// in-flight cancel — pipelines stop replenishing first, and
  /// pipelines with a zero in-flight window don't rely on
  /// transfer-settlement mechanics).
  void _shutdownAllPipelines(UsbTransferException cause) {
    for (final addr in _pipelines.keys.toList()) {
      _shutdownPipelines(addr, cause);
    }
  }

  /// Last-resort finalizer for a forgotten release: best-effort
  /// synchronous cleanup at GC time (backend interface release), no
  /// asynchronous part. Not guaranteed to run — never rely on it
  /// alone.
  static final Finalizer<BackendInterfaceHandle> _finalizer =
      Finalizer<BackendInterfaceHandle>((backend) {
        try {
          backend.release();
        } catch (_) {}
      });

  late final int _number = _backend.interfaceNumber;

  /// Derived death-cause view (**face one**): the single ranking
  /// point for messages / freeze semantics — the sole consumer of
  /// the [_freezeCause] message fork and the [_frozenSubmit] type
  /// fork. Ranking invalidated > closed > released (built into
  /// declaration order): combined states report invalidated.
  /// **Derived, not stored**: inside the mid-close window `_closed`
  /// is already visible while `_killByOwnerClose` hasn't run (the
  /// flag lands only after close's first await), so `_owner._closed`
  /// must be read live — storing a field at kill time was rejected
  /// precisely for this timing pitfall. Null = alive.
  ///
  /// Behavior matrix (conceptual — one row per death state ×
  /// operation face; the combined cell = invalidated + closed both
  /// lit (reset then close, genuinely reachable). Note the **two
  /// rankings diverge on the combined cell**: this face (messages /
  /// freeze) ranks invalidated first; the [_ownerDead] face (release
  /// / guards) ranks owner-death first — no single total-order
  /// enum satisfies both, hence two faces):
  ///
  /// | death \ face | release | submit family (stream subscriptions, pipeline submits) | guards (cached getters / endpoint / sink creation / control·alt synchronous prefaces) |
  /// |---|---|---|---|
  /// | invalidated | idempotent success (reclamation duty survives) | Invalidated completion-side settlement | no throw (invalidated is IO, not snapshot data); control·alt family ends asynchronously with HandleInvalidated |
  /// | closed (mid-close live-read window included) | StateError synchronously | Cancelled completion-side settlement | StateError synchronously |
  /// | released | idempotent success | Cancelled completion-side settlement | StateError synchronously |
  /// | invalidated+closed | StateError (via [_ownerDead]) | **Invalidated** (this face's ranking) | StateError (via [_ownerDead]) |
  ///
  /// Frozen streams newly subscribed in a death state close with the
  /// same transfer-error typing; their `setNumTransfers` always
  /// throws StateError (same rule as a genuinely dead pipeline).
  _InterfaceDeathCause? get _deathCause {
    if (_deadByInvalidation) return _InterfaceDeathCause.invalidated;
    if (_deadByOwner || _owner._closed) return _InterfaceDeathCause.closed;
    if (_released) return _InterfaceDeathCause.released;
    return null;
  }

  /// Owner-death merged predicate (**face two**): the single ranking
  /// point for the lifecycle throwing faces (release / guards) —
  /// owner death first, invalidated yields. Orthogonal to
  /// [_deathCause]'s ranking: on the combined cell release() throws
  /// StateError while the message reports invalidated. Reads
  /// `_owner._closed` live (the invariant `_deadByOwner ⇒
  /// _owner._closed` always holds — kill runs only inside the close
  /// orchestration, after `_closed` is set; making it explicit here
  /// means the mid-close semantics don't rest on orchestration facts
  /// alone).
  bool get _ownerDead => _deadByOwner || _owner._closed;

  /// The submit family's freeze criterion: any death-state cell lit
  /// (frozen from the first call; for the mid-close live-read timing
  /// see [_deathCause]).
  bool get _dead => _deathCause != null;

  /// Death-cause message (the message fork of [_deathCause] — the
  /// switch lives here, the ranking is the fork). Consumed only when
  /// dead; consulting it while alive is a coding bug, pinned by the
  /// throw.
  String get _freezeCause => switch (_deathCause) {
    _InterfaceDeathCause.invalidated =>
      'handle was reset/setConfiguration (IO invalidated)',
    _InterfaceDeathCause.closed => 'handle was closed',
    _InterfaceDeathCause.released => 'interface was released',
    null => throw StateError(
      'dusb: live interface has no freeze cause (_freezeCause is dead-state only)',
    ),
  };

  void _guardAlive() {
    // Invalidation propagation is not here: cached getters keep
    // working (invalidated is IO, not snapshot data); the IO-class
    // invalidated guard lives at each entry point as an asynchronous
    // HandleInvalidated — not a synchronous StateError.
    if (_ownerDead) {
      throw StateError(
        'dusb: handle is closed, interface $_number died with it and is no longer usable',
      );
    }
    if (_deathCause == _InterfaceDeathCause.released) {
      throw StateError(
        'dusb: interface $_number is released and no longer usable',
      );
    }
  }

  /// Death by owner close: the interface and its endpoints freeze
  /// with it.
  void _killByOwnerClose() {
    _finalizer.detach(this);
    _deadByOwner = true;
  }

  /// Death by owner reset / setConfiguration: the interface and its
  /// endpoints invalidate with the handle. The system-side interface
  /// object was destroyed by the re-enumeration — after this marker
  /// lands, backend interface primitives are never touched again
  /// (close's `_releaseBackend` stays safe: the backend cleaned up
  /// at invalidation, digested idempotently).
  void _killByInvalidation() {
    _finalizer.detach(this);
    _deadByInvalidation = true;
  }

  /// System-side interface release (close disposal step 3; release
  /// errors silent — the disconnect scenario).
  void _releaseBackend() {
    try {
      _backend.release();
    } catch (_) {}
  }

  @override
  int get interfaceNumber {
    _guardAlive();
    return _number;
  }

  @override
  UsbInterfaceDescriptor get descriptor {
    _guardAlive(); // cached getters die with the interface too
    for (final d in _altSettings) {
      if (d.alternateSetting == _currentAlt) return d;
    }
    throw StateError(
      'dusb: interface $_number has no descriptor for alternate setting $_currentAlt',
    );
  }

  @override
  List<UsbInterfaceDescriptor> get altSettings {
    _guardAlive();
    return _altSettings;
  }

  // ----- Alt setting and interface-level control -----

  @override
  Future<int> queryAltSetting() {
    _guardAlive();
    if (_deathCause == _InterfaceDeathCause.invalidated) {
      return _owner._invalidatedError<int>(
        'queryAltSetting(interface $_number)',
      );
    }
    return _owner
        ._trackDeviceOp(_backend.queryAltSetting())
        .then((alt) => _currentAlt = alt);
  }

  @override
  Future<void> setAltSetting(int alternateSetting) {
    _guardAlive();
    if (_deathCause == _InterfaceDeathCause.invalidated) {
      return _owner._invalidatedError<void>(
        'setAltSetting(interface $_number, $alternateSetting)',
      );
    }
    RangeError.checkValueInInterval(
      alternateSetting,
      0,
      0xff,
      'alternateSetting',
    );
    // Busy when in-flight transfers OR endpoints in hand are present
    // (an interface-level Future error; the public contract).
    // Endpoint-in-hand = `endpoint()` ever acquired on this
    // interface object (sticky — see [_endpointsAcquired]; cleared
    // by release + re-claim yielding a new object).
    final inFlight = _owner._registry.countForOwner(this);
    if (inFlight > 0 || _endpointsAcquired.isNotEmpty) {
      final reasons = [
        if (inFlight > 0) '$inFlight in-flight transfer(s)',
        if (_endpointsAcquired.isNotEmpty)
          'endpoints in hand (0x${_endpointsAcquired.map((a) => a.toRadixString(16)).join(', ')} — counted from the first endpoint() acquisition)',
      ];
      return Future<void>.error(
        UsbBusyException(
          'dusb: interface $_number busy: ${reasons.join('; ')} — switching '
          'alt setting invalidates old endpoint descriptors; wait for '
          'in-flight settlement or cancelAll first, and with endpoints in '
          'hand, release the interface and claim it again',
        ),
      );
    }
    return _owner._trackDeviceOp(_backend.setAltSetting(alternateSetting)).then(
      (_) {
        _currentAlt = alternateSetting;
      },
    );
  }

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    required Duration? timeout,
  }) {
    _guardAlive();
    if (_deathCause == _InterfaceDeathCause.invalidated) {
      return _owner._invalidatedError<Uint8List>(
        'controlTransferIn(interface $_number)',
      );
    }
    // Disconnect flag: inside the Windows
    // acceptance window WinUSB still accepts control IRPs that will
    // never complete — the bulk entries close the same window the
    // same way. Plain Disconnected (not the transfer-flavored
    // type): controls are ledger-tracked device-level operations here,
    // settled by the disconnect batch with exactly this type. Device-
    // level controls stay unflagged (Windows has no device-level face;
    // elsewhere the submit side refuses with real disconnect codes).
    if (_owner._disconnected) {
      return Future<Uint8List>.error(
        UsbDisconnectedException(
          'dusb: controlTransferIn(interface $_number) never reaches the '
          'system — device disconnected',
        ),
      );
    }
    _validateControlRequest(request, length: length);
    final immediate = _immediateControlTimeout(timeout);
    if (immediate != null) return Future<Uint8List>.error(immediate);
    return _owner._trackDeviceOp(
      _backend.controlTransferIn(request, length, timeout: timeout),
    );
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    required Duration? timeout,
  }) {
    _guardAlive();
    if (_deathCause == _InterfaceDeathCause.invalidated) {
      return _owner._invalidatedError<int>(
        'controlTransferOut(interface $_number)',
      );
    }
    // Disconnect flag — the OUT twin of controlTransferIn above.
    if (_owner._disconnected) {
      return Future<int>.error(
        UsbDisconnectedException(
          'dusb: controlTransferOut(interface $_number) never reaches the '
          'system — device disconnected',
        ),
      );
    }
    _validateControlRequest(request, data: data);
    final immediate = _immediateControlTimeout(timeout);
    if (immediate != null) return Future<int>.error(immediate);
    return _owner._trackDeviceOp(
      _backend.controlTransferOut(request, data: data, timeout: timeout),
    );
  }

  // ----- Interface release -----

  @override
  Future<void> release() {
    if (_ownerDead) {
      // Release after owner death is a device-level operation —
      // synchronous StateError; distinct from the self-release
      // idempotent exception below.
      throw StateError(
        'dusb: handle is closed, interface $_number died with it — release can no longer be called',
      );
    }
    if (_deathCause == _InterfaceDeathCause.invalidated) {
      // reset/setConfiguration propagation: no obstacle on the
      // reclamation path — idempotent success (the system-side
      // interface object died with the re-enumeration; nothing to
      // return).
      return Future<void>.value();
    }
    if (_deathCause == _InterfaceDeathCause.released) {
      return Future<void>.value(); // idempotent: no throw, completed Future
    }
    _released = true; // frozen from the first call: set synchronously
    return _release();
  }

  Future<void> _release() async {
    _finalizer.detach(this);
    _owner._claims.remove(this);
    // Cancel any outstanding transfers first and wait for settlement
    // (Cancelled; kill precedes the cancel orchestration); the
    // backend release happens after in-flight settlement.
    _shutdownAllPipelines(
      UsbTransferCancelledException(
        'dusb: interface $_number release teardown — pipelines die with '
        'their transfers\' terminal type',
      ),
    );
    await _owner._cancelInFlight((r) => identical(r.owner, this));
    _releaseBackend();
    // The completion point of "release returned → the interface may
    // be re-claimed": the backend release may be asynchronous
    // (Windows drain teardown / macOS control-plane helper Close —
    // under the interface-open exclusivity face, re-claiming must
    // wait for it) — await the interface-level nativeReleased
    // (Linux / fake: always-completed, zero-hop).
    await _backend.nativeReleased;
  }

  // ----- Endpoints (lightweight views) -----

  @override
  UsbEndpoint endpoint(int endpointAddress) {
    _guardAlive();
    // Argument domain: endpoint number 1–15 + optional 0x80
    // direction bit, all other bits zero.
    if ((endpointAddress & ~0x8f) != 0 || (endpointAddress & 0x0f) == 0) {
      throw ArgumentError.value(
        endpointAddress,
        'endpointAddress',
        'not a valid endpoint address (0x01–0x0F / 0x81–0x8F)',
      );
    }
    for (final e in descriptor.endpoints) {
      if (e.endpointAddress == endpointAddress) {
        // Endpoint-in-hand registration (see [_endpointsAcquired]).
        // No impact on the "lightweight view" promise: pure
        // core-layer bookkeeping, no system calls, no exclusive
        // resources.
        _endpointsAcquired.add(endpointAddress);
        return e.direction == UsbDirection.input
            ? _InEndpoint._(this, e)
            : _OutEndpoint._(this, e);
      }
    }
    // Miss: same number in the other direction only = direction
    // conflict (argument error); the number absent in both
    // directions = NotFound.
    final number = endpointAddress & 0x0f;
    final hasNumber = descriptor.endpoints.any(
      (e) => (e.endpointAddress & 0x0f) == number,
    );
    if (hasNumber) {
      throw ArgumentError.value(
        endpointAddress,
        'endpointAddress',
        'direction conflicts with the descriptor (endpoint $number exists in the other direction only)',
      );
    }
    throw UsbNotFoundException(
      'dusb: interface $_number has no endpoint '
      '0x${endpointAddress.toRadixString(16)} in the current alt setting',
    );
  }
}

/// The submit family's unified frozen settlement: nothing enters the
/// system, a simulated completion from the completion side (frozen
/// from the first call; "submit never throws synchronously" stays
/// absolute). Cause-distinct typing: close/release freezes settle
/// with Cancelled, reset/setConfiguration invalidation with
/// Invalidated.
Future<T> _frozenSubmit<T>(_Interface owner, String what) => Future<T>.error(
  owner._deathCause == _InterfaceDeathCause.invalidated
      ? UsbTransferInvalidatedException(
          'dusb: $what never reaches the system — ${owner._freezeCause}',
        )
      : UsbTransferCancelledException(
          'dusb: $what never reaches the system — ${owner._freezeCause}',
        ),
);

/// The submit family's unified disconnected settlement (covering the
/// public five entries + the pipeline three): nothing enters the
/// system, a Disconnected simulated completion (no FIFO slot, never
/// throws synchronously). Distinct from [_frozenSubmit] (the
/// interface death-state lattice): disconnect is not an interface
/// death state, the reclamation duty continues, the two cells are
/// orthogonal; call sites must check the death-state lattice first,
/// then the disconnect flag (persistent death wins).
Future<T> _disconnectedSubmit<T>(String what) => Future<T>.error(
  UsbTransferDisconnectedException(
    'dusb: $what never reaches the system — device disconnected',
  ),
);

/// Control-transfer argument domain (synchronous [ArgumentError] —
/// argument errors are not transfer outcomes; 8-byte SETUP bitfield
/// bounds). Shared by the device-level and interface-level faces.
void _validateControlRequest(
  UsbControlRequest request, {
  int? length,
  Uint8List? data,
}) {
  RangeError.checkValueInInterval(request.request, 0, 0xff, 'request.request');
  RangeError.checkValueInInterval(request.value, 0, 0xffff, 'request.value');
  RangeError.checkValueInInterval(request.index, 0, 0xffff, 'request.index');
  final wLength = length ?? data?.length ?? 0;
  if (wLength < 0 || wLength > 0xffff) {
    throw RangeError.range(wLength, 0, 0xffff, 'data-stage length');
  }
}

/// Control-class timeout extremes:
/// - null = no deadline (the only cancellation for an untimed
///   control transfer is close / release, at the cost of a
///   handle-level rebuild — stated in the public docs);
/// - `Duration.zero` = immediate timeout — the 0 ms timer fires
///   before anything else, the transfer never enters the system,
///   settling with [UsbControlTimeoutException] (device-level
///   family, no partialData semantics); returned for the caller to
///   fail the Future immediately;
/// - negative durations are not legal timeouts (synchronous
///   [ArgumentError]); null return = pass.
UsbControlTimeoutException? _immediateControlTimeout(Duration? timeout) {
  if (timeout == null) return null;
  if (timeout < Duration.zero) {
    throw ArgumentError.value(
      timeout,
      'timeout',
      'a negative duration is not a legal timeout',
    );
  }
  if (timeout == Duration.zero) {
    return const UsbControlTimeoutException(
      'dusb: control transfer timed out immediately (timeout: Duration.zero — '
      'the 0 ms timer fires before anything else)',
    );
  }
  return null;
}

/// The guard face shared by both endpoint implementations:
/// non-transfer members throw StateError synchronously when dead
/// (the endpoint dies with its interface); the submit family
/// (submit / read / write / submitZlp) is implemented in each
/// endpoint class (different method shapes).
base mixin _EndpointGuards {
  /// The owning interface.
  _Interface get _owner;

  /// The endpoint descriptor (the lightweight view's data source).
  UsbEndpointDescriptor get _descriptor;

  int get endpointAddress {
    _owner._guardAlive();
    return _descriptor.endpointAddress;
  }

  UsbEndpointType get endpointType {
    _owner._guardAlive();
    return _descriptor.type;
  }

  int get maxPacketSize {
    _owner._guardAlive();
    return _descriptor.maxPacketSize;
  }

  int get pending {
    _owner._guardAlive();
    return _owner._owner._registry.countFor(
      _owner,
      _descriptor.endpointAddress,
    );
  }

  Future<void> cancelAll() {
    // Non-transfer use: StateError when dead; alive = pipeline kill
    // + snapshot cancel orchestration (active streams close with
    // Cancelled, sink dones error and queues drop — same shape as
    // release/close teardown; kill precedes the cancel: stop
    // replenishing first, then cancel; the snapshot semantics and
    // return-after-full-settlement hold as before).
    _owner._guardAlive();
    _owner._shutdownPipelines(
      _descriptor.endpointAddress,
      UsbTransferCancelledException(
        'dusb: endpoint-level cancelAll hit active pipelines — pipelines '
        'die with their transfers\' terminal type',
      ),
    );
    return _owner._owner._cancelInFlight(
      (r) =>
          identical(r.owner, _owner) &&
          r.endpointAddress == _descriptor.endpointAddress,
    );
  }

  Future<void> clearHalt() {
    // Non-transfer use: StateError when dead; "prefer nothing in
    // flight" is advisory — the library does not enforce it. IO
    // class: the invalidated state takes the asynchronous
    // HandleInvalidated channel.
    _owner._guardAlive();
    if (_owner._deathCause == _InterfaceDeathCause.invalidated) {
      return _owner._owner._invalidatedError<void>(
        'clearHalt(endpoint 0x${_descriptor.endpointAddress.toRadixString(16)})',
      );
    }
    // The backend primitive has an async signature (macOS rides the
    // control-plane helper; other backends wrap synchronous FFI) —
    // errors surface as Future errors.
    return _owner._owner._trackDeviceOp(
      _owner._backend.clearHalt(_descriptor.endpointAddress),
    );
  }

  UsbBuffer allocateBuffer(int length) {
    _owner._guardAlive(); // synchronous member: StateError when dead
    // Convenience forward (the canonical entry is on the handle —
    // the pool lives with the handle, this entry dies with the
    // interface).
    return _owner._owner._pool.allocate(length);
  }

  /// Lease pre-submission misuse criterion (cross-handle / dead /
  /// in-flight; insufficient capacity belongs to each submit's
  /// length check). Null = pass; non-null = the simulated
  /// completion-side rejection exception (nothing enters the system,
  /// no FIFO slot, buffer state unchanged). Forged objects (non-pool
  /// implementations) are treated as cross-handle misuse.
  UsbInvalidTransferException? _leaseMisuse(UsbBuffer buffer) {
    if (buffer is! PooledBuffer ||
        !identical(buffer.pool, _owner._owner._pool)) {
      return const UsbInvalidTransferException(
        'dusb: submit buffer does not belong to this handle\'s pool '
        '(cross-handle use, or not a pool object) — buffers belong to the '
        'whole UsbDeviceHandle; cross-handle use is rejected by simulated '
        'completion',
      );
    }
    if (!buffer.isReady) {
      return const UsbInvalidTransferException(
        'dusb: submit buffer is not in the ready state (released, or a '
        'previous transfer still in flight — resubmitting must wait for '
        'its Future to settle) — rejected by simulated completion, buffer '
        'state unchanged',
      );
    }
    return null;
  }

  // ----- Transfer core shared parts + interrupt exclusivity -----

  /// Convenience-layer timeout extremes and direction domain:
  /// - negative durations: synchronous ArgumentError;
  /// - `Duration.zero`: immediate timeout — nothing enters the
  ///   system and no cancel action fires, so the exclusivity
  ///   criterion is not triggered (no blast radius, no exclusivity
  ///   precondition);
  /// - null return = pass (null = untimed, no timeout action on any
  ///   endpoint type).
  UsbTimeoutException? _immediateTransferTimeout(Duration? timeout) {
    if (timeout == null) return null;
    if (timeout < Duration.zero) {
      throw ArgumentError.value(
        timeout,
        'timeout',
        'a negative duration is not a legal timeout',
      );
    }
    if (timeout == Duration.zero) {
      return const UsbTimeoutException(
        'dusb: transfer timed out immediately (timeout: Duration.zero — '
        'the 0 ms timer fires before anything else)',
      );
    }
    return null;
  }

  /// Interrupt exclusivity applicability: **only** interrupt
  /// endpoints on backends declaring the exclusivity capability
  /// (macOS — the kernel TO variant is ineffective for interrupt)
  /// with a finite timeout. Bulk / `timeout: null` / other platforms
  /// never apply (per-transfer timeout carriers, fully coexisting
  /// with pipelines).
  bool _timedExclusiveApplies(Duration? timeout) =>
      timeout != null &&
      _descriptor.type == UsbEndpointType.interrupt &&
      _owner._owner._backendHandle.interruptTimedExclusive;

  /// The completion-side exclusivity rejection (a simulated
  /// completion, nothing enters the system, no FIFO slot). Both
  /// directions share the neutral message shape naming the mutual
  /// exclusion cause; programs discriminate on the type — distinct
  /// from the argument-error type (opposite remedies, distinct
  /// types).
  UsbEndpointExclusiveException _exclusiveRejection(
    String what,
    String detail,
  ) => UsbEndpointExclusiveException(
    'dusb: $what never reaches the system — timed convenience calls on '
    'macOS interrupt endpoints are mutually exclusive with concurrent '
    'transfers: $detail (a timing conflict — retrying after the in-flight '
    'settlement succeeds)',
  );

  /// Direction-one criterion (pipeline-level — criterion granularity
  /// aligned with the blast radius): an active pipeline (a live
  /// stream subscription, paused included / an unclosed sink,
  /// flushing included) or **any** in-flight transfer (not just
  /// timed ones — the zero-in-flight window doesn't open either, to
  /// keep an endpoint-level cancel from killing innocent pre-existing
  /// pipelines/transfers) — either present means refusal.
  bool _interruptTimedBlocked() =>
      _owner._owner._registry.countFor(_owner, _descriptor.endpointAddress) >
          0 ||
      _owner._hasActivePipelines(_descriptor.endpointAddress);

  /// Mixed-submission-face hint: with an active sink on the same
  /// endpoint, bare submissions (submit / write / submitZlp) have no
  /// guaranteed on-wire order against sink-enqueued data — a one-time
  /// Debug stderr hint. Prefer one submission face per endpoint; OUT
  /// side only (streams are IN, no internal queuing-delay face).
  void _hintIfMixedSubmissionFace() {
    if (_owner._hasActivePipelines(_descriptor.endpointAddress)) {
      hintMixedSubmissionFace();
    }
  }

  // ----- Pipeline collaboration face (consumed by stream_sink.dart) -----

  void pipelineAttach(TransferPipeline pipeline) =>
      _owner._attachPipeline(_descriptor.endpointAddress, pipeline);

  void pipelineDetach(TransferPipeline pipeline) =>
      _owner._detachPipeline(_descriptor.endpointAddress, pipeline);

  bool get pipelineTimedExclusiveHeld => _timedExclusiveHeld();

  Future<void> pipelineCancel(TransferPipeline pipeline) =>
      _owner._owner._cancelInFlight((r) => identical(r.pipeline, pipeline));

  /// Direction-two criterion: a timed-exclusivity placeholder is
  /// held (a timed convenience call in flight on this endpoint) —
  /// submit-family arrivals during it are all refused.
  bool _timedExclusiveHeld() => _owner._owner._registry.hasTimedExclusive(
    _owner,
    _descriptor.endpointAddress,
  );

  /// The exclusivity guard (unified entry for both directions):
  /// returns the rejection exception or null (pass). [exclusive] =
  /// [_timedExclusiveApplies] (timed convenience calls take the
  /// direction-one criterion; untimed submissions and the submit
  /// family pass false — direction-two check only).
  UsbEndpointExclusiveException? _exclusiveGuard(
    String what, {
    required bool exclusive,
  }) {
    if (exclusive) {
      // Direction one (pipeline-level) — passing takes the
      // placeholder in this transfer's registry record (the
      // caller's registry.add lands in the same synchronous
      // section).
      if (_interruptTimedBlocked()) {
        return _exclusiveRejection(
          what,
          'the endpoint had in-flight transfers or active pipelines at call time',
        );
      }
    } else if (_timedExclusiveHeld()) {
      // Direction two — the same refusal for submissions arriving
      // during a timed convenience call's flight.
      return _exclusiveRejection(what, 'a timed convenience call is in flight');
    }
    return null;
  }

  /// Convenience-layer timeout timer assembly (the per-transfer
  /// implementation):
  /// - Windows / Linux / fake paths = the timer triggers a
  ///   library-side single-transfer cancel (first-fired types; the
  ///   cancelled completion category + timerFired flag combine for
  ///   typing);
  /// - macOS bulk path = the kernel TO variant carries the timeout
  ///   (already passed to the backend with the submission); this
  ///   timer is a redundant backstop: a cancelTransfer no-op causes
  ///   no misfire, whichever of the two fires first settles;
  /// - macOS interrupt path (the exclusivity case) = the TO variant
  ///   is ineffective and **endpoint-level cancellation is the only
  ///   carrier** — exclusivity guarantees this endpoint's in-flight
  ///   set is exactly this transfer, so AbortPipe has no misfire
  ///   face; typing combines as on Windows/Linux.
  void _armTimeoutTimer(TransferRecord record, Duration timeout) {
    if (record.completer.isCompleted) return; // completion came first
    record.timeoutTimer = Timer(timeout, () {
      // First fired types the outcome (both triggers are serial
      // events on the owning isolate): the timer callback landing
      // before the user's cancel → a timeout cancel; the user's
      // cancel already first (snapshot already userCancelled) → this
      // timer is late and does not steal the typing (the cancel
      // primitive still fires — a no-op on a settled transfer).
      if (!record.userCancelled) record.timerFired = true;
      try {
        if (record.timedExclusive) {
          record.backendInterface.cancelEndpoint(record.endpointAddress);
        } else {
          record.backendInterface.cancelTransfer(record.id);
        }
      } catch (_) {}
      // Zombie backstop: the cancel primitive's real callback is
      // the regular settlement vehicle (it can still carry
      // partialData — worth waiting for when it can arrive), but
      // an IRP the driver holds inside the disconnect acceptance
      // window never completes and no cancel primitive settles it
      // — the timeout promise must not depend on kernel
      // cooperation. After the grace window the synthesized
      // settlement takes over (first to arrive wins: callback
      // first → the record is already out of the table → this
      // side yields), and the backend record is abandoned in step
      // (drain predicates unblocked).
      Timer(_timeoutSettleGrace, () {
        final won = _owner._owner._registry.settleIfPending(
          record.id,
          BackendTransferFailed(
            record.id,
            error: BackendTransferError.cancelled,
          ),
        );
        if (won) record.backendInterface.abandonTransfer(record.id);
      });
    });
  }

  /// Grace window for the timeout backstop: headroom for the real
  /// callback (possibly carrying partialData) to arrive after the
  /// cancel primitive fires. On the normal path the callback lands
  /// within microseconds to milliseconds and the record leaves the
  /// table, so the grace timer finds nothing to settle; only an
  /// absent callback (the zombie shape) is closed out by it — no
  /// hot-path cost. 250ms: far wider than routine TP_IO delivery
  /// latency (overloaded-machine margin included); an absolute
  /// additive bound — whatever the timeout value, settlement lands
  /// by timeout + 250ms (a zombie IRP would otherwise leave the
  /// Future unsettled forever).
  static const Duration _timeoutSettleGrace = Duration(milliseconds: 250);

  /// The shared submit-core tail (IN/OUT `_submitCore` converged
  /// token-for-token; the two wings keep their staging heads and
  /// signatures): register → backend submit (isIn branch —
  /// synchronous section, staging in place before submission) →
  /// completion reconciliation. Three invariants, one home:
  /// - submit never throws synchronously: a contract-breaking
  ///   synchronous throw from the backend is immediately backstopped
  ///   with a simulated other completion (the `catch (_)` also
  ///   swallows Errors — violation shapes are unenumerable);
  /// - acceptance takes a FIFO slot: an acceptance signal of false
  ///   (the submission syscall failed; the completion callback will
  ///   still arrive asynchronously) takes no slot — the completion
  ///   settles immediately, not held back by a queue head; the
  ///   contract-violation backstop likewise takes no slot (no
  ///   callback to wait for);
  /// - completion callbacks bind to [TransferRegistry.deliver] (late
  ///   / duplicate completions silently dropped — the single
  ///   reconciliation point shared by the reorder face and the
  ///   synthesized-settlement paths).
  /// [internalSlot] = the default channel's pooled staging (pool
  /// internal slot borrowing; settled back at the transfer_registry's
  /// single settlement point, no early-return face); null = the
  /// lease channel (staging yields to the slot pointer, the slot
  /// returns to the pool elsewhere) or the zero-length dummy calloc
  /// (ZLP — zero lengths deliberately stay out of the pool, freed at
  /// settle).
  TransferRecord _dispatchStaged({
    required Pointer<Uint8> staging,
    required InternalStagingSlot? internalSlot,
    required PooledBuffer? buffer,
    required int length,
    required bool isIn,
    Duration? timeout,
    bool timedExclusive = false,
    TransferPipeline? pipeline,
  }) {
    final registry = _owner._owner._registry;
    final record = TransferRecord(
      id: allocateTransferId(),
      owner: _owner,
      endpointAddress: _descriptor.endpointAddress,
      isIn: isIn,
      staging: staging,
      length: length,
      buffer: buffer,
      internalSlot: internalSlot,
      timedExclusive: timedExclusive,
      pipeline: pipeline,
    );
    record.backendInterface = _owner._backend;
    registry.add(record);
    var accepted = false;
    try {
      accepted = isIn
          ? _owner._backend.submitIn(
              transferId: record.id,
              endpointAddress: _descriptor.endpointAddress,
              endpointType: _descriptor.type,
              buffer: record.staging,
              length: length,
              timeout: timeout,
              onCompleted: (completion) =>
                  registry.deliver(record.id, completion),
            )
          : _owner._backend.submitOut(
              transferId: record.id,
              endpointAddress: _descriptor.endpointAddress,
              endpointType: _descriptor.type,
              buffer: record.staging,
              length: length,
              timeout: timeout,
              onCompleted: (completion) =>
                  registry.deliver(record.id, completion),
            );
    } catch (_) {
      // Contract-breaking synchronous throw: backstop immediately
      // with a simulated other completion (no FIFO slot — the
      // submission never succeeded; no completion callback to wait
      // for).
      registry.settle(
        record.id,
        BackendTransferFailed(record.id, error: BackendTransferError.other),
      );
      return record;
    }
    // Acceptance takes a FIFO slot: a false acceptance signal (the
    // submission syscall failed; the completion callback will still
    // arrive asynchronously) takes no slot — the completion settles
    // immediately when it arrives, not held back by a queue head.
    if (accepted) registry.fifoEnqueue(record);
    return record;
  }
}

/// The IN endpoint implementation (lightweight view + transfer face
/// + stream assembly).
final class _InEndpoint extends UsbInEndpoint
    with _EndpointGuards
    implements InEndpointPipelineHost {
  _InEndpoint._(this._owner, this._descriptor);

  @override
  final _Interface _owner;
  @override
  final UsbEndpointDescriptor _descriptor;

  @override
  Future<UsbTransferInResult> submit(int length, {UsbBuffer? buffer}) {
    if (_owner._dead) return _frozenSubmit(_owner, 'submit');
    if (_owner._owner._disconnected) return _disconnectedSubmit('submit');
    PooledBuffer? lease;
    if (buffer != null) {
      final misuse = _leaseMisuse(buffer);
      if (misuse != null) {
        hintInvalidTransferParam();
        return Future<UsbTransferInResult>.error(misuse);
      }
      lease = buffer as PooledBuffer; // _leaseMisuse proved pool membership
      if (length > lease.capacity) {
        // Insufficient capacity (one of the misuse quartet).
        hintInvalidTransferParam();
        return Future<UsbTransferInResult>.error(
          UsbInvalidTransferException(
            'dusb: IN submit length $length exceeds buffer capacity '
            '${lease.capacity}',
          ),
        );
      }
    }
    // Argument-domain completion-side rejection: zero-length IN has
    // nothing to receive, non-multiple of maxPacketSize — simulated
    // completion, nothing enters the system, no FIFO slot.
    if (length <= 0 || length % _descriptor.maxPacketSize != 0) {
      hintInvalidTransferParam();
      return Future<UsbTransferInResult>.error(
        const UsbInvalidTransferException(
          'dusb: IN submit length must be a positive integer multiple of '
          'maxPacketSize (simulated completion, nothing enters the system)',
        ),
      );
    }
    // Direction two: submissions on an endpoint with a held
    // timed-exclusivity placeholder are refused alike.
    final rejected = _exclusiveGuard('submit', exclusive: false);
    if (rejected != null) return Future<UsbTransferInResult>.error(rejected);
    lease?.markInFlight();
    return _submitCore(length, timeout: null, buffer: lease).completer.future
        .then<UsbTransferInResult>((v) => v as UsbTransferInResult);
  }

  @override
  Future<Uint8List> read(int length, {Duration? timeout}) {
    if (_owner._dead) return _frozenSubmit(_owner, 'read');
    if (_owner._owner._disconnected) return _disconnectedSubmit('read');
    final immediate = _immediateTransferTimeout(timeout);
    if (immediate != null) return Future<Uint8List>.error(immediate);
    if (length <= 0 || length % _descriptor.maxPacketSize != 0) {
      hintInvalidTransferParam();
      return Future<Uint8List>.error(
        const UsbInvalidTransferException(
          'dusb: read length must be a positive integer multiple of '
          'maxPacketSize (same domain as submit)',
        ),
      );
    }
    // Interrupt exclusivity: the criterion check and the placeholder
    // (= this transfer's registration) complete **atomically within
    // the synchronous section** (no await / event-loop turn between
    // check and placeholder — concurrent double-timed calls must not
    // both pass).
    final exclusive = _timedExclusiveApplies(timeout);
    final rejected = _exclusiveGuard('read', exclusive: exclusive);
    if (rejected != null) return Future<Uint8List>.error(rejected);
    // Per-transfer timeout: bulk = kernel TO carrier + timer
    // backstop; the interrupt exclusivity path does not pass the
    // timeout to the backend (the TO variant is ineffective for
    // interrupt) — a pure library timer + endpoint-level cancel
    // carries it.
    final record = _submitCore(
      length,
      timeout: exclusive ? null : timeout,
      timedExclusive: exclusive,
    );
    if (timeout != null) _armTimeoutTimer(record, timeout);
    return record.completer.future.then<Uint8List>(
      (v) => (v as UsbTransferInResult).data,
    );
  }

  /// IN core submission: staging head + the [_dispatchStaged] tail
  /// (registration / submission / reconciliation and the three
  /// invariants live there). [buffer] = the lease channel (the OS
  /// writes straight into pool memory; staging yields to the slot
  /// pointer, not freed); null = the default channel — pool internal
  /// slot borrowing. [timedExclusive] and [pipeline] as on the OUT
  /// side.
  TransferRecord _submitCore(
    int length, {
    Duration? timeout,
    bool timedExclusive = false,
    PooledBuffer? buffer,
    TransferPipeline? pipeline,
  }) {
    final InternalStagingSlot? internalSlot;
    final Pointer<Uint8> staging;
    if (buffer != null) {
      internalSlot = null;
      staging = buffer.slotPointer;
    } else {
      internalSlot = _owner._owner._pool.borrowStaging(length);
      staging = internalSlot.pointer;
    }
    return _dispatchStaged(
      staging: staging,
      internalSlot: internalSlot,
      buffer: buffer,
      length: length,
      isIn: true,
      timeout: timeout,
      timedExclusive: timedExclusive,
      pipeline: pipeline,
    );
  }

  @override
  UsbStream stream({
    int? transferSize,
    int numTransfers = 2,
    bool splitOnShortPacket = false,
  }) {
    if (_owner._dead) {
      // A newly subscribed stream belongs to the submit family: the
      // subscription closes with a Cancelled error (a frozen stream
      // in UsbStream shape — setNumTransfers always StateError, same
      // rule as a genuinely dead pipeline).
      return makeFrozenUsbStream(
        Stream.fromFuture(
          _frozenSubmit<Uint8List>(_owner, 'stream subscription'),
        ),
      );
    }
    // Argument domain (synchronous ArgumentError — the precondition
    // for "pipeline-internal submission parameters are always
    // legal"): transferSize default = min(mps×16, 64 KiB) (a
    // deterministic value regressions and goldens may rely on).
    final size =
        transferSize ??
        (_descriptor.maxPacketSize * 16 < 64 * 1024
            ? _descriptor.maxPacketSize * 16
            : 64 * 1024);
    if (numTransfers < 1) {
      throw ArgumentError.value(
        numTransfers,
        'numTransfers',
        'pipeline depth must be positive (depth is the caller\'s responsibility; the library keeps at least 1)',
      );
    }
    if (size < 1 || size % _descriptor.maxPacketSize != 0) {
      throw ArgumentError.value(
        transferSize,
        'transferSize',
        'must be a positive integer multiple of maxPacketSize '
            '(${_descriptor.maxPacketSize}; same domain as submit)',
      );
    }
    return makeEndpointStream(
      this,
      transferSize: size,
      numTransfers: numTransfers,
      splitOnShortPacket: splitOnShortPacket,
    );
  }

  @override
  Future<UsbTransferInResult> pipelineSubmitIn(
    int length,
    TransferPipeline pipeline,
  ) {
    // Freezing / disconnect / exclusivity refusals are transparent
    // to the pipeline (errors from the completion side — the stream
    // closes with them); the argument domain was checked at the
    // endpoint entry, always legal.
    if (_owner._dead) {
      return _frozenSubmit<UsbTransferInResult>(
        _owner,
        'stream internal submit',
      );
    }
    // Disconnect flag on the pipeline track: the stream()/sink()
    // creation face doesn't block; the submission itself freezes
    // here, the same shape as Linux/macOS's natural form.
    if (_owner._owner._disconnected) {
      return _disconnectedSubmit<UsbTransferInResult>('stream internal submit');
    }
    final rejected = _exclusiveGuard(
      'stream internal submit',
      exclusive: false,
    );
    if (rejected != null) {
      return Future<UsbTransferInResult>.error(rejected);
    }
    return _submitCore(length, pipeline: pipeline).completer.future
        .then<UsbTransferInResult>((v) => v as UsbTransferInResult);
  }
}

/// The OUT endpoint implementation — guards inherited from
/// [_EndpointGuards].
final class _OutEndpoint extends UsbOutEndpoint
    with _EndpointGuards
    implements OutEndpointPipelineHost {
  _OutEndpoint._(this._owner, this._descriptor);

  @override
  final _Interface _owner;
  @override
  final UsbEndpointDescriptor _descriptor;

  @override
  Future<int> submit(Uint8List data, {UsbBuffer? buffer, int? length}) {
    if (_owner._dead) return _frozenSubmit(_owner, 'submit');
    if (_owner._owner._disconnected) return _disconnectedSubmit('submit');
    PooledBuffer? lease;
    if (buffer != null) {
      final misuse = _leaseMisuse(buffer);
      if (misuse != null) {
        hintInvalidTransferParam();
        return Future<int>.error(misuse);
      }
      lease = buffer as PooledBuffer; // _leaseMisuse proved pool membership
    } else if (length != null) {
      // length without a buffer = misuse (the explicit length is a
      // lease-channel-only parameter).
      hintInvalidTransferParam();
      return Future<int>.error(
        const UsbInvalidTransferException(
          'dusb: submit without a buffer must not pass length (the '
          'explicit length is a lease-channel-only parameter)',
        ),
      );
    }

    // Sent-length determination (explicit length first; identical
    // zero-copy / copy-in paths; [copyIntoLease] marks the copy-in
    // path — the copy happens in this synchronous section).
    final int sendLength;
    var copyIntoLease = false;
    if (lease != null) {
      final isIdentical = identical(data, lease.currentView);
      if (length != null) {
        if (length == 0) {
          // Zero-length OUT refusal (both directions, both channels).
          hintInvalidTransferParam();
          return Future<int>.error(_zeroLengthOutRejection());
        }
        // Explicit upper bound: capacity on the identical path /
        // data.length on the copy-in path; physical fit (≤ capacity)
        // required either way.
        final upper = isIdentical ? lease.capacity : data.length;
        if (length > upper || length > lease.capacity) {
          hintInvalidTransferParam();
          return Future<int>.error(
            UsbInvalidTransferException(
              'dusb: explicit length $length over the upper bound '
              '(identical path = capacity ${lease.capacity}; copy-in path '
              '= data.length ${data.length})',
            ),
          );
        }
        if (isIdentical && length > lease.viewLength) {
          // Identical explicit submission beyond the current view
          // length — bytes outside the view are stale data; a
          // one-time Debug hint (the un-guardable "frame + stale
          // tail" risk face).
          hintStaleTail();
        }
        sendLength = length;
        copyIntoLease = !isIdentical;
      } else if (isIdentical) {
        // Zero copy: sent straight from pool memory, sent length =
        // the current view length (the default).
        sendLength = lease.viewLength;
        if (sendLength == 0) {
          hintInvalidTransferParam();
          return Future<int>.error(_zeroLengthOutRejection());
        }
      } else {
        if (data.isEmpty) {
          hintInvalidTransferParam();
          return Future<int>.error(_zeroLengthOutRejection());
        }
        if (data.length > lease.capacity) {
          // Insufficient capacity (one of the misuse quartet).
          hintInvalidTransferParam();
          return Future<int>.error(
            UsbInvalidTransferException(
              'dusb: OUT data of ${data.length} bytes exceeds buffer '
              'capacity ${lease.capacity}',
            ),
          );
        }
        sendLength = data.length;
        copyIntoLease = true;
      }
    } else {
      if (data.isEmpty) {
        // Zero-length OUT refusal: ZLP intent goes to submitZlp.
        hintInvalidTransferParam();
        return Future<int>.error(_zeroLengthOutRejection());
      }
      sendLength = data.length;
    }
    // Direction two: submissions on an endpoint with a held
    // timed-exclusivity placeholder are refused alike.
    final rejected = _exclusiveGuard('submit', exclusive: false);
    if (rejected != null) return Future<int>.error(rejected);
    _hintIfMixedSubmissionFace(); // mixed-face hint (active sink present)
    if (copyIntoLease) {
      // Copy-in path: reuses the allocation, saves staging but not
      // this copy — usually a zero-copy posture slip; a one-time
      // Debug hint.
      lease!.copyIn(data, sendLength);
      hintNonIdenticalCopy();
    }
    lease?.markInFlight();
    return _submitCore(
      data,
      sendLength: sendLength,
      buffer: lease,
    ).completer.future.then<int>((v) => v as int);
  }

  /// The zero-length OUT completion-side rejection message (shared
  /// by both channels).
  static UsbInvalidTransferException _zeroLengthOutRejection() =>
      const UsbInvalidTransferException(
        'dusb: zero-length OUT is rejected with UsbInvalidTransferException '
        '— express ZLP intent explicitly via submitZlp / the sink\'s '
        'terminateWithZeroLengthPacket',
      );

  @override
  Future<void> submitZlp() {
    if (_owner._dead) return _frozenSubmit(_owner, 'submitZlp');
    if (_owner._owner._disconnected) return _disconnectedSubmit('submitZlp');
    // ZLP is bulk-only (a bulk termination semantic; the interrupt
    // zero-length mechanism is out of spec).
    if (_descriptor.type != UsbEndpointType.bulk) {
      hintInvalidTransferParam();
      return Future<void>.error(
        const UsbInvalidTransferException(
          'dusb: submitZlp is bulk-only (ZLP is a bulk termination '
          'semantic)',
        ),
      );
    }
    // A zero-length bulk OUT submission (backend contract: submitOut
    // length 0 is the ZLP; macOS rides the async submission — the
    // red line against a synchronous zero-length write never
    // reaching the bus). Bulk endpoints have no exclusivity face;
    // no direction-two check.
    _hintIfMixedSubmissionFace(); // mixed-face hint (active sink present)
    return _submitCore(
      Uint8List(0),
      sendLength: 0,
    ).completer.future.then<void>((_) {});
  }

  @override
  Future<int> write(Uint8List data, {Duration? timeout}) {
    if (_owner._dead) return _frozenSubmit(_owner, 'write');
    if (_owner._owner._disconnected) return _disconnectedSubmit('write');
    final immediate = _immediateTransferTimeout(timeout);
    if (immediate != null) return Future<int>.error(immediate);
    if (data.isEmpty) {
      hintInvalidTransferParam();
      return Future<int>.error(_zeroLengthOutRejection());
    }
    // Interrupt exclusivity — criterion check + placeholder atomic
    // in the synchronous section, as the IN side's read.
    final exclusive = _timedExclusiveApplies(timeout);
    final rejected = _exclusiveGuard('write', exclusive: exclusive);
    if (rejected != null) return Future<int>.error(rejected);
    _hintIfMixedSubmissionFace(); // mixed-face hint (active sink present)
    final record = _submitCore(
      data,
      sendLength: data.length,
      timeout: exclusive ? null : timeout,
      timedExclusive: exclusive,
    );
    if (timeout != null) _armTimeoutTimer(record, timeout);
    return record.completer.future.then<int>((v) => v as int);
  }

  /// OUT core submission ([sendLength] = 0 is the ZLP — staging uses
  /// a 1-byte dummy buffer to keep the pointer non-null; zero
  /// lengths deliberately stay out of the pool): staging head + the
  /// [_dispatchStaged] tail. Copy timing = the submission call's
  /// synchronous section; [buffer] = the lease channel (identical
  /// sends straight from pool memory / the copy-in path already
  /// copied in submit's synchronous section — no further copy here,
  /// staging yields to the slot pointer, not freed). [timedExclusive]
  /// and [pipeline] as their records document.
  TransferRecord _submitCore(
    Uint8List data, {
    required int sendLength,
    Duration? timeout,
    bool timedExclusive = false,
    PooledBuffer? buffer,
    TransferPipeline? pipeline,
  }) {
    final InternalStagingSlot? internalSlot;
    final Pointer<Uint8> staging;
    if (buffer != null) {
      internalSlot = null;
      staging = buffer.slotPointer;
    } else if (sendLength == 0) {
      internalSlot = null;
      staging = ffi.calloc<Uint8>(
        1,
      ); // ZLP dummy buffer (zero lengths stay out of the pool)
    } else {
      internalSlot = _owner._owner._pool.borrowStaging(sendLength);
      staging = internalSlot.pointer;
    }
    if (buffer == null && sendLength > 0) {
      staging.asTypedList(sendLength).setAll(0, data);
    }
    return _dispatchStaged(
      staging: staging,
      internalSlot: internalSlot,
      buffer: buffer,
      length: sendLength,
      isIn: false,
      timeout: timeout,
      timedExclusive: timedExclusive,
      pipeline: pipeline,
    );
  }

  @override
  UsbStreamSink sink({
    int? bufferSize,
    bool terminateWithZeroLengthPacket = false,
  }) {
    // sink **creation** is not in the submit family (only "live
    // sink enqueues" are), so dead-state creation follows the
    // non-transfer use: synchronous StateError.
    _owner._guardAlive();
    // Argument domain (synchronous ArgumentError): bufferSize
    // default null = no batching.
    if (bufferSize != null && bufferSize < 1) {
      throw ArgumentError.value(
        bufferSize,
        'bufferSize',
        'batching upper bound must be positive (null = no batching)',
      );
    }
    return makeEndpointSink(
      this,
      bufferSize: bufferSize,
      terminateWithZeroLengthPacket: terminateWithZeroLengthPacket,
      zlpAllowed: _descriptor.type == UsbEndpointType.bulk,
    );
  }

  @override
  Future<int> pipelineSubmitOut(Uint8List data, TransferPipeline pipeline) {
    // Freezing / disconnect / exclusivity refusals are transparent
    // to the pipeline (the sink's done reports them); empty data
    // never reaches here (add's argument domain was checked at the
    // assembly layer).
    if (_owner._dead) {
      return _frozenSubmit<int>(_owner, 'sink internal submit');
    }
    // Disconnect flag: as pipelineSubmitIn — the creation face
    // doesn't block, the submission itself freezes.
    if (_owner._owner._disconnected) {
      return _disconnectedSubmit<int>('sink internal submit');
    }
    final rejected = _exclusiveGuard('sink internal submit', exclusive: false);
    if (rejected != null) return Future<int>.error(rejected);
    return _submitCore(
      data,
      sendLength: data.length,
      pipeline: pipeline,
    ).completer.future.then<int>((v) => v as int);
  }

  @override
  Future<void> pipelineSubmitZlp(TransferPipeline pipeline) {
    // The sink-close terminateWithZeroLengthPacket carrier (the
    // bulk-endpoint restriction was checked via the assembly
    // layer's zlpAllowed — interrupt paths never reach here);
    // disconnect-flag guard as pipelineSubmitOut (the close-flush
    // ZLP stays out of the hang window).
    if (_owner._dead) {
      return _frozenSubmit<void>(_owner, 'sink closing ZLP');
    }
    if (_owner._owner._disconnected) {
      return _disconnectedSubmit<void>('sink closing ZLP');
    }
    return _submitCore(
      Uint8List(0),
      sendLength: 0,
      pipeline: pipeline,
    ).completer.future.then<void>((_) {});
  }
}
