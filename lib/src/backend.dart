/// Backend seam: the private contract between the library core and the
/// platform backends. "Private" = not exported from
/// `package:dusb/dusb.dart`: the public API has zero backend concepts — no
/// context, no backend parameter, no factory injection. Four
/// implementations — IOKit (macOS), WinUSB (Windows), usbfs (Linux) and
/// the fake backend (`test/helpers/`) — implement this contract and know
/// nothing of each other: they depend only on this file and the public
/// data types.
///
/// Responsibility split:
/// - backend = system API adaptation (pure Dart FFI glue layer) + event
///   bridging (pumps / listeners are backend-internal) + platform debug
///   facilities (environment-activated, backend-internal);
/// - library core = semantic orchestration: in-flight transfer registry,
///   hotplug normalization state machine (same-state filtering and the
///   alternation guarantee live in the core; backends deliver raw
///   events), public exception assembly (partialData always copied), FIFO
///   reorder, stream / sink assembly, buffer pool state machine.
///
/// Timing master contract: every callback here (transfer completions,
/// hotplug events) is delivered asynchronously on the owning isolate's
/// event loop; backends must not call back inside the sync section of a
/// submit / registration primitive. The fake backend may replace a real
/// pump with direct async delivery, under the same timing rules.
library;

import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'backend/linux/linux_backend.dart';
import 'backend/macos/macos_backend.dart';
import 'backend/windows/windows_backend.dart';
import 'buffer_pool.dart';
import 'bus.dart';
import 'debug_hints.dart';
import 'descriptors.dart';
import 'device.dart';
import 'exceptions.dart';
import 'transfer.dart';

// ---------------------------------------------------------------------------
// Data types
// ---------------------------------------------------------------------------

/// Backend device identity: [portChain] (stable across replugs) +
/// [nativeKey] (stable within one attach session).
///
/// The public [UsbDeviceId] equality / hash is grounded in this: equality
/// promises only "same physical attach session" ([nativeKey] is the
/// platform-native stable key: macOS registry entry ID / Windows DevInst /
/// Linux `bus << 8 | addr`). Cross-replug lineage differs per platform
/// (macOS never equal, Windows not guaranteed, Linux may collide); what
/// stays stable across replugs is the [portChain] port identity, not the
/// device identity.
final class BackendDeviceId {
  const BackendDeviceId({required this.portChain, required this.nativeKey});

  /// Physical port path (root hub to device, e.g. `[1, 3]`). Immutable.
  final List<int> portChain;

  /// Platform-native stable key (invariant within one attach session;
  /// cross-session semantics: see the class doc).
  final int nativeKey;

  @override
  bool operator ==(Object other) =>
      other is BackendDeviceId && other.nativeKey == nativeKey;

  @override
  int get hashCode => nativeKey;

  @override
  String toString() =>
      'BackendDeviceId(${portChain.join('.')}, '
      '#$nativeKey)';
}

/// Enumeration snapshot (pure data — naturally cross-isolate). The library
/// core builds public [UsbDevice] views from it.
///
/// Sealed platform-subclass family: common fields live in the base,
/// platform-specific fields in the subclasses ([LinuxBackendDeviceInfo] /
/// [WindowsBackendDeviceInfo] / [MacOSBackendDeviceInfo]) — the core's
/// `deviceViewFor` dispatches the public platform views via an exhaustive
/// switch. The fake backend constructs the Linux variant with dummy
/// extras.
sealed class BackendDeviceInfo {
  const BackendDeviceInfo({
    required this.id,
    required this.deviceAddress,
    required this.vendorId,
    required this.productId,
    required this.deviceClass,
    required this.deviceSubclass,
    required this.deviceProtocol,
    required this.usbVersion,
    required this.deviceVersion,
    required this.speed,
    this.busId,
    this.driver,
    this.serialNumber,
    this.manufacturer,
    this.product,
    this.interfaces = const [],
    this.lazySource,
  });

  final BackendDeviceId id;

  /// Device address (host-controller assigned, 1–127; `0` =
  /// unavailable).
  final int deviceAddress;

  final int vendorId;
  final int productId;

  /// bDeviceClass (`0` = declared per interface).
  final int deviceClass;
  final int deviceSubclass;
  final int deviceProtocol;

  /// bcdUSB, e.g. `0x0200`.
  final int usbVersion;

  /// bcdDevice (firmware version).
  final int deviceVersion;

  final UsbSpeed speed;

  /// Device-side bus identifier — the join key **same-domain and
  /// same-shape** as [BackendBusInfo.busId] (`UsbDevice.busId` ↔
  /// `listBuses()`'s `busId` can be correlated). The three platforms
  /// derive it from data already read during enumeration: Linux sysfs
  /// `busnum` zero-padded to three digits, macOS locationID high byte as
  /// two hex digits, Windows the LocationPaths topology prefix
  /// (`busIdFromLocationPaths` — the same derivation function the bus
  /// side uses). **A shape mismatch = a silent join failure** (no throw —
  /// they just never correlate); sharing the derivation function across
  /// both seams is what guarantees the isomorphism. null = unobtainable
  /// (unobtainable fields are null, never fabricated).
  final String? busId;

  /// Current functional driver name — **Windows backend only, non-null**
  /// (registry `DEVPKEY_Device_Service` verbatim; macOS / Linux always
  /// null).
  final String? driver;

  /// Serial number — **platform best effort**: macOS / Linux = OS cache
  /// (the snapshot is authoritative); Windows = an eager hub-ioctl read
  /// at enumeration (string descriptors are already hub-driver-cached —
  /// zero bus IO) carried here, falling back to [lazySource] on first
  /// access when the eager read fails. null when absent / unobtainable.
  final String? serialNumber;

  /// Manufacturer — **platform best effort**: macOS / Linux = OS cache;
  /// Windows skips it at enumeration (the registry
  /// `DEVPKEY_Device_Manufacturer` is untrusted — often wrong,
  /// .inf-sourced) so this field is always null, completed by a
  /// [lazySource] first-access hub-ioctl read.
  final String? manufacturer;

  /// OS-cached product name; null when not cached / not provided.
  final String? product;

  /// Interface summary — **platform best effort**: macOS / Linux = the
  /// OS-cached interface face (the snapshot is authoritative); Windows
  /// keeps this an empty list, completed by a [lazySource] first-access
  /// parse of the active config descriptor (usbccgp composites add
  /// child-node cached strings). The full descriptor tree is read by the
  /// core over control transfers after open.
  final List<UsbInterfaceSummary> interfaces;

  /// Optional lazy data source: the Windows backend's carrier for
  /// completing out-of-snapshot fields (manufacturer / serial fallback /
  /// interfaces) by direct read; macOS / Linux always null (the snapshot
  /// is authoritative). Contract in [BackendDeviceLazySource].
  final BackendDeviceLazySource? lazySource;
}

/// Linux device snapshot.
final class LinuxBackendDeviceInfo extends BackendDeviceInfo {
  const LinuxBackendDeviceInfo({
    required super.id,
    required super.deviceAddress,
    required super.vendorId,
    required super.productId,
    required super.deviceClass,
    required super.deviceSubclass,
    required super.deviceProtocol,
    required super.usbVersion,
    required super.deviceVersion,
    required super.speed,
    super.busId,
    super.driver,
    super.serialNumber,
    super.manufacturer,
    super.product,
    super.interfaces,
    super.lazySource,
    required this.sysfsPath,
    required this.busnum,
  });

  /// Real sysfs path of the device directory (absolute path from the
  /// enumeration `listSync`, e.g. `/sys/devices/.../usb1/1-4.1`).
  final String sysfsPath;

  /// Numeric bus number (sysfs `busnum`, 1–255) — the numeric twin of
  /// [busId]'s zero-padded three-digit string.
  final int busnum;
}

/// Windows device snapshot.
final class WindowsBackendDeviceInfo extends BackendDeviceInfo {
  const WindowsBackendDeviceInfo({
    required super.id,
    required super.deviceAddress,
    required super.vendorId,
    required super.productId,
    required super.deviceClass,
    required super.deviceSubclass,
    required super.deviceProtocol,
    required super.usbVersion,
    required super.deviceVersion,
    required super.speed,
    super.busId,
    super.driver,
    super.serialNumber,
    super.manufacturer,
    super.product,
    super.interfaces,
    super.lazySource,
    required this.instanceId,
    required this.parentInstanceId,
    required this.locationPaths,
  });

  /// Device instance ID (registry canonical form, e.g.
  /// `USB\VID_2341&PID_4242\...` — read by `deviceInstanceIdOf`, same
  /// value and case as CM_Get_Device_IDW). Same shape and source as
  /// [WindowsBackendBusInfo.instanceId] — device-side and bus-side forms
  /// are unified.
  final String instanceId;

  /// Parent (hub) instance ID (`DEVPKEY_Device_Parent`).
  /// Occasionally unobtainable from the registry → null — never
  /// fabricated.
  final String? parentInstanceId;

  /// Raw `DEVPKEY_Device_LocationPaths` values (empty when the property
  /// is unobtainable — the shared derivation source of [busId] /
  /// portChain).
  final List<String> locationPaths;
}

/// macOS device snapshot.
final class MacOSBackendDeviceInfo extends BackendDeviceInfo {
  const MacOSBackendDeviceInfo({
    required super.id,
    required super.deviceAddress,
    required super.vendorId,
    required super.productId,
    required super.deviceClass,
    required super.deviceSubclass,
    required super.deviceProtocol,
    required super.usbVersion,
    required super.deviceVersion,
    required super.speed,
    super.busId,
    super.driver,
    super.serialNumber,
    super.manufacturer,
    super.product,
    super.interfaces,
    super.lazySource,
    required this.locationId,
    required this.registryEntryId,
  });

  /// IOKit locationID (portChain's derivation source; [busId] = its high
  /// byte as two hex digits).
  final int locationId;

  /// Registry entry ID (monotonic and unreused within a boot — the macOS
  /// source of [BackendDeviceId.nativeKey]).
  final int registryEntryId;
}

/// The backend return shape of `listBuses()` (sealed platform subclasses;
/// the public conversion belongs to the core). The common fields'
/// semantics match the public [UsbBusInfo] ([busId] null = unobtainable —
/// ACPI shapes are not fabricated; [driver] = the controller driver,
/// uniform across platforms).
sealed class BackendBusInfo {
  const BackendBusInfo({
    required this.busId,
    required this.controllerType,
    this.driver,
    this.systemName,
  });

  /// Platform-native bus identifier (null = unobtainable).
  final String? busId;

  /// Controller type (passed straight into the public enum — unknown
  /// absorbs unrecognized names).
  final UsbControllerType controllerType;

  /// Bound controller driver name (null when unobtainable).
  final String? driver;

  /// System-side name (null when unobtainable).
  final String? systemName;
}

/// Linux bus (root-hub sysfs view).
final class LinuxBackendBusInfo extends BackendBusInfo {
  const LinuxBackendBusInfo({
    required super.busId,
    required super.controllerType,
    super.driver,
    super.systemName,
    required this.sysfsPath,
    required this.busnum,
    required this.rootHub,
  });

  /// Root-hub real sysfs path (after canonicalize).
  final String sysfsPath;

  /// Numeric bus number (sysfs `busnum`).
  final int busnum;

  /// The root hub's device snapshot (converted to a `UsbDevice` view on
  /// the public side — root hubs are excluded from `listDevices`, so this
  /// field is their only exit).
  final BackendDeviceInfo rootHub;
}

/// Windows bus (root-hub devnode view).
final class WindowsBackendBusInfo extends BackendBusInfo {
  const WindowsBackendBusInfo({
    required super.busId,
    required super.controllerType,
    super.driver,
    super.systemName,
    required this.instanceId,
    required this.parentInstanceId,
    required this.locationPaths,
    required this.devinst,
  });

  /// Root-hub device instance ID.
  final String instanceId;

  /// Controller (parent device) instance ID.
  final String parentInstanceId;

  /// Root-hub raw LocationPaths values.
  final List<String> locationPaths;

  /// Root-hub DevInst.
  final int devinst;
}

/// macOS bus (controller registry view).
final class MacOSBackendBusInfo extends BackendBusInfo {
  const MacOSBackendBusInfo({
    required super.busId,
    required super.controllerType,
    super.driver,
    super.systemName,
    required this.locationId,
    required this.registryEntryId,
    required this.className,
    required this.providerClassName,
    this.name,
  });

  /// Controller locationID.
  final int locationId;

  /// Controller registry entry ID.
  final int registryEntryId;

  /// Controller IOClass.
  final String className;

  /// Controller IOProviderClass.
  final String providerClassName;

  /// Instance-level nub name (name along the parent chain; null when
  /// absent).
  final String? name;
}

/// Optional lazy data source beyond the enumeration snapshot (seam
/// contract, platform-neutral).
///
/// Division of labor: `BackendDeviceInfo` snapshot fields = what is cheap
/// to obtain at enumeration (CM properties / OS cache / zero-bus-IO
/// eager reads); the hub-ioctl direct reads the snapshot assembly skips
/// (Windows manufacturer / interfaces, and the serial eager-read
/// fallback) complete at **core-getter first access** via this source.
/// macOS / Linux do not inject it (snapshot authoritative); the fake
/// backend injects test vectors.
///
/// Contract:
/// - fast, never throws: a synchronous direct read (the Windows carrier =
///   a fresh parent-hub ioctl each time, the same fact source as
///   query*String); any failure (unplugged / ioctl failure / malformed
///   descriptor) bottoms out at null **without throwing** — exception
///   semantics belong to the public `query*String` (getters stay
///   synchronous and non-throwing; query stays async with exceptions and
///   timeout);
/// - core-layer memoize: the core calls once on first access and remembers
///   the result (**including null** — a null bottom-out is never retried;
///   the confirmed state goes through `query*String`), at most once per
///   field per view;
/// - the string-index test lives in the source: index 0 (not provided) → null immediately, no IO issued.
abstract interface class BackendDeviceLazySource {
  /// iManufacturer direct read (langid 0x0409 assumed — the hub-ioctl
  /// path has no LANGID probing); not provided / failure → null.
  String? readManufacturer();

  /// iSerialNumber direct read — the lazy fallback for an
  /// enumeration-time eager-read failure; not provided / failure → null.
  String? readSerialNumber();

  /// Active-config interface table direct read (config-descriptor parse,
  /// first alt setting per interface); unconfigured / config-value
  /// mismatch / failure → null (the caller keeps the empty-list
  /// fallback).
  List<UsbInterfaceSummary>? readInterfaces();
}

/// Backend raw hotplug event.
///
/// Normalization belongs to the library core (the per-id state machine):
/// backends deliver system-raw events and **must not** filter same-state
/// events themselves — a Windows second arrive after driver installation
/// carries a fresh view and must be delivered as usual; the alternation
/// guarantee and same-state pass / drop are adjudicated by the core state
/// machine. (Windows face: a pure-ready transition without a remove
/// produces no notification and a zero diff — verify that shape via
/// listDevices.)
sealed class BackendHotplugEvent {
  const BackendHotplugEvent();
}

/// Device arrival, carrying the view **as of the arrival moment** (repeat
/// arrives each carry their own view).
final class BackendDeviceArrived extends BackendHotplugEvent {
  const BackendDeviceArrived(this.info);

  final BackendDeviceInfo info;
}

/// Device departure, carrying only the id (cached queries on the old view
/// still work; `open()` is no longer possible).
final class BackendDeviceLeft extends BackendHotplugEvent {
  const BackendDeviceLeft(this.id);

  final BackendDeviceId id;
}

/// Watch-channel invalidation (Linux netlink `ENOBUFS` — the state
/// machine's full-table reset signal). Subsequent events are delivered as
/// usual, each id's first event handled by the orphan rule; the reset
/// itself is observable in debug mode.
final class BackendWatchInvalidated extends BackendHotplugEvent {
  const BackendWatchInvalidated();
}

/// Watch registration failure (backend → core).
///
/// For implementations whose registration is **asynchronously
/// orchestrated** (macOS: IOKit registration after pump readiness —
/// `IOServiceAddMatchingNotification` needs a callback pointer created
/// inside the pump isolate, so registration cannot avoid sitting after an
/// `await`); failures decidable in the sync section are still expressed
/// as a synchronous throw (Linux netlink socket creation / fake). The
/// core accepts both channels — a stream error that closes the stream.
/// Receiving this event ends the watch: no events are delivered
/// afterwards.
final class BackendWatchFailed extends BackendHotplugEvent {
  const BackendWatchFailed(this.error);

  /// Registration failure reason (the exception verbatim; the core passes
  /// it through as the stream error).
  final Object error;
}

/// Watch registration handle.
abstract interface class BackendWatchHandle {
  /// Unregisters the system notification. Idempotent. In-flight
  /// deliveries at unregister time still arrive (the race window is
  /// absorbed by the core — events arriving after `cancel()` are simply
  /// dropped, no leak).
  void stop();
}

/// Transfer failure category (backend → core). Public exception assembly
/// (including the partialData always-copied rule) belongs to the core —
/// backends report only the category and lengths, never construct public
/// exceptions.
enum BackendTransferError {
  /// A cancel landed (`cancelEndpoint` / `cancelTransfer` / close-release
  /// teardown). A convenience-layer timeout is classified as a timeout
  /// via "core Timer fired first + this category" — first trigger wins
  /// (Windows / Linux / fake paths).
  cancelled,

  /// Kernel timeout completion (the macOS bulk TO variant carrier / the
  /// Linux kernel -ETIMEDOUT completion code).
  timedOut,

  /// Disconnection.
  disconnected,

  /// Batch finalization when `reset()` / `setConfiguration()` take effect
  /// (isomorphic with disconnect, distinct type).
  invalidated,

  /// STALL.
  stall,

  /// Windows `ERROR_GEN_FAILURE` is non-injective (STALL and link errors
  /// share the code) — the `UsbAmbiguousStallException` assertion face.
  ambiguousStall,

  /// Link-error family (babble / overrun / not-responding, …) — the
  /// `UsbFaultException` row.
  fault,

  /// A completion rejected by kernel-side parameter validation (Linux
  /// control-plane URB `-EINVAL`) — same shape as the public
  /// parameter-domain interception; like `other`, semantically carries no
  /// partialData.
  invalid,

  /// Submit system call failed (ENOMEM, …) — the `UsbOtherException`
  /// row.
  other,

  /// Completion states outside the mapping table — finalized publicly as
  /// `UsbUnknownTransferException` carrying
  /// [BackendTransferFailed.platformCode].
  unknown,
}

/// Transfer completion event (backend → core, delivered asynchronously on
/// the owning isolate's event loop).
sealed class BackendTransferCompletion {
  const BackendTransferCompletion(this.transferId, {this.partialLength = 0});

  /// Core registry primary key (passed at submit, echoed back by the
  /// completion callback for reconciliation).
  final int transferId;

  /// Bytes completed before the failure (IN received / OUT ACKed by the
  /// device). partialData is always a copy — the core copies it out of
  /// the submitted buffer at this length.
  final int partialLength;
}

/// Transfer succeeded.
final class BackendTransferSucceeded extends BackendTransferCompletion {
  const BackendTransferSucceeded(
    super.transferId, {
    required this.actualLength,
  });

  /// IN = bytes received (shorter than requested on a short packet); OUT
  /// = bytes ACKed by the device.
  final int actualLength;
}

/// Transfer failed.
final class BackendTransferFailed extends BackendTransferCompletion {
  const BackendTransferFailed(
    super.transferId, {
    required this.error,
    super.partialLength,
    this.platformCode,
  });

  final BackendTransferError error;

  /// Raw platform completion code (required for
  /// [BackendTransferError.unknown], optional otherwise).
  final int? platformCode;
}

// ---------------------------------------------------------------------------
// Contract interfaces
// ---------------------------------------------------------------------------

/// The adoption result of [UsbBackend.openDeviceFromFd]: backend handle +
/// synthesized device identity + a construction-time speed snapshot
/// (Linux backend = `USBDEVFS_GET_SPEED` ioctl; kernels older than v6.3
/// give `ENOTTY` → `UsbSpeed.unknown`).
typedef BackendFdAdoption = ({
  BackendDeviceHandle handle,
  BackendDeviceId id,
  UsbSpeed speed,
});

/// Process-level backend contract: enumeration, descriptor queries for
/// unopened devices, hotplug registration, device opening.
///
/// Implementations: the three platform backends (IOKit / WinUSB / usbfs)
/// and the fake backend. Pump / listener spawning and lifetime are
/// implementation-internal (resident until process exit; the only teardown
/// entry is [dispose] — called by [resetBackend]).
abstract interface class UsbBackend {
  /// Enumerates the current device snapshot: external hubs included,
  /// **root hubs excluded on all three platforms**. Insufficient
  /// permissions throw [UsbPermissionDeniedException], converted by the
  /// core into the public `listDevices()` Future error. Linux permission
  /// surface: sysfs enumeration has no permission gate (attributes are
  /// mode-444 world-readable) — [UsbPermissionDeniedException] lands in
  /// [openDevice] and [getDescriptorFor]'s temporary open (`/dev/bus/usb`
  /// nodes mode-664 root:root; ordinary users need udev rules or root).
  /// Async
  /// signature: the Windows backend offloads the enumeration body via
  /// `Isolate.run`; macOS / Linux / fake keep synchronous bodies under
  /// the aligned signature.
  Future<List<BackendDeviceInfo>> listDevices();

  /// Enumerates USB buses (the backend face of the public `listBuses()`).
  /// A synchronous primitive doing pure registry / enumeration reads (no
  /// hang face); returns the platform's sealed subclass — the public
  /// conversion belongs to the core.
  List<BackendBusInfo> listBuses();

  /// GET_DESCRIPTOR for an unopened device (the carrier of the public
  /// `query*String`).
  ///
  /// Platform landing: macOS / Linux go through a temporary open's
  /// device-level ep0 (opened and closed immediately); the Windows
  /// backend uses a parent-hub ioctl (no open, no claim — [timeout] is
  /// ignored on Windows). A device unplugged mid-query bottoms out at
  /// [UsbDisconnectedException].
  Future<Uint8List> getDescriptorFor(
    BackendDeviceId id, {
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  });

  /// Active-config current value of an unopened device (the precondition
  /// carrier of the public `queryInterfaceString`).
  ///
  /// Platform landing:
  /// - macOS: vtable `GetConfiguration` (slot 22) kernel-cache read + a
  ///   single-config guess fallback, all via the control-plane helper
  ///   isolate; zero device IO, [timeout] ignored;
  /// - Linux: sysfs `bConfigurationValue` scan + an ep0 temporary-open
  ///   fallback (sysfs is bookkeeping state that a bare
  ///   SET_CONFIGURATION can diverge — the ep0 GET_CONFIGURATION is the
  ///   current-value backstop; [timeout] covers only that ep0 request);
  /// - Windows: parent-hub connection info read fresh
  ///   (`CurrentConfigurationValue`, hub-driver cached, zero device IO,
  ///   not the enumeration-snapshot value; [timeout] ignored);
  /// - fake: a programmable system-state field (`activeConfiguration`).
  ///
  /// `0` = unconfigured (indistinguishable from an abnormal device's 0);
  /// unplugged → [UsbDisconnectedException]; mismatch adjudication
  /// against the config descriptor belongs to the core.
  Future<int> getActiveConfigurationValue(
    BackendDeviceId id, {
    Duration? timeout,
  });

  /// Registers for raw hotplug events. Incremental semantics (system
  /// events from registration time onward, no replay of the existing set
  /// — the baseline is built by the core via `listDevices()`). Multiple
  /// calls yield independent registrations.
  ///
  /// [onEvent] is delivered asynchronously on the owning isolate's event
  /// loop (see the library timing contract); Linux `ENOBUFS` notifies
  /// via [BackendWatchInvalidated] and subsequent events are delivered as
  /// usual. Registration failure has two channels: failures decidable in
  /// the sync section throw synchronously (Linux netlink socket
  /// creation); asynchronously-orchestrated implementations (macOS — the
  /// pump-readiness gate) deliver [BackendWatchFailed], which ends the
  /// watch.
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  });

  /// Opens a device for IO. Already-unplugged ends as a
  /// [UsbDisconnectedException] Future error, insufficient permissions as
  /// a [UsbPermissionDeniedException] (the backend may execute
  /// asynchronously — the macOS open chain runs on the control-plane
  /// helper isolate).
  Future<BackendDeviceHandle> openDevice(BackendDeviceId id);

  /// Adopts a device from an **already-open usbfs fd** (the backend face
  /// of the public `UsbDeviceHandle.openFromFd`).
  ///
  /// **fd takeover**: the call is a handover — the returned handle's
  /// `dispose` (the close-orchestration tail) closes the fd; the caller
  /// must neither use nor close it afterwards.
  ///
  /// Platform landing:
  /// - Linux / Android backend (one usbfs implementation): fd bypass —
  ///   no node open; capability (`GET_CAPABILITIES`) and speed
  ///   (`GET_SPEED`) probes land directly on this fd; the descriptor
  ///   tree and active config are carried by the core's open flow — this
  ///   primitive hands over only handle + synthesized identity + speed
  ///   snapshot;
  /// - macOS / Windows backend: rejected with `UnsupportedError` (no
  ///   usbfs fd shape);
  /// - fake backend: a test-injection seam (programmable adoption source
  ///   / speed + adoption and close recording).
  ///
  /// [BackendFdAdoption.id] is a **synthesized identity** (no sysfs
  /// enumeration path: empty portChain + negative nativeKey —
  /// structurally isolated from the enumeration keys' positive domain);
  /// disconnect linkage addresses the device by it.
  Future<BackendFdAdoption> openDeviceFromFd(int fd);

  /// Tears down the backend and its event machinery (pumps / listeners)
  /// — **called only by [resetBackend]**; the production path has no
  /// counterpart (resident until process exit). Idempotent. Covers safe
  /// teardown with a hatched pump isolate (macOS `CFRunLoopStop`
  /// channel; Linux wake pipe).
  void dispose();
}

/// Backend handle of an opened device: configuration / reset / kernel
/// drivers / control transfers / claim.
///
/// The "descriptor tree cached at open" is not part of this contract —
/// the core reads the raw bytes via [getDescriptor] in the open flow and
/// parses them (descriptor parsing is platform-neutral).
abstract interface class BackendDeviceHandle {
  /// Platform capability bit: whether timed convenience calls on
  /// interrupt endpoints require exclusivity. **macOS backend = true**
  /// (the TO variant is ineffective on interrupt — the convenience-layer
  /// timeout falls back to endpoint-level cancel + exclusivity);
  /// Windows / Linux = false (single-transfer cancel carriers exist;
  /// timed calls coexist fully with pipelining). The fake backend is
  /// test-knob-controlled (mimicking both platform shapes).
  bool get interruptTimedExclusive;

  /// Platform capability bit: whether pool memory is kernel-DMA direct
  /// (the value source of `UsbBuffer.isZeroCopy`). **macOS backend =
  /// true** (malloc pages locked via IOMemoryDescriptor, handed to the
  /// controller's DMA without a kernel bounce copy); **Windows backend =
  /// true** (MDL direct I/O); **Linux backend = probed at open** via
  /// `USBDEVFS_CAP_MMAP` (mmap DMA pool + true when set; conservative
  /// malloc + false when unset or the probe fails). The fake backend
  /// defaults to false.
  bool get bufferDmaDirect;

  /// Pool slot allocator: when non-null, the core [BufferPool]'s
  /// first-lease slots are native-allocated through this factory (Linux
  /// backend = the mmap DMA region, the same probe source as
  /// [bufferDmaDirect]; slot reclamation via `PoolSlot.dispose` =
  /// munmap); null = default calloc (macOS / Windows / fake — their
  /// malloc families are already DMA-direct, no factory needed,
  /// `bufferDmaDirect` stays true). One-way consistency: non-null ⟹
  /// `bufferDmaDirect` true — injecting the factory means the mmap pool
  /// and an isZeroCopy of true, so allocation failures **must** throw
  /// truthfully, never silently degrade to malloc; the converse does not
  /// hold.
  PoolSlotFactory? get bufferSlotFactory;

  /// Selects a configuration (`0` = unconfigure). Precondition
  /// violations (macOS non-exclusive / already claimed — system-level
  /// checks) end as [UsbBusyException]; from the moment it takes
  /// effect, in-flight transfers and new submissions end as
  /// [BackendTransferError.invalidated], in-flight control transfers as
  /// `UsbTransferInvalidatedException` (same as the reset tail). The
  /// Windows backend must reject with [UsbUnsupportedException].
  Future<void> setConfiguration(int configurationValue);

  /// Resets the device. Tail same as [setConfiguration] (in-flight
  /// finalized as the invalidated category, never hangs — when the
  /// system does not retire in-flight transfers, the backend must
  /// synthesize finalization). The Windows backend must reject with
  /// [UsbUnsupportedException].
  Future<void> reset();

  /// Detaches the kernel driver bound to an interface. Meaningful only
  /// on the Linux backend; other platforms are a no-op success.
  Future<void> detachKernelDriver(int interfaceNumber);

  /// Rebinds the kernel driver. Platform split same as
  /// [detachKernelDriver].
  ///
  /// Linux: EBUSY's three meanings share one code (already bound / this
  /// fd holds the claim / another fd holds the claim) → mapped to
  /// idempotent success — the claim-held shape is a silent no-op; a true
  /// rebind requires a release first.
  Future<void> attachKernelDriver(int interfaceNumber);

  /// Device-level control transfer (IN): reads [length] bytes from the
  /// device. **The Windows backend must reject with
  /// [UsbUnsupportedException]** — device-level control transfers do not
  /// exist on WinUSB; use the interface level
  /// ([BackendInterfaceHandle]).
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  });

  /// Device-level control transfer (OUT): sends [data] (nullable = zero
  /// data stage), returns the ACKed byte count. Windows limitation same
  /// as [controlTransferIn].
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  });

  /// Raw descriptor direct read (type + index) — the generic carrier for
  /// BOS / vendor-custom descriptors. Platform landing: the Windows
  /// backend via a parent-hub ioctl ([timeout] ignored); the macOS /
  /// Linux backends' **standard descriptors** (device index 0 /
  /// configuration) go through the OS cache (macOS = registry rebuild /
  /// `copyConfigurationBlob`; Linux = the usbfs node's `read(2)`
  /// kernel-cache blob — zero device round trips, [timeout] likewise has
  /// no device-IO semantics); the rest (non-zero-index device / string /
  /// BOS / vendor-custom) via ep0 control-transfer composition.
  ///
  /// Length rule: take the full declared length per type — BOS takes the
  /// header's `wTotalLength` (`bLength` is always 5, anchoring only the
  /// header itself, config-shaped); string / non-zero-index device /
  /// vendor-custom take `bLength` best-effort (illegal / out-of-bounds
  /// declarations = raw bytes passed up; this layer never throws).
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  });

  /// Cancels this handle's in-flight control transfers (device-level and
  /// interface-level sources alike) — close-tail orchestration (disposal
  /// step 1): the cancelled Futures end as
  /// `UsbTransferCancelledException` (platform primitives: macOS
  /// AbortPipeZero whole-pipe / Windows single-OVERLAPPED CancelIoEx /
  /// Linux per-URB DISCARDURB). The directional cancel of an interface
  /// release is built into the backend interface primitives, as are the
  /// invalidated tails of reset / setConfiguration — neither goes through
  /// this method.
  void cancelPendingControlTransfers();

  /// Claims an interface. Non-existent interface ends as
  /// [UsbNotFoundException], an occupied one as [UsbBusyException], a
  /// wrong Windows driver as [UsbIncompatibleDriverException] — all
  /// Future errors (driver enforcement happens at claim, not open).
  /// Async signature (the macOS claim chain runs on the control-plane
  /// helper isolate; Windows / Linux / fake keep synchronous FFI bodies
  /// under the aligned signature). [detachKernelDriver] = true: the
  /// Linux atomic path (`USBDEVFS_DISCONNECT_CLAIM`); other platforms
  /// ignore the flag.
  Future<BackendInterfaceHandle> claimInterface(
    int interfaceNumber, {
    bool detachKernelDriver = false,
  });

  /// Closes the fd / unregisters the per-device listener — the tail step
  /// of the core's close orchestration; the Finalizer's best-effort
  /// cleanup takes the same synchronous subset. Idempotent.
  void dispose();

  /// Completion signal for native resource release after [dispose]
  /// (awaited by the core's close orchestration). **macOS backend** =
  /// completion of the teardown queued into the control-plane helper
  /// (interface Close / device Close+Release) — under FIFO ordering,
  /// control-plane requests queued earlier finalize first; **Linux
  /// backend** = completion of the helper-queued close(fd) (same FIFO
  /// ordering; the kernel's async destroy has already drained the fd's
  /// URBs); **Windows backend** = completion of the teardown after the
  /// TP_IO in-flight records drain (with CancelIoEx's asynchronous
  /// retirement, late completions still arrive on the native callback —
  /// the callable must not be torn down before the drain; the
  /// disconnect-time never-completing face is force-closed via a bounded
  /// turn cap). Semantic guarantee: once this Future completes, the
  /// device node can be reopened. The Finalizer's best-effort path does
  /// not wait (process teardown — the OS reclaims).
  Future<void> get nativeReleased;
}

/// Backend handle of a claimed interface: alt setting, interface-level
/// control transfers, transfer submission and cancellation.
abstract interface class BackendInterfaceHandle {
  int get interfaceNumber;

  /// Queries the device-side current alt setting (issues IO over ep0).
  Future<int> queryAltSetting();

  /// Switches the alt setting. The in-flight-implies-Busy adjudication
  /// belongs to the core (a registry query); this primitive only makes
  /// the system call.
  Future<void> setAltSetting(int alternateSetting);

  /// Interface-level control transfer (IN) — **Windows's control-transfer
  /// carrier** (device-level does not exist on WinUSB). The WinUSB
  /// restriction (an interface recipient requires the interface number
  /// in wIndex's low byte) is validated by the backend.
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  });

  /// Interface-level control transfer (OUT). Semantics same as
  /// [controlTransferIn].
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  });

  /// Submits a bulk/interrupt IN transfer ([endpointAddress] includes
  /// the direction bit).
  ///
  /// - **never throws transfer errors synchronously**: any failure
  ///   (including submit-syscall failures like ENOMEM) is finalized
  ///   asynchronously via [onCompleted] as [BackendTransferError.other];
  /// - **return value = acceptance signal**: `true` = accepted
  ///   (in-system or under the backend's completion responsibility —
  ///   pre-pump queuing counts); `false` = the submit system call
  ///   failed — the completion callback **must still** be delivered
  ///   asynchronously (disconnect codes → disconnected, ENOMEM-style
  ///   unknowns → other), but the core takes no FIFO slot for it;
  /// - [buffer] is core-provided native memory the OS reads / writes
  ///   directly — data movement (owned copy exactly once, partialData
  ///   always copied) belongs to the core; the backend moves [length]
  ///   bytes only;
  /// - [timeout] (kernel-timeout carrier) is **macOS bulk only**; others
  ///   ignore it — the convenience-layer timeout is a core Timer +
  ///   [cancelTransfer], first trigger wins;
  /// - [transferId] is the core registry key, echoed by the completion;
  ///   [endpointType] routes the URB type (Linux usbfs fills
  ///   `USBDEVFS_URB_TYPE_*`; macOS / Windows ignore it; control / iso
  ///   never reach this seam);
  /// - FIFO constrains only transfers that truly entered the system (the core reorders; deliver timing as it happens).
  bool submitIn({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  });

  /// Submits a bulk/interrupt OUT transfer. Semantics same as
  /// [submitIn]; [length] = 0 means ZLP (the bulk-termination carrier —
  /// the public `submitZlp` and the sink's
  /// `terminateWithZeroLengthPacket` express it here; the public layer's
  /// zero-length rejection is a core-side simulation that never reaches
  /// the backend).
  bool submitOut({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  });

  /// Endpoint-level cancel (the carrier of the public `cancelAll`:
  /// `AbortPipe` / `WinUsb_AbortPipe` / per-URB `DISCARDURB`): every
  /// member of the endpoint's in-flight set at call time is finalized
  /// with a [BackendTransferError.cancelled] completion — **snapshot
  /// semantics** (later submissions are unaffected and delivered as
  /// usual).
  void cancelEndpoint(int endpointAddress);

  /// Single-transfer cancel (the convenience-layer timeout carrier:
  /// Windows `CancelIoEx` / Linux single-URB `DISCARDURB`). macOS bulk
  /// needs none of this (the TO variant is a kernel timeout) and macOS
  /// interrupt uses endpoint-level cancel + exclusivity — the macOS
  /// backend may implement it as a no-op.
  void cancelTransfer(int transferId);

  /// Abandons an in-flight record after a synthesized settlement
  /// (disconnect batch or convenience-layer timeout backstop): the
  /// record leaves the backend's in-flight table without waiting for
  /// its real completion callback, so drain predicates (deferred
  /// interface release / group teardown) are no longer held hostage by
  /// a transfer the driver may never complete (Windows disconnect:
  /// once WinUSB accepts a submission, no completion or cancel
  /// primitive ever settles it). Native-memory discipline is
  /// unchanged: a late real callback still reclaims what it always
  /// reclaimed; one that never arrives leaks boundedly, per in-flight
  /// record (the same trade the control plane already makes). Platforms
  /// whose kernel always settles cancels (macOS / Linux): a no-op.
  void abandonTransfer(int transferId);

  /// Clears an endpoint STALL — a dedicated platform primitive
  /// (`ClearPipeStallBothEnds` / `WinUsb_ResetPipe` /
  /// `USBDEVFS_CLEAR_HALT`: pipe-level halt clearing + data toggle
  /// reset, not a bare CLEAR_FEATURE control request). The "prefer no
  /// in-flight transfers" advice lives in the public docs; the library
  /// does not intercept. Async signature (macOS goes through the
  /// control-plane helper isolate; other backends follow the signature).
  Future<void> clearHalt(int endpointAddress);

  /// Returns the interface (the system-call part — `RELEASEINTERFACE` /
  /// interface close). The tail orchestration (cancelAll, waiting for
  /// finalization, freeze-on-initiation) belongs to the core; release
  /// errors in the disconnect scenario are silently absorbed by the
  /// core — the backend throws truthfully.
  void release();

  /// Completion signal for the system-side return after [release] (the
  /// interface-level native release face). **macOS backend** =
  /// completion of the interface Close/Release queued into the
  /// control-plane helper (per-device sharded queue — sharded FIFO
  /// ordering is what closes "once release completes, the same interface
  /// number can be re-claimed"); **Windows backend** = completion of the
  /// WinUSB group's drain-teardown; **Linux backend** = completion of
  /// the helper-queued RELEASEINTERFACE (same FIFO closure); **fake** =
  /// an already-complete Future (synchronous release). The core's
  /// release orchestration awaits it.
  Future<void> get nativeReleased;
}

// ---------------------------------------------------------------------------
// Injection points — @visibleForTesting; production code must not touch.
// ---------------------------------------------------------------------------

UsbBackend? _injectedBackend;
UsbBackend? _activeBackend;
bool _backendStarted = false;

/// Injects a debug / fake backend.
///
/// Timing enforcement: injection must complete **before the first API
/// use** (before lazy startup) — injecting after the library's event
/// machinery has lazily initialized throws [StateError]. Switching
/// backends goes through [resetBackend].
@visibleForTesting
set debugBackend(UsbBackend? backend) {
  if (_backendStarted) {
    throw StateError(
      'dusb: the library event machinery is already lazily initialized; '
      'a backend can no longer be injected — injection must complete '
      'before the first API use; to switch backends, call resetBackend() '
      'first',
    );
  }
  _injectedBackend = backend;
}

/// Tears down the registered backend and its event machinery, allowing
/// another injection — how multi-script fake switching is expressed
/// within one test isolate. Back to virgin state (clears the injection
/// and the start mark): before startup it clears a non-effective
/// injection; after startup the active backend's [UsbBackend.dispose] is
/// synchronously torn down. Idempotent.
@visibleForTesting
void resetBackend() {
  final active = _activeBackend;
  _injectedBackend = null;
  _activeBackend = null;
  _backendStarted = false;
  _transferIdCounter = 0; // deterministic scripted-step addressing
  active?.dispose();
}

int _transferIdCounter = 0;

/// Core registry primary key allocation.
///
/// Process-global monotonic — the uniqueness domain is the **entire
/// active backend** (completion dispatch looks up by id; multiple handles
/// share one backend dispatch table), starting from 1 (the refcon carries
/// the id in pointer form — 0 would be ambiguous with the null pointer).
/// Tests reset it via [resetBackend] for deterministic ordering.
int allocateTransferId() => ++_transferIdCounter;

/// The core's lazy startup entry (not public API; "first API use" = the
/// first call of this function — that is the enforcement criterion).
/// Public entries (`listDevices` / `watchDevices` / …) obtain the active
/// backend through here first.
///
/// Backend selection: injection first, otherwise the platform's real
/// backend.
UsbBackend ensureBackend() {
  if (_backendStarted) return _activeBackend!;
  final injected = _injectedBackend;
  if (injected != null) {
    _activeBackend = injected;
  } else {
    _activeBackend = _createPlatformBackend();
  }
  _backendStarted = true;
  return _activeBackend!;
}

/// Platform real-backend factory (IOKit / WinUSB / usbfs dispatched by
/// the host OS at runtime).
///
/// Dispatch uses runtime `Platform.isXxx` rather than conditional imports
/// — the platform FFI bindings' `DynamicLibrary.open` calls are all
/// top-level lazy evaluations, so non-target platforms never trigger
/// them. **Android** dispatches to the Linux backend for reuse (Android
/// = a supported subset of Linux usbfs; FFI all through
/// `DynamicLibrary.process()`, no bionic library-name adaptation).
/// Dispatch **always uses the real Platform** — test injection does not
/// affect it (prevents a macOS test host from loading Linux FFI by
/// mistake).
UsbBackend _createPlatformBackend() {
  if (Platform.isMacOS) return createMacOsBackend();
  if (Platform.isWindows) return createWindowsBackend();
  if (Platform.isLinux || Platform.isAndroid) return createLinuxBackend();
  throw UnsupportedError(
    'dusb supports macOS / Windows / Linux / Android (fromFd subset) only',
  );
}

// ---------------------------------------------------------------------------
// Android gating: the desktop faces (enumeration / hotplug / listBuses)
// are purely rejected.
// ---------------------------------------------------------------------------

bool _debugAndroidHost = false;

/// Android-host detection: the real `Platform.isAndroid` plus test
/// injection ([debugAndroidHost] — host simulation for the rejection
/// face / backend-depth regression). **Affects only the rejection guards
/// and the Linux backend depth**, not [_createPlatformBackend]'s
/// dispatch (dispatch always uses the real Platform).
bool isAndroidHost() => Platform.isAndroid || _debugAndroidHost;

/// Test-simulated Android host (rejection-face regression; teardown must
/// reset).
@visibleForTesting
set debugAndroidHost(bool value) {
  _debugAndroidHost = value;
}

/// The rejection message for Android's desktop faces (shared by the
/// public layer and the backend depth): device discovery belongs to the
/// app-layer UsbManager; the library provides only the fromFd seam (the
/// permission bridge deliberately stays in the app layer).
String androidUnsupportedFaceMessage(String what) =>
    'dusb: $what is unsupported on Android — device discovery / '
    'permissions belong to the app layer '
    '(android.hardware.usb.UsbManager; the fd comes from '
    'UsbDeviceConnection.getFileDescriptor()); on Android the library '
    'provides only the UsbDeviceHandle.openFromFd(fd) seam (full-chain '
    'demo: example/android_fromfd/)';

/// The public layer's Android rejection guard: on an Android host it
/// throws [UnsupportedError] (inside an async body → a Future error)
/// plus a one-shot debug hint. The backend layer carries further depth
/// guards (three Linux-backend members, same message).
void guardAndroidUnsupportedFace(String what) {
  if (!isAndroidHost()) return;
  hintAndroidFaceRejected();
  throw UnsupportedError(androidUnsupportedFaceMessage(what));
}
