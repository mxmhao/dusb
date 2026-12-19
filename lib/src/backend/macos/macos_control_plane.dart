/// macOS control plane: helper isolates that execute control-plane FFI
/// (open / claim / reset / setConfiguration / alt family / clearHalt /
/// kernel-driver no-ops / teardown) off the owning isolate.
///
/// IOKit legacy COM control calls have no native async variants, and some
/// steps can hang in the kernel unboundedly (user client creation on a
/// mounted-storage interface). Run synchronously they would freeze the
/// owning isolate entirely; in helper form only the helper hangs and the
/// owning event loop stays alive.
///
/// Model: request-response over one FIFO port queue per lane, each backed
/// by a dedicated helper isolate. [MacOsControlHost] hosts two kinds: a
/// per-device shard keyed by registry entry ID (`BackendDeviceId.nativeKey`)
/// so a kernel-level hang blocks only that device's queue (a wedged helper
/// can never be reclaimed — sharding the hang surface to one device is the
/// reachable optimum), and an enumeration lane for the probe pair
/// ([ControlProbeArrived] / [ControlProbeLeft]) so listDevices / watch are
/// never blocked by any device's control hang. Raw vtable addresses and
/// service handles cross isolates as ints (shared address space); replies
/// return via SendPort to the owning event loop.
///
/// Lifecycle: in-flight counting per queue — retain per call, release per
/// reply or failure, quench at zero (the helper exits on its stop message),
/// respawn on next touch. A shard at zero is evicted from the host's table
/// so hotplug churn cannot grow it without bound; eviction happens only
/// fully idle, so same-device concurrency always lands on one shard —
/// callers re-resolve the channel per call, never caching it. The helper
/// body is a plain Dart message loop (no CFRunLoop, no unbounded blocking
/// FFI parking); each FFI sequence runs on the helper thread.
///
/// Ordering: same-id arrival/departure probes share the enumeration-lane
/// queue — delivering left directly from the pump would let D(k) overtake
/// an in-flight C(k) under helper congestion (phantom-attached tail state).
/// Within a shard requests execute in call order and teardown enqueues the
/// same way, so `nativeReleased` completing means teardown landed and the
/// device is reopenable; cross-device ordering was never a contract.
/// Device-level control operations in flight when close starts end
/// synthetically with Cancelled (first-settler wins). reset /
/// setConfiguration take effect system-side at helper FFI return, before
/// the reply arrives — the send side raises an invalidation-in-flight flag
/// and operations arriving in that window are rejected with
/// `UsbHandleInvalidatedException`.
///
/// Not moved: transfer submission (quick-return, completion via the pump),
/// ep0 control transfers (already async), `AbortPipeZero` / `AbortPipe`
/// (synchronous retirement), `GetConfigurationDescriptorPtr` (cached read,
/// no IO), listDevices (pure registry reads). [ControlGetConfiguration]
/// routes to the target device's shard — its user client creation carries
/// that device's hang surface and must not block watch / list.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../backend.dart';
import '../../exceptions.dart';
import '../control_plane_engine.dart';
import 'iokit_c.dart';
import 'macos_probe.dart';
import 'macos_registry.dart';

// ---------------------------------------------------------------------------
// Pure data carriers (naturally cross-isolate).
// ---------------------------------------------------------------------------

/// Pipe table snapshot (read by the helper after claim / alt switch,
/// assembled owning-side).
final class MacPipeSnapshot {
  const MacPipeSnapshot({
    required this.endpointAddress,
    required this.pipeRef,
    required this.transferType,
  });

  /// Endpoint address (with direction bit) — key of the owning-side pipe table.
  final int endpointAddress;

  final int pipeRef;

  final int transferType;
}

/// Control-plane call (owning → helper; pure data). Raw addresses (vtable
/// instances / service handles) travel as ints — see the library doc.
sealed class MacOsControlCall {
  const MacOsControlCall();
}

/// Open chain: user client creation (NoResources retried with a real
/// sleep) + `USBDeviceOpen` (lazy exclusive) + device event source.
final class ControlOpen extends MacOsControlCall {
  const ControlOpen({required this.service});

  /// Device service handle; the +1 belongs to the owning caller and is
  /// released on reply arrival — the helper uses it without owning it.
  final int service;
}

/// Claim chain: interface service match + interface 700 user client +
/// interface event source (wired before `USBInterfaceOpen`) + open + pipes.
final class ControlClaim extends MacOsControlCall {
  const ControlClaim({required this.deviceRaw, required this.interfaceNumber});

  final int deviceRaw;
  final int interfaceNumber;
}

/// Reset (`USBDeviceReEnumerate(0)`) + lazy exclusive reopen.
final class ControlReset extends MacOsControlCall {
  const ControlReset({required this.deviceRaw, required this.openedExclusive});

  final int deviceRaw;

  /// Exclusive state when issued (lazy-reopen input; upgrades travel back
  /// with the reply).
  final bool openedExclusive;
}

/// setConfiguration + lazy exclusive reopen.
final class ControlSetConfiguration extends MacOsControlCall {
  const ControlSetConfiguration({
    required this.deviceRaw,
    required this.openedExclusive,
    required this.configurationValue,
  });

  final int deviceRaw;
  final bool openedExclusive;
  final int configurationValue;
}

/// Query the interface's current alt setting (`GetAlternateSetting`).
final class ControlQueryAlt extends MacOsControlCall {
  const ControlQueryAlt({
    required this.interfaceRaw,
    required this.interfaceNumber,
  });

  final int interfaceRaw;
  final int interfaceNumber;
}

/// Switch alt setting (`SetAlternateInterface`) + pipe table rebuild (the
/// kernel reassigns the pipe set after the interface re-negotiates).
final class ControlSetAlt extends MacOsControlCall {
  const ControlSetAlt({
    required this.interfaceRaw,
    required this.interfaceNumber,
    required this.alternateSetting,
  });

  final int interfaceRaw;
  final int interfaceNumber;
  final int alternateSetting;
}

/// Clear an endpoint STALL (`ClearPipeStallBothEnds`; pipeRef resolved
/// from the owning-side pipe table).
final class ControlClearHalt extends MacOsControlCall {
  const ControlClearHalt({
    required this.interfaceRaw,
    required this.pipeRef,
    required this.endpointAddress,
  });

  final int interfaceRaw;
  final int pipeRef;

  /// Human-readable only (exception messages); resolution happened
  /// owning-side.
  final int endpointAddress;
}

/// Detach kernel driver (no per-interface detach on macOS — no-op, kept
/// in-queue for uniform ordering).
final class ControlDetachKernelDriver extends MacOsControlCall {
  const ControlDetachKernelDriver({required this.interfaceNumber});

  final int interfaceNumber;
}

/// Reattach kernel driver (no-op, same as above).
final class ControlAttachKernelDriver extends MacOsControlCall {
  const ControlAttachKernelDriver({required this.interfaceNumber});

  final int interfaceNumber;
}

/// Interface teardown (`USBInterfaceClose` + `Release`; errors ignored —
/// Close on an already-removed device can safely fail). Own-side
/// bookkeeping comes first; the FFI half is enqueued fire-and-forget (the
/// seam keeps release's synchronous signature).
final class ControlReleaseInterface extends MacOsControlCall {
  const ControlReleaseInterface({required this.interfaceRaw});

  final int interfaceRaw;
}

/// Device teardown (`USBDeviceClose` if exclusive + `Release`; errors
/// ignored as above). Own-side bookkeeping in dispose comes first; the
/// reply's arrival completes `nativeReleased` (async on macOS).
final class ControlDisposeDevice extends MacOsControlCall {
  const ControlDisposeDevice({
    required this.deviceRaw,
    required this.openedExclusive,
  });

  final int deviceRaw;
  final bool openedExclusive;
}

/// Hotplug arrival-side probe: the full `probeUsbDevice` sequence (the
/// same implementation listDevices uses, only the execution site moved)
/// runs on the helper. The service handle +1 is handed off by the pump and
/// released in a single finally (failure included). A null return skips
/// that one entry silently.
final class ControlProbeArrived extends MacOsControlCall {
  const ControlProbeArrived({required this.service});

  final int service;
}

/// Hotplug departure-side key read: registry entry ID + best-effort
/// `locationID` (a terminated entry does not guarantee its properties; an
/// unreadable portChain yields an empty list).
///
/// **Sharing the queue with [ControlProbeArrived] preserves same-id event
/// order**: if left were delivered directly from the pump, helper
/// congestion (a head-of-line open hanging at the kernel level) would let
/// the departure overtake the in-flight arrival — the normalization state
/// machine would see D(k) before C(k) and end phantom-attached. Cost: the
/// departure's portChain lags one helper round-trip.
final class ControlProbeLeft extends MacOsControlCall {
  const ControlProbeLeft({required this.service});

  final int service;
}

/// Active config of an unopened device: user client creation +
/// `GetConfiguration` (kernel-cached read) plus a guess fallback, all on
/// the helper (no ep0 IO, no pipes). Service +1 to the owning caller (as
/// with [ControlOpen]: the helper only uses it).
final class ControlGetConfiguration extends MacOsControlCall {
  const ControlGetConfiguration({required this.service});

  final int service;
}

/// Control-plane result (helper → owning; pure data — exception objects
/// cross isolates by copy; UsbException fields are all String/int).
sealed class MacOsControlResult {
  const MacOsControlResult();
}

/// [ControlOpen] succeeded.
final class ControlOpened extends MacOsControlResult {
  const ControlOpened({
    required this.deviceRaw,
    required this.eventSourceAddress,
    required this.openedExclusive,
  });

  final int deviceRaw;

  /// Device async event source (CFRunLoopSourceRef); +1 to the owning
  /// handle — pump attach / teardown stay owning-side.
  final int eventSourceAddress;

  /// Whether `USBDeviceOpen` succeeded (lazy exclusivity: failure still
  /// allows the read-only path).
  final bool openedExclusive;
}

/// [ControlClaim] succeeded.
final class ControlClaimed extends MacOsControlResult {
  const ControlClaimed({
    required this.interfaceRaw,
    required this.eventSourceAddress,
    required this.pipes,
  });

  final int interfaceRaw;

  /// Interface async event source (+1 to the owning handle; created before
  /// `USBInterfaceOpen`; pump attach stays owning-side).
  final int eventSourceAddress;

  final List<MacPipeSnapshot> pipes;
}

/// [ControlReset] / [ControlSetConfiguration] succeeded (carries the
/// exclusive state after the lazy reopen).
final class ControlExclusiveDone extends MacOsControlResult {
  const ControlExclusiveDone({required this.openedExclusive});

  final bool openedExclusive;
}

/// [ControlQueryAlt] succeeded.
final class ControlAltValue extends MacOsControlResult {
  const ControlAltValue({required this.alternateSetting});

  final int alternateSetting;
}

/// [ControlSetAlt] succeeded (carries the rebuilt pipe table).
final class ControlAltApplied extends MacOsControlResult {
  const ControlAltApplied({required this.pipes});

  final List<MacPipeSnapshot> pipes;
}

/// Void-family success (clearHalt / detach·attach / teardowns).
final class ControlVoidDone extends MacOsControlResult {
  const ControlVoidDone();
}

/// [ControlProbeArrived] result (info = null → skip that one entry
/// silently: mandatory fields missing or the entry already dead).
final class ControlProbed extends MacOsControlResult {
  const ControlProbed(this.info);

  /// Enumeration view at arrival (pure data, naturally cross-isolate).
  final BackendDeviceInfo? info;
}

/// [ControlProbeLeft] result (nativeKey = null → skip silently: the
/// registry entry ID read failed; portChain is best-effort, empty when
/// unreadable).
final class ControlProbedLeft extends MacOsControlResult {
  const ControlProbedLeft({required this.nativeKey, required this.portChain});

  /// Native stable key of the departing device (registry entry ID).
  final int? nativeKey;

  /// Port chain of the departing device (best-effort on a terminated entry).
  final List<int> portChain;
}

/// [ControlGetConfiguration] result. `0` = unconfigured / fallback
/// unavailable (an abnormal device's 0 is indistinguishable from a genuine
/// unconfigured state).
final class ControlConfigurationValue extends MacOsControlResult {
  const ControlConfigurationValue({required this.configurationValue});

  final int configurationValue;
}

/// Failure (error mapping already happened helper-side — the mapping
/// functions are pure logic, not repeated owning-side).
final class ControlFailed extends MacOsControlResult {
  const ControlFailed({
    required this.error,
    this.exclusiveUpgraded = false,
    this.notExecuted = false,
  });

  /// The mapped exception (UsbException family — StateError never leaks).
  final UsbException error;

  /// The lazy exclusive reopen succeeded (when the main operation then
  /// fails, the exclusive state must still travel back so the owning side
  /// can bump `_openedExclusive`).
  final bool exclusiveUpgraded;

  /// The request was terminated **before reaching the helper** (channel
  /// torn down / spawn failed while queued-but-unsent): the helper-side
  /// finally never runs, so a caller that handed off native resources (a
  /// service handle) must reap them itself. False for an already-sent
  /// request terminated early by dispose — the helper FIFO still executes
  /// it before the stop instruction, so the caller must not release
  /// twice.
  final bool notExecuted;
}

// ---------------------------------------------------------------------------
// Error mapping (pure functions; message texts intentionally unchanged).
// ---------------------------------------------------------------------------

/// Maps open-chain user client creation failure: NotPermitted and
/// Unsupported both map to PermissionDenied (real failures report
/// 0xE00002C7 = Unsupported under the NotPermitted name).
UsbException mapOpenCreateFailure(int kr) {
  switch (kr) {
    case kIOReturnNotPermitted:
    case kIOReturnUnsupported:
      return UsbPermissionDeniedException(
        'dusb: the macOS security model denies access to this device '
        '(IOReturn 0x${(kr & 0xffffffff).toRadixString(16)}) — the device '
        'is exclusively held by a kernel driver (storage / HID class '
        'drivers and the like); an ordinary user-space process has no user '
        'client privilege (driverless device, or the '
        'com.apple.vm.device-access entitlement, required)',
        osErrorCode: kr,
      );
    case kIOReturnNoDevice:
      return UsbDisconnectedException(
        'dusb: device disconnected at open time',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: IOCreatePlugInInterfaceForService failed '
        '(IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Maps `USBDeviceOpen` failure: NoDevice = genuine disconnect (other
/// codes take the lazy-exclusive degradation, not surfaced here).
UsbException mapDeviceOpenFailure(int kr) => UsbDisconnectedException(
  'dusb: device disconnected at open time (kIOReturnNoDevice)',
  osErrorCode: kr,
);

/// Device async event source creation failure (fail fast: without a
/// source there is no run loop carrier for control-transfer completions
/// and they would hang silently forever).
UsbException mapDeviceSourceCreateFailure(int kr) => UsbUnknownException(
  'dusb: device async event source creation failed '
  '(IOReturn 0x${kr.toRadixString(16)}) — the control-transfer completion '
  'channel is unavailable; open failed',
  osErrorCode: kr,
);

/// Claim-chain interface service missing (an unconfigured device exposes
/// no interface plane — also maps to NotFound).
UsbException claimInterfaceNotFound(
  int interfaceNumber,
) => UsbNotFoundException(
  'dusb: no interface $interfaceNumber on the device (unconfigured, or the interface number is nonexistent)',
);

/// Maps interface user client creation failure.
UsbException mapInterfaceCreateFailure(int kr) => UsbUnknownException(
  'dusb: interface user client creation failed (IOReturn 0x${kr.toRadixString(16)})',
  osErrorCode: kr,
);

/// Interface async event source creation failure (fail fast — same
/// rationale as the device-level variant).
UsbException mapInterfaceSourceCreateFailure(int kr, int interfaceNumber) =>
    UsbUnknownException(
      'dusb: interface $interfaceNumber async event source creation failed '
      '(IOReturn 0x${kr.toRadixString(16)}) — the completion channel is '
      'unavailable; claim failed',
      osErrorCode: kr,
    );

/// Maps `USBInterfaceOpen` failure (ExclusiveAccess → Busy — system-level
/// contention).
UsbException mapClaimOpenFailure(int kr, int interfaceNumber) {
  switch (kr) {
    case kIOReturnExclusiveAccess:
      return UsbBusyException(
        'dusb: interface $interfaceNumber is already taken (held by another '
        'process / a kernel driver — kIOReturnExclusiveAccess)',
        osErrorCode: kr,
      );
    case kIOReturnNoDevice:
      return UsbDisconnectedException(
        'dusb: device disconnected while claiming interface $interfaceNumber',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: USBInterfaceOpen($interfaceNumber) failed '
        '(IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Maps lazy exclusive reopen failure: ExclusiveAccess → Busy
/// (system-level precondition violation, any process counts), NoDevice /
/// NotOpen → disconnected.
UsbException mapExclusiveReopenFailure(int kr, String what) {
  switch (kr) {
    case kIOReturnExclusiveAccess:
      return UsbBusyException(
        'dusb: $what requires an exclusive open — the device is held by '
        'another process / a kernel driver (kIOReturnExclusiveAccess)',
        osErrorCode: kr,
      );
    case kIOReturnNoDevice:
    case kIOReturnNotOpen:
      return UsbDisconnectedException(
        'device disconnected during the exclusive reopen before $what',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: exclusive reopen before $what failed (IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Maps `SetConfiguration` failure.
UsbException mapSetConfigurationFailure(int kr, int configurationValue) {
  switch (kr) {
    case kIOReturnNoDevice:
    case kIOReturnNotOpen:
      return UsbDisconnectedException(
        'dusb: device disconnected during setConfiguration($configurationValue)',
        osErrorCode: kr,
      );
    case kIOReturnNotFound:
      // Configuration value does not exist.
      return UsbNotFoundException(
        'dusb: the device has no configuration $configurationValue',
        osErrorCode: kr,
      );
    case kIOReturnExclusiveAccess:
      return UsbBusyException(
        'dusb: setConfiguration precondition violated — the device is '
        'exclusively opened by someone else, or an interface is claimed '
        '(kIOReturnExclusiveAccess)',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: SetConfiguration($configurationValue) failed '
        '(IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Maps `USBDeviceReEnumerate` failure.
UsbException mapResetFailure(int kr) {
  switch (kr) {
    case kIOReturnNoDevice:
    case kIOReturnNotOpen:
      return UsbDisconnectedException(
        'dusb: device disconnected during reset',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: USBDeviceReEnumerate failed (IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Maps `GetAlternateSetting` failure.
UsbException mapQueryAltFailure(int kr, int interfaceNumber) {
  switch (kr) {
    case kIOReturnNoDevice:
    case kIOReturnNotOpen:
      return UsbDisconnectedException(
        'dusb: device disconnected while querying interface $interfaceNumber alt setting',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: GetAlternateSetting($interfaceNumber) failed '
        '(IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Maps `SetAlternateInterface` failure.
UsbException mapSetAltFailure(
  int kr,
  int interfaceNumber,
  int alternateSetting,
) {
  switch (kr) {
    case kIOReturnNoDevice:
    case kIOReturnNotOpen:
      return UsbDisconnectedException(
        'dusb: device disconnected while switching interface $interfaceNumber '
        'to alt setting $alternateSetting',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: SetAlternateInterface($interfaceNumber, $alternateSetting) '
        'failed (IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Maps `ClearPipeStallBothEnds` failure.
UsbException mapClearHaltFailure(int kr, int endpointAddress) {
  switch (kr) {
    case kIOReturnNoDevice:
    case kIOReturnNotOpen:
      return UsbDisconnectedException(
        'dusb: device disconnected while clearing the STALL of endpoint '
        '0x${endpointAddress.toRadixString(16)}',
        osErrorCode: kr,
      );
    default:
      return UsbUnknownException(
        'dusb: ClearPipeStallBothEnds(0x${endpointAddress.toRadixString(16)})'
        ' failed (IOReturn 0x${kr.toRadixString(16)})',
        osErrorCode: kr,
      );
  }
}

/// Guess fallback: returns bConfigurationValue (offset 5) when exactly one
/// valid configuration descriptor is readable and an interface nub exists
/// (an unconfigured device has no interface plane); anything else is null.
int? guessActiveConfiguration(
  List<Uint8List> configBlobs,
  bool hasInterfaceNub,
) {
  if (!hasInterfaceNub) return null;
  var validCount = 0;
  int? value;
  for (final blob in configBlobs) {
    if (blob.length < 9 || blob[0] < 9 || blob[1] != 2) continue;
    // wTotalLength consistency gate: shorter than bLength or longer
    // than the buffer rejects the blob.
    final totalLen = blob[2] | (blob[3] << 8);
    if (totalLen < blob[0] || totalLen > blob.length) continue;
    validCount++;
    value = blob[5];
  }
  if (validCount != 1) return null;
  return value;
}

// ---------------------------------------------------------------------------
// Executors (run inside the helper isolate; rollback and error mapping
// travel with them).
// ---------------------------------------------------------------------------

/// Executes one control-plane call (inside the helper; all exceptions are
/// caught and mapped to [ControlFailed] — a single request never breaks
/// the helper loop).
MacOsControlResult executeControlCall(MacOsControlCall call) {
  try {
    return switch (call) {
      ControlOpen(:final service) => _executeOpen(service),
      ControlClaim(:final deviceRaw, :final interfaceNumber) => _executeClaim(
        deviceRaw,
        interfaceNumber,
      ),
      ControlReset(:final deviceRaw, :final openedExclusive) => _executeReset(
        deviceRaw,
        openedExclusive,
      ),
      ControlSetConfiguration(
        :final deviceRaw,
        :final openedExclusive,
        :final configurationValue,
      ) =>
        _executeSetConfiguration(
          deviceRaw,
          openedExclusive,
          configurationValue,
        ),
      ControlQueryAlt(:final interfaceRaw, :final interfaceNumber) =>
        _executeQueryAlt(interfaceRaw, interfaceNumber),
      ControlSetAlt(
        :final interfaceRaw,
        :final interfaceNumber,
        :final alternateSetting,
      ) =>
        _executeSetAlt(interfaceRaw, interfaceNumber, alternateSetting),
      ControlClearHalt(
        :final interfaceRaw,
        :final pipeRef,
        :final endpointAddress,
      ) =>
        _executeClearHalt(interfaceRaw, pipeRef, endpointAddress),
      ControlDetachKernelDriver() => const ControlVoidDone(),
      ControlAttachKernelDriver() => const ControlVoidDone(),
      ControlReleaseInterface(:final interfaceRaw) => _executeReleaseInterface(
        interfaceRaw,
      ),
      ControlDisposeDevice(:final deviceRaw, :final openedExclusive) =>
        _executeDisposeDevice(deviceRaw, openedExclusive),
      ControlProbeArrived(:final service) => _executeProbeArrived(service),
      ControlProbeLeft(:final service) => _executeProbeLeft(service),
      ControlGetConfiguration(:final service) => _executeGetConfiguration(
        service,
      ),
    };
  } on UsbException catch (e) {
    return ControlFailed(error: e);
  } catch (e) {
    // FFI argument-level catastrophe (not constructible on real hardware):
    // collapse to Unknown instead of sending an arbitrary exception object
    // across isolates.
    return ControlFailed(
      error: UsbUnknownException(
        'dusb: control-plane helper execution failed: $e',
      ),
    );
  }
}

/// `IOCreatePlugInInterfaceForService` → `QueryInterface(650)` → plugin
/// Release. Transient NoResources is retried ×5 with a real 1ms sleep on
/// the helper thread (the owning isolate never freezes).
UsbDevice650 _createDeviceInterface(int service) {
  final pluginOut = calloc<Pointer<Pointer<NativeType>>>();
  final score = calloc<Int32>();
  try {
    var kr = kIOReturnSuccess;
    for (var attempt = 0; attempt < 5; attempt++) {
      kr = createPlugInInterfaceForService(
        service,
        kIOUsbDeviceUserClientTypeId,
        kIOCFPlugInInterfaceId,
        pluginOut,
        score,
      );
      if (kr != kIOReturnNoResources) break;
      // Transient NoResources (just inserted, enumeration incomplete) — retry.
      sleepMillis(1);
    }
    if (kr != kIOReturnSuccess) throw mapOpenCreateFailure(kr);
    final plugin = CFPlugIn.fromRaw(pluginOut.value);
    try {
      final raw = plugin.queryInterface(kIOUsbDeviceInterfaceId650);
      return UsbDevice650.fromRaw(raw);
    } finally {
      plugin.release(); // Interface swapped out; release the plugin now.
    }
  } finally {
    calloc.free(pluginOut);
    calloc.free(score);
  }
}

/// Open chain FFI half: user client creation + `USBDeviceOpen` (lazy
/// exclusive) + device event source. Any step failing rolls back fully
/// (Close + Release / Release).
MacOsControlResult _executeOpen(int service) {
  final device = _createDeviceInterface(service);
  // Lazy exclusivity: an Open failure does not block the read-only path
  // (descriptors / strings); NoDevice is a genuine disconnect.
  final kr = device.usbDeviceOpen();
  if (kr == kIOReturnNoDevice) {
    device.release();
    throw mapDeviceOpenFailure(kr);
  }
  final openedExclusive = kr == kIOReturnSuccess;
  // Device event source: creation failure fails the open (fail fast —
  // without a source async control transfers hang silently) with a full
  // rollback.
  final sourcePtr = calloc<Pointer<Void>>();
  try {
    final skr = device.createDeviceAsyncEventSource(sourcePtr);
    if (skr != kIOReturnSuccess || sourcePtr.value == nullptr) {
      if (openedExclusive) device.usbDeviceClose();
      device.release();
      throw mapDeviceSourceCreateFailure(skr);
    }
    return ControlOpened(
      deviceRaw: device.rawAddress,
      eventSourceAddress: sourcePtr.value.address,
      openedExclusive: openedExclusive,
    );
  } finally {
    calloc.free(sourcePtr);
  }
}

/// CreateInterfaceIterator + `bInterfaceNumber` property match. Returns
/// the matched service (its +1 handed off to the caller) or null.
int? _findInterfaceService(UsbDevice650 device, int interfaceNumber) {
  final iter = device.createInterfaceIterator();
  try {
    int? matched;
    int service;
    while (matched == null && (service = iteratorNext(iter)) != 0) {
      try {
        final number = readRegistryProperties(service)['bInterfaceNumber'];
        if (number is int && number == interfaceNumber) {
          matched = service;
        }
      } finally {
        if (matched == null) objectRelease(service);
      }
    }
    return matched;
  } finally {
    objectRelease(iter);
  }
}

/// Interface user client assembly: `IOCreatePlugInInterfaceForService`
/// (kIOUSBInterfaceUserClientTypeID) → `QueryInterface(700)` → plugin
/// Release. REFIID is passed by value; a pointer is rejected with
/// MIG_BAD_ARGUMENTS.
UsbInterface700 _createInterfaceInterface(int service) {
  final pluginOut = calloc<Pointer<Pointer<NativeType>>>();
  final score = calloc<Int32>();
  try {
    final kr = createPlugInInterfaceForService(
      service,
      kIOUsbInterfaceUserClientTypeId,
      kIOCFPlugInInterfaceId,
      pluginOut,
      score,
    );
    if (kr != kIOReturnSuccess || pluginOut.value == nullptr) {
      throw mapInterfaceCreateFailure(kr);
    }
    final plugin = CFPlugIn.fromRaw(pluginOut.value);
    try {
      return UsbInterface700.fromRaw(
        plugin.queryInterface(kIOUsbInterfaceInterfaceId700),
      );
    } finally {
      plugin.release(); // Interface swapped out; release the plugin.
    }
  } finally {
    calloc.free(pluginOut);
    calloc.free(score);
  }
}

/// Pipe table read: GetNumEndpoints + GetPipeProperties per pipe. Pipes
/// that fail are skipped silently — an unmapped endpoint then fails
/// explicitly at submit time instead of hanging.
List<MacPipeSnapshot> _readPipes(UsbInterface700 interface) {
  final (krNum, count) = interface.getNumEndpoints();
  if (krNum != kIOReturnSuccess) return const [];
  final out = <MacPipeSnapshot>[];
  for (var pipeRef = 1; pipeRef <= count; pipeRef++) {
    final (kr, props) = interface.getPipeProperties(pipeRef);
    if (kr == kIOReturnSuccess) {
      out.add(
        MacPipeSnapshot(
          endpointAddress: props.endpointAddress,
          pipeRef: pipeRef,
          transferType: props.transferType,
        ),
      );
    }
  }
  return out;
}

/// Claim chain FFI half. The event source is wired before
/// `USBInterfaceOpen` so pre-open failures need no "already opened, roll
/// back Close" branch; an exception after a successful open rolls back
/// fully (Close + source release + Release).
MacOsControlResult _executeClaim(int deviceRaw, int interfaceNumber) {
  final device = UsbDevice650.fromRaw(Pointer.fromAddress(deviceRaw));
  final service = _findInterfaceService(device, interfaceNumber);
  if (service == null) throw claimInterfaceNotFound(interfaceNumber);
  try {
    final interface = _createInterfaceInterface(service);
    final int sourceAddress;
    try {
      final sourcePtr = calloc<Pointer<Void>>();
      try {
        final kr = interface.createInterfaceAsyncEventSource(sourcePtr);
        if (kr != kIOReturnSuccess || sourcePtr.value == nullptr) {
          throw mapInterfaceSourceCreateFailure(kr, interfaceNumber);
        }
        sourceAddress = sourcePtr.value.address;
      } finally {
        calloc.free(sourcePtr);
      }
    } on Object {
      interface.release(); // Not opened yet — Release only.
      rethrow;
    }
    final kr = interface.usbInterfaceOpen();
    if (kr != kIOReturnSuccess) {
      // Open failed: tear down the source + Release. The +1 belongs to
      // its creator and the helper never attaches the pump, so a direct
      // CFRelease suffices.
      cfRelease(Pointer<Void>.fromAddress(sourceAddress));
      interface.release();
      throw mapClaimOpenFailure(kr, interfaceNumber);
    }
    try {
      return ControlClaimed(
        interfaceRaw: interface.rawAddress,
        eventSourceAddress: sourceAddress,
        pipes: _readPipes(interface),
      );
    } on Object {
      // Unexpected exception in the assembly section (an FFI extreme not
      // constructible on real hardware): open already succeeded, so roll
      // back fully — Close + source release + Release.
      interface.usbInterfaceClose();
      cfRelease(Pointer<Void>.fromAddress(sourceAddress));
      interface.release();
      rethrow;
    }
  } finally {
    objectRelease(service);
  }
}

/// Reset FFI half + lazy exclusive reopen. The failure surface still
/// carries exclusive-upgrade info (reopen succeeded but the main operation
/// failed — the owning side must still bump `_openedExclusive`).
MacOsControlResult _executeReset(int deviceRaw, bool openedExclusive) {
  final device = UsbDevice650.fromRaw(Pointer.fromAddress(deviceRaw));
  var exclusive = openedExclusive;
  if (!exclusive) {
    final kr = device.usbDeviceOpen();
    if (kr != kIOReturnSuccess) {
      return ControlFailed(
        error: mapExclusiveReopenFailure(kr, 'reset'),
        exclusiveUpgraded: false,
      );
    }
    exclusive = true;
  }
  final kr = device.reEnumerate();
  if (kr == kIOReturnSuccess) {
    return ControlExclusiveDone(openedExclusive: exclusive);
  }
  return ControlFailed(
    error: mapResetFailure(kr),
    exclusiveUpgraded: exclusive != openedExclusive,
  );
}

/// setConfiguration FFI half + lazy exclusive reopen. The "this handle
/// already claimed → Busy" precondition lives owning-side (library
/// state); other holders are caught by the completion-code mapping here.
MacOsControlResult _executeSetConfiguration(
  int deviceRaw,
  bool openedExclusive,
  int configurationValue,
) {
  final device = UsbDevice650.fromRaw(Pointer.fromAddress(deviceRaw));
  var exclusive = openedExclusive;
  if (!exclusive) {
    final kr = device.usbDeviceOpen();
    if (kr != kIOReturnSuccess) {
      return ControlFailed(
        error: mapExclusiveReopenFailure(
          kr,
          'setConfiguration($configurationValue)',
        ),
        exclusiveUpgraded: false,
      );
    }
    exclusive = true;
  }
  final kr = device.setConfiguration(configurationValue);
  if (kr == kIOReturnSuccess) {
    return ControlExclusiveDone(openedExclusive: exclusive);
  }
  return ControlFailed(
    error: mapSetConfigurationFailure(kr, configurationValue),
    exclusiveUpgraded: exclusive != openedExclusive,
  );
}

MacOsControlResult _executeQueryAlt(int interfaceRaw, int interfaceNumber) {
  final interface = UsbInterface700.fromRaw(Pointer.fromAddress(interfaceRaw));
  final (kr, alt) = interface.getAlternateSetting();
  if (kr == kIOReturnSuccess) return ControlAltValue(alternateSetting: alt);
  throw mapQueryAltFailure(kr, interfaceNumber);
}

MacOsControlResult _executeSetAlt(
  int interfaceRaw,
  int interfaceNumber,
  int alternateSetting,
) {
  final interface = UsbInterface700.fromRaw(Pointer.fromAddress(interfaceRaw));
  final kr = interface.setAlternateInterface(alternateSetting);
  if (kr == kIOReturnSuccess) {
    // The kernel reassigns the pipe set after re-negotiation — rebuild
    // the pipe table (in-flight transfers were already stopped before this
    // operation by the core's Busy check).
    return ControlAltApplied(pipes: _readPipes(interface));
  }
  throw mapSetAltFailure(kr, interfaceNumber, alternateSetting);
}

MacOsControlResult _executeClearHalt(
  int interfaceRaw,
  int pipeRef,
  int endpointAddress,
) {
  final interface = UsbInterface700.fromRaw(Pointer.fromAddress(interfaceRaw));
  final kr = interface.clearPipeStallBothEnds(pipeRef);
  if (kr == kIOReturnSuccess) return const ControlVoidDone();
  throw mapClearHaltFailure(kr, endpointAddress);
}

MacOsControlResult _executeReleaseInterface(int interfaceRaw) {
  final interface = UsbInterface700.fromRaw(Pointer.fromAddress(interfaceRaw));
  // Close failures on an already-removed / destroyed object are ignorable
  // (the error-code shapes after re-enumeration are the same family) — the
  // return value is deliberately unchecked.
  interface.usbInterfaceClose();
  interface.release();
  return const ControlVoidDone();
}

MacOsControlResult _executeDisposeDevice(int deviceRaw, bool openedExclusive) {
  final device = UsbDevice650.fromRaw(Pointer.fromAddress(deviceRaw));
  if (openedExclusive) {
    device.usbDeviceClose(); // Failures ignorable (same rationale).
  }
  device.release();
  return const ControlVoidDone();
}

/// Hotplug arrival-side probe: the full `probeUsbDevice` sequence (same
/// implementation as listDevices). Handle +1 handed off by the pump,
/// released in one finally (failure included).
MacOsControlResult _executeProbeArrived(int service) {
  try {
    return ControlProbed(probeUsbDevice(service));
  } finally {
    objectRelease(service);
  }
}

/// Hotplug departure-side key read: registry entry ID + best-effort
/// `locationID` (terminated entries do not guarantee properties —
/// unreadable yields an empty chain / null skip). Released in one finally.
MacOsControlResult _executeProbeLeft(int service) {
  try {
    final nativeKey = registryEntryIdOf(service);
    if (nativeKey == null) {
      return const ControlProbedLeft(nativeKey: null, portChain: []);
    }
    final locationId = readRegistryProperties(service)['locationID'];
    return ControlProbedLeft(
      nativeKey: nativeKey,
      portChain: locationId is int
          ? parseLocationId(locationId)
          : const <int>[],
    );
  } finally {
    objectRelease(service);
  }
}

/// Active config of an unopened device: user client creation +
/// `GetConfiguration` (kernel-cached read) as the main path; failures fall
/// back to the guess ([guessActiveConfiguration] + a fresh read), then to
/// 0 (query tolerance first — value semantics on [ControlConfigurationValue]).
/// Only user client creation failure (disconnect / permission) surfaces as
/// [ControlFailed]. Service +1 to the owning caller ([ControlOpen] rule).
MacOsControlResult _executeGetConfiguration(int service) {
  final device = _createDeviceInterface(service);
  try {
    final (kr, value) = device.getConfiguration();
    if (kr == kIOReturnSuccess) {
      return ControlConfigurationValue(configurationValue: value);
    }
    // Any guess-fallback failure (iterator StateError / blob read
    // exception) → 0; the fallback path never terminates the query.
    try {
      return ControlConfigurationValue(
        configurationValue: _readGuessData(device) ?? 0,
      );
    } on Object {
      return const ControlConfigurationValue(configurationValue: 0);
    }
  } finally {
    device.release();
  }
}

/// Fresh data read for the guess fallback (helper side): config count +
/// per-config blobs (failed entries skipped) + interface nub presence (any
/// enumerable interface service = configured).
int? _readGuessData(UsbDevice650 device) {
  final (krNum, numConfigs) = device.getNumberOfConfigurations();
  if (krNum != kIOReturnSuccess) return null;
  var hasInterfaceNub = false;
  final iter = device.createInterfaceIterator();
  try {
    final first = iteratorNext(iter);
    if (first != 0) {
      objectRelease(first); // Used only for the check — release now.
      hasInterfaceNub = true;
    }
  } finally {
    objectRelease(iter);
  }
  final blobs = <Uint8List>[];
  for (var i = 0; i < numConfigs; i++) {
    final (_, blob) = device.copyConfigurationBlob(i);
    if (blob != null) blobs.add(blob);
  }
  return guessActiveConfiguration(blobs, hasInterfaceNub);
}

// ---------------------------------------------------------------------------
// Helper isolate body and host (the host layer multi-instantiates; the
// body and executors are shared verbatim).
// ---------------------------------------------------------------------------

/// Handshake message (helper → owning): the request port (first message).
final class _ControlHandshake {
  const _ControlHandshake(this.requestPort);
  final SendPort requestPort;
}

/// Quench instruction (owning → helper; FIFO tail — arrives only after
/// every earlier request has landed).
final class _ControlStopCall {
  const _ControlStopCall();
}

/// Helper exit receipt (helper → owning) — the observable close of the
/// natural-exit loop.
final class _ControlHelperExited {
  const _ControlHelperExited();
}

/// Sequenced reply envelope (executors produce unsequenced results; the
/// helper body stamps the request's sequence number).
final class _ControlReply {
  const _ControlReply(this.seq, this.result);
  final int seq;
  final MacOsControlResult result;
}

/// Helper isolate body: a plain Dart message loop (no CFRunLoop —
/// request-response, not a run loop source model; contrast
/// [macos_pump.dart]). Each FFI sequence runs synchronously here (blocking
/// stays on this thread); exceptions are caught in [executeControlCall].
/// Instances share this body unchanged.
void _controlHelperMain(SendPort toOwner) {
  final fromOwner = ReceivePort();
  toOwner.send(_ControlHandshake(fromOwner.sendPort));
  fromOwner.listen((message) {
    if (message is _ControlStopCall) {
      fromOwner.close(); // Loop drains → isolate exits naturally.
      toOwner.send(const _ControlHelperExited());
      return;
    }
    if (message is (int, MacOsControlCall)) {
      toOwner.send(_ControlReply(message.$1, executeControlCall(message.$2)));
    }
  });
}

/// Reply dispatch callback signature (helper → host: sequence + result).
typedef ControlResultHandler =
    void Function(int seq, MacOsControlResult result);

/// Helper member (owning-isolate side; one lifecycle — spawn to quench;
/// in-flight counting lives in the engine queue [ControlPlaneQueue] held
/// by [MacOsControlHost]). Implements the [ControlHelperFace] seam
/// (helper-level injection for tests).
final class MacOsControlHelper
    implements ControlHelperFace<MacOsControlCall, MacOsControlResult> {
  MacOsControlHelper._(this._onResult);

  final ControlResultHandler _onResult;

  final Completer<void> _ready = Completer<void>();
  late final ReceivePort _fromHelper;
  SendPort? _toHelper;

  bool _failed = false;
  bool _exited = false;

  /// Ready future (completes with an error if spawn or startup fails).
  @override
  Future<void> get ready => _ready.future;

  @override
  bool get isReady => _ready.isCompleted;

  /// Helper exit receipt has arrived (test surface — quench observability).
  @visibleForTesting
  bool get exitedForTesting => _exited;

  /// Spawns the helper and wires reply dispatch (the engine queue's
  /// spawner seam). [debugName] names the isolate per queue so diagnostics
  /// can be attributed.
  static MacOsControlHelper spawn(
    ControlResultHandler onResult,
    String debugName,
  ) {
    final helper = MacOsControlHelper._(onResult);
    final fromHelper = ReceivePort();
    helper._fromHelper = fromHelper;
    fromHelper.listen(helper._onMessage);
    Isolate.spawn(
      _controlHelperMain,
      fromHelper.sendPort,
      debugName: debugName,
    ).then(
      (_) {},
      onError: (Object e) {
        // Spawn itself failed (process-resource exhaustion): ready
        // completes with an error — the host terminates queued requests
        // with a failure (no hang; no automatic respawn channel).
        helper._fail(StateError('dusb: control-plane helper spawn failed: $e'));
      },
    );
    return helper;
  }

  void _onMessage(Object? message) {
    if (message is _ControlHandshake) {
      _toHelper = message.requestPort;
      if (!_ready.isCompleted) _ready.complete();
      return;
    }
    if (message is _ControlReply) {
      _onResult(message.seq, message.result);
      return;
    }
    if (message is _ControlHelperExited) {
      _exited = true;
      _fromHelper.close();
      return;
    }
  }

  void _fail(Object error) {
    if (_failed) return;
    _failed = true;
    if (!_ready.isCompleted) _ready.completeError(error);
    _fromHelper.close();
  }

  /// Sends a request (once ready; the host assigns the sequence number).
  @override
  void send(int seq, MacOsControlCall call) {
    _toHelper!.send((seq, call));
  }

  /// Quenches (the engine manager's shutdown closure — shared by
  /// quench-at-zero and forced teardown; lands at the FIFO tail after all
  /// earlier requests have executed).
  @override
  void stop() {
    _toHelper?.send(const _ControlStopCall());
  }
}

/// Control-plane channel seam: the request-response face of one FIFO
/// queue. Real form = [MacOsControlQueue] (helper isolate round trip);
/// test form = an in-process scripted channel injected via [MacOsBackend].
abstract interface class MacOsControlChannel {
  /// Executes one control-plane call. The result is always delivered (a
  /// success value or [ControlFailed] — no bare exceptions; channel death
  /// terminates with ControlFailed(Unknown)).
  Future<MacOsControlResult> call(MacOsControlCall call);
}

/// Single FIFO control-plane queue (the real channel form): the mechanics
/// (seq matching / outbox send-order / in-flight-count quench /
/// evict-at-zero / forced-teardown notExecuted branches) live in the
/// engine [ControlPlaneQueue] — this class is a thin platform adapter
/// (helper spawn seam + failure factory + channel interface landing).
final class MacOsControlQueue implements MacOsControlChannel {
  MacOsControlQueue({
    String debugName = 'dusb-control',
    void Function()? onIdle,
  }) : _engine = ControlPlaneQueue<MacOsControlCall, MacOsControlResult>(
         MacOsControlHelper.spawn,
         _queueFailure,
         debugName: debugName,
         onIdle: onIdle,
       );

  final ControlPlaneQueue<MacOsControlCall, MacOsControlResult> _engine;

  /// Channel-death / forced-teardown failure factory (failures become
  /// [ControlFailed] carrying the engine's message; the notExecuted flag
  /// drives service-handle reaping on the device-handle side).
  static MacOsControlResult _queueFailure(
    String message, {
    required bool notExecuted,
  }) => ControlFailed(
    error: UsbUnknownException(message),
    notExecuted: notExecuted,
  );

  @override
  Future<MacOsControlResult> call(MacOsControlCall call) => _engine.call(call);

  /// Forced teardown (host dispose / resetBackend path — branch semantics
  /// live in the engine).
  void dispose() => _engine.dispose();

  /// Active helper (test surface — quench observability; not spawned
  /// unless touched).
  @visibleForTesting
  MacOsControlHelper? get helperForTesting {
    final helper = _engine.helper;
    return helper is MacOsControlHelper ? helper : null;
  }
}

/// Control-plane host seam: assembly and teardown of the enumeration-lane
/// queue plus the per-device shard queues. Real form = [MacOsControlHost];
/// test form = an in-process scripted host injected via [MacOsBackend].
abstract interface class MacOsControlPlane {
  /// Device control-plane shard: [registryId] is the registry entry ID
  /// (available before open — `BackendDeviceId.nativeKey`). Same id → same
  /// shard (the mutual-exclusion surface); a fully idle shard is evicted
  /// and rebuilt on next touch (callers re-resolve per call).
  MacOsControlChannel forDevice(int registryId);

  /// Enumeration-lane queue: exclusive to the probe pair — never blocked
  /// by device shards; same-id C/D ordering is preserved within it.
  MacOsControlChannel get probes;

  /// Full forced teardown (resetBackend path): quenches every queue's
  /// helper and terminates queued / in-flight requests with a failure.
  void dispose();
}

/// Control-plane host (real form): one enumeration-lane queue plus a
/// device shard table keyed by registry entry ID. IDs are monotonic within
/// a boot and never reused; after a reset re-enumeration the new id lands
/// in a new shard while the old handle keeps its old key until teardown —
/// routing, not identity (the two shards share no kernel objects).
final class MacOsControlHost implements MacOsControlPlane {
  MacOsControlHost();

  /// Enumeration-lane queue (resident, outside the shard table — the
  /// probe pair's only execution surface).
  final MacOsControlQueue _probeQueue = MacOsControlQueue(
    debugName: 'dusb-probe',
  );

  /// Per-device shard table (key = registry entry ID; evicted at zero,
  /// failed spawns leave a tombstone).
  final Map<int, MacOsControlQueue> _deviceQueues = {};

  bool _disposed = false;

  /// Dead channel served by [forDevice] after teardown (requests fail
  /// with notExecuted — the same ControlFailed carrier as any
  /// post-teardown request).
  late final MacOsControlQueue _deadQueue = _makeDeadQueue();

  static MacOsControlQueue _makeDeadQueue() {
    final queue = MacOsControlQueue(debugName: 'dusb-control-dead');
    queue.dispose();
    return queue;
  }

  @override
  MacOsControlChannel get probes => _probeQueue;

  @override
  MacOsControlChannel forDevice(int registryId) {
    if (_disposed) return _deadQueue;
    return _deviceQueues.putIfAbsent(registryId, () {
      // Self-evicts at zero (onIdle fires only on a normal drain):
      // keeps the shard table bounded under hotplug churn. Eviction only
      // happens fully idle, so same-device concurrency always lands on one
      // shard — callers must not cache the channel across idle periods.
      return MacOsControlQueue(
        debugName: 'dusb-control-0x${registryId.toRadixString(16)}',
        onIdle: () => _deviceQueues.remove(registryId),
      );
    });
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _probeQueue.dispose();
    for (final queue in List.of(_deviceQueues.values)) {
      queue.dispose();
    }
    _deviceQueues.clear();
  }

  /// Enumeration-lane queue (test surface — shard isolation / quench
  /// assertions).
  @visibleForTesting
  MacOsControlQueue get probeQueueForTesting => _probeQueue;

  /// Shard table view (test surface — isolation / eviction assertions;
  /// not spawned unless touched).
  @visibleForTesting
  Map<int, MacOsControlQueue> get deviceQueuesForTesting => _deviceQueues;
}
