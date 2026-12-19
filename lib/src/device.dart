/// Enumeration, device identity, and opened handles.
///
/// Object chain: `UsbDevice` → `open()` → `UsbDeviceHandle` →
/// `claimInterface()` → [UsbInterface] → `endpoint()` → endpoints.
library;

import 'dart:typed_data';

import 'descriptors.dart';
import 'handle.dart' show openFromFdImpl;
import 'interface.dart';
import 'selector.dart';
import 'transfer.dart';

/// A platform-native stable identity: Linux bus+addr, Windows DevInst,
/// macOS registry entry ID. The hotplug detach event carries only this.
abstract base class UsbDeviceId {
  const UsbDeviceId();

  /// Physical port path (root hub down to the device), stable across
  /// replugs — replugging into another port changes the chain.
  List<int> get portChain;

  /// Equal within one physical attach session — **re-enumeration
  /// excepted**: macOS setConfiguration / reset and Windows driver
  /// rebinding destroy and rebuild the device object, changing the id
  /// (Linux reset may also change devnum); treat alternation events /
  /// a fresh `listDevices()` as session boundaries. Equality across
  /// replug sessions is best effort — don't compare ids across
  /// sessions (macOS ids always differ; Windows ones are runtime
  /// handles; Linux bus+addr may collide through slot reuse). What is
  /// stable across replugs is the [portChain] port identity, not the
  /// device identity.
  @override
  bool operator ==(Object other);

  @override
  int get hashCode;

  @override
  String toString() => 'UsbDeviceId(${portChain.join('.')})';
}

/// Interface summary before opening (current active configuration;
/// best effort — see [UsbDevice.interfaces]).
final class UsbInterfaceSummary {
  const UsbInterfaceSummary({
    required this.interfaceNumber,
    required this.interfaceClass,
    required this.interfaceSubclass,
    required this.interfaceProtocol,
    this.interfaceString,
  });

  final int interfaceNumber;
  final int interfaceClass;
  final int interfaceSubclass;
  final int interfaceProtocol;

  /// Interface string (iInterface): OS cache on macOS / Linux; on
  /// Windows, the usbccgp child-node cache — null for non-composite
  /// devices, uncached, or unprovided.
  final String? interfaceString;
}

/// A USB device from enumeration: identity plus OS-cached info; holds
/// no device resources and needs no release.
abstract class UsbDevice {
  const UsbDevice();

  /// Device identity, stable across enumerations.
  UsbDeviceId get id;

  /// Device address (host-controller assigned, 1–127; `0` =
  /// unavailable). Same source as the device number shown by
  /// libusb-based lsusb tools, for cross-tool comparison. No numeric
  /// `busNumber` is provided (Windows has no real bus number; Linux
  /// exposes one via [UsbLinuxBusInfo.busnum]).
  int get deviceAddress;

  /// Platform-native identifier of the device's bus.
  ///
  /// **Same domain and shape as [UsbBusInfo.busId]** — a join key:
  /// `buses.where((b) => b.busId == d.busId)`. Sources reuse
  /// enumeration-time data (zero extra IO): Linux = sysfs `busnum`
  /// zero-padded to three digits; macOS = locationID's top two hex
  /// digits; Windows = the LocationPaths topology prefix.
  ///
  /// `null` = unavailable, never fabricated (the Windows ACPI-root
  /// shape is a known occurrence); null does not participate in
  /// joins — filter it out first.
  String? get busId;

  int get vendorId;
  int get productId;

  /// bDeviceClass (`0` = declared per interface).
  int get deviceClass;
  int get deviceSubclass;
  int get deviceProtocol;

  /// bcdUSB, e.g. `0x0200`.
  int get usbVersion;

  /// bcdDevice, the firmware version.
  int get deviceVersion;

  UsbSpeed get speed;

  /// Current function-driver name, **non-null only on Windows**
  /// (returned verbatim from the registry: service names like
  /// `WinUSB` / `usbccgp` / `HidUsb` / `USBSTOR`; compare
  /// case-insensitively); always null on macOS / Linux, where kernel
  /// drivers are an interface-level, post-open concept. Enforcement
  /// of driver compatibility happens at claim, not open: on Windows
  /// a wrong or half-installed driver fails with
  /// [UsbIncompatibleDriverException] — read this field beforehand
  /// for early decisions (UI / logging) at your own discretion.
  String? get driver;

  // String triple-state: getters are **synchronous, never throw, may
  // be null**; the query family is **asynchronous with error and
  // timeout semantics**. The dividing line is not "cache vs IO" — a
  // Windows getter's first access may issue platform-synchronous IO
  // (a fast hub-ioctl path, memoized afterwards). null does not mean
  // "absent" — use the queries to confirm or to get error typing.

  /// Serial number (best effort, synchronous, never throws): OS cache
  /// on macOS / Linux; an enumeration-time eager read on Windows with
  /// a first-access direct-read fallback. A null fallback is not
  /// retried — confirm via [querySerialNumberString].
  String? get serialNumber;

  /// Manufacturer name (best effort, synchronous, never throws): OS
  /// cache on macOS / Linux; one first-access hub-ioctl read on
  /// Windows, memoized afterwards, null not retried. Confirm via
  /// [queryManufacturerString].
  String? get manufacturer;

  /// OS-cached product name; null when uncached.
  String? get product;

  /// Fetches the manufacturer string on demand (issuing a control
  /// transfer when needed). null = the device provides none.
  ///
  /// Platform carriers: macOS / Linux via a temporarily opened
  /// device-level ep0 (the temporary handle coexists with yours);
  /// Windows via a parent-hub ioctl (no open, no claim — this query
  /// never produces `UsbBusyException` /
  /// `UsbIncompatibleDriverException` on Windows). Device removal
  /// during the query ends with `UsbDisconnectedException`; malformed
  /// device-side descriptors end with `UsbUnknownException` (device
  /// data problem, distinct from transfer failures such as STALL,
  /// which pass through).
  Future<String?> queryManufacturerString({Duration? timeout});

  /// Fetches the product string on demand. null = the device provides
  /// none; carriers and error typing (malformed included) as in
  /// [queryManufacturerString].
  Future<String?> queryProductString({Duration? timeout});

  /// Fetches the serial-number string on demand. null = the device
  /// provides none; carriers and error typing as in
  /// [queryManufacturerString].
  Future<String?> querySerialNumberString({Duration? timeout});

  /// Fetches an interface string (the iInterface target of
  /// [interfaceNumber]; issues a control transfer when needed).
  /// `null` is **strictly reserved** for "interface exists,
  /// iInterface = 0" (no IO; judged on the interface descriptor,
  /// not the device descriptor's iXxx as the query*String trio).
  /// Outcomes: interface absent / unconfigured →
  /// `UsbNotFoundException`; config mismatch / malformed →
  /// `UsbUnknownException`; removal → `UsbDisconnectedException`.
  /// Carriers: macOS / Linux via a temporarily opened ep0 ([timeout]
  /// covers the whole flow); Windows via a parent-hub ioctl
  /// ([timeout] ignored; [interfaces] cache null for non-composites).
  Future<String?> queryInterfaceString(
    int interfaceNumber, {
    Duration? timeout,
  });

  /// Interface summaries (current active configuration, best effort,
  /// synchronous, never throws): OS-cached interface faces on macOS /
  /// Linux; on Windows a one-time first-access parse of the active
  /// config descriptor via a parent-hub ioctl (memoized afterwards;
  /// usbccgp composite devices additionally fill in child-node cached
  /// strings), an empty list on failure. The Windows cold first
  /// access costs sub-millisecond for single-interface families and
  /// at most ~4.4 ms for heavy composite devices (microseconds once
  /// memoized) — touch it from a background isolate if UI-frame
  /// sensitive. The full descriptor tree (all configurations / alt
  /// settings / endpoints) is only available after [open].
  List<UsbInterfaceSummary> get interfaces;

  /// Whether this device matches [selector] (non-null fields AND;
  /// the class triple hits when the device level or any single
  /// interface level matches in full — see [UsbDeviceSelector]).
  ///
  /// String fields use the best-effort getter semantics: a selector's
  /// `serialNumber` never matches a null getter — confirm with
  /// `querySerialNumberString` first.
  bool matches(UsbDeviceSelector selector);

  /// Opens the device for IO.
  ///
  /// - Device already detached → [UsbDisconnectedException];
  /// - Insufficient permissions (no `/dev/bus/usb` access on Linux) →
  ///   [UsbPermissionDeniedException].
  Future<UsbDeviceHandle> open();
}

/// An opened device handle: descriptor caches plus
/// configuration / control / claim entry points.
abstract class UsbDeviceHandle {
  /// Builds a device handle from an **already-open usbfs file
  /// descriptor**. Two beneficiaries: **Android** (device discovery
  /// and permissions belong to the app layer's
  /// `android.hardware.usb.UsbManager`; the fd comes from
  /// `UsbDeviceConnection.getFileDescriptor()` — see
  /// `example/android_fromfd/`) and **Linux desktop sandboxes**
  /// (fds opened by Flatpak / xdg-desktop-portal agents).
  ///
  /// - **fd takeover**: a handover — this handle exclusively owns
  ///   the fd and [close] closes it; the caller **must not** use or
  ///   close it afterwards. Adopting the same fd twice is a caller
  ///   error (once the fd number is reused, a second close can hit
  ///   an unrelated resource).
  /// - Construction is asynchronous with **errors from the
  ///   completion side**: invalid / non-usbfs fd or malformed
  ///   descriptor tree → `UsbUnknownException`; negative fd →
  ///   `ArgumentError`; macOS / Windows → `UnsupportedError`.
  /// - [speed] is a **construction-time snapshot** (the
  ///   `USBDEVFS_GET_SPEED` ioctl; Linux ≥ v6.3, older kernels'
  ///   `ENOTTY` → [UsbSpeed.unknown]) — same semantics as
  ///   `UsbDevice.speed`.
  /// - Disconnect settles in **two phases** (no hotplug involved):
  ///   transfers **in flight at the unplug instant** complete with
  ///   link-error codes (`UsbFaultException`); **new submissions
  ///   after** are rejected with `-ENODEV`
  ///   (`UsbTransferDisconnectedException`). Treat both as "the
  ///   device may be gone" — verify with a further submission or
  ///   [close].
  /// - On Android this is the only way in (enumeration /
  ///   `watchDevices` / `listBuses` all unsupported).
  static Future<UsbDeviceHandle> openFromFd(int fd) => openFromFdImpl(fd);

  /// The device descriptor cached at open time (no IO).
  UsbDeviceDescriptor get deviceDescriptor;

  /// The device's connection speed — the enumeration-time snapshot of
  /// the device view this handle was opened from (no IO; reset /
  /// setConfiguration keep returning the old value — they invalidate
  /// IO, not snapshot data). [UsbSpeed.unknown] = unavailable (no
  /// fabricated tier). A reconnected device is a **new device with a
  /// new handle**; no "current speed" semantics. `StateError` after
  /// close. `openFromFd` handles carry the same semantics from their
  /// construction-time ioctl — both paths are snapshots, never
  /// per-call realtime lookups.
  UsbSpeed get speed;

  /// The descriptor tree of all configurations (no IO).
  List<UsbConfigurationDescriptor> get configurations;

  /// The configurationValue now in effect; `0` = unconfigured.
  int get activeConfigurationNumber;

  /// Selects a configuration (`0` = deconfigure). Windows:
  /// unsupported ([UsbUnsupportedException]). macOS requires an
  /// exclusive open, no claimed interfaces — violations
  /// (system-wide; the calling handle exempt) end with
  /// [UsbBusyException] — and trigger a re-enumeration: in-flight
  /// transfers and new submits end with
  /// `UsbTransferInvalidatedException`, device-level operations with
  /// `UsbHandleInvalidatedException`, plus a `Disconnected`+
  /// `Connected` event pair (self-induced, like a real replug).
  /// **This handle's IO is invalidated** (macOS / Linux alike):
  /// re-`listDevices()` + `open()` (`openFromFd`: fresh fd). What is
  /// invalidated is IO, not the reclamation duty — still [close].
  Future<void> setConfiguration(int configurationValue);

  /// Resets the device. Windows: unsupported. In-flight transfers at
  /// the reset moment end with [UsbTransferInvalidatedException] and
  /// device-level operations with [UsbHandleInvalidatedException] —
  /// structurally like disconnect but **a distinct type**: the reset
  /// is caller-induced, the device is usually still present, and
  /// **no hotplug event pair** is produced (don't wait for a
  /// Connected). Never hangs. Afterwards **this handle is
  /// invalidated** (a deliberately conservative uniform choice) —
  /// recover by re-`listDevices()` + `open()` (`openFromFd` handles:
  /// fresh fd + [openFromFd]); invalidated is IO capability, not the
  /// reclamation duty — still [close] this handle.
  Future<void> reset();

  /// Detaches the kernel driver bound to an interface (Linux; an
  /// idempotent success when nothing is bound). Only meaningful on
  /// Linux; a no-op success elsewhere.
  Future<void> detachKernelDriver(int interfaceNumber);

  /// Re-attaches the kernel driver. Only meaningful on Linux; a
  /// no-op success elsewhere.
  ///
  /// Linux note: attaching while an interface is held by a claim
  /// (yours or another handle's) is an **idempotent no-op success**
  /// (the kernel answers already-bound and claimed with the same
  /// EBUSY) — a true re-bind requires releasing first. Since the
  /// release of a detach-claimed interface re-binds automatically
  /// (best effort), an explicit attach afterwards is usually
  /// unnecessary (and harmlessly idempotent).
  Future<void> attachKernelDriver(int interfaceNumber);

  /// Control transfer (IN): reads [length] bytes from the device.
  /// [timeout] is required: expiry ends the Future with
  /// `UsbControlTimeoutException`; explicit null = no deadline (a
  /// device NAKing the status stage keeps it pending until
  /// disconnect — prefer a finite value); `Duration.zero` = immediate
  /// timeout. The only cancellation surface for an untimed control
  /// transfer is [close] (or release, interface-level), settling with
  /// `UsbTransferCancelledException` (`cancelAll` does not cover ep0)
  /// at the cost of a full session rebuild. The full catch surface
  /// for failures is `UsbControlException`. Windows: **device-level
  /// control transfers do not exist under WinUSB** — use the
  /// same-shaped [UsbInterface] methods instead.
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    required Duration? timeout,
  });

  /// Control transfer (OUT): sends [data] to the device (null = no
  /// data stage), returning the ACKed byte count. Windows limitation
  /// as in [controlTransferIn]; [timeout] semantics the same
  /// (required; explicit null = no deadline).
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    required Duration? timeout,
  });

  /// Reads a raw descriptor directly (type + index), for BOS and
  /// vendor-defined descriptors and the like.
  ///
  /// Windows: completed via a parent-hub ioctl — [timeout] is
  /// ignored and will not wake a suspended device.
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  });

  /// Fetches a string descriptor (the index comes from the
  /// `*StringIndex` / `stringIndex` fields of the descriptors).
  ///
  /// A malformed string descriptor from the device ends with
  /// [UsbInvalidDescriptorException] (a device-side data problem,
  /// distinct from transfer failures; the query family keeps
  /// malformed responses as `UsbUnknownException` — deliberately
  /// typed apart). Windows: completed via a parent-hub ioctl —
  /// [timeout] is ignored and will not wake a suspended device (same
  /// limitation as [getDescriptor]).
  Future<String> getStringDescriptor(
    int stringIndex, {
    int language = 0x0409,
    Duration? timeout,
  });

  /// Enumerates the LANGIDs supported by the string descriptors:
  /// reads string descriptor zero (wValue `0x0300`, wIndex always 0 —
  /// index 0 is the LANGID query, not a string; hence
  /// [getStringDescriptor] rejects 0) and parses the list (e.g.
  /// `[0x0409]` — most devices support only US English).
  ///
  /// Carried by [getDescriptor] (`type 3, index 0, language 0`) —
  /// same platform limitations (Windows: parent-hub ioctl, [timeout]
  /// ignored). Order = the device's in-descriptor order; an empty
  /// list = zero LANGIDs declared (rare but legal). Malformed
  /// descriptors end with [UsbInvalidDescriptorException].
  Future<List<int>> getStringDescriptorSupportedLanguages({Duration? timeout});

  /// Claims an interface (exclusive to this process).
  ///
  /// - Interface absent → [UsbNotFoundException];
  /// - Busy (another process or a kernel driver) →
  ///   [UsbBusyException];
  /// - Windows: wrong or incompletely installed driver →
  ///   [UsbIncompatibleDriverException] (carrying the driver name
  ///   and repair hints).
  Future<UsbInterface> claimInterface(int interfaceNumber);

  /// Detaches the kernel driver and claims, atomically. Only Linux
  /// has a real detach; elsewhere identical to [claimInterface].
  ///
  /// Interfaces claimed through this entry re-bind the kernel driver
  /// automatically on [UsbInterface.release] (best effort) — a
  /// subsequent plain [claimInterface] on that interface then meets
  /// [UsbBusyException] (see the note on [attachKernelDriver]).
  Future<UsbInterface> detachAndClaimInterface(int interfaceNumber);

  /// Interfaces currently claimed by this handle (no IO; order not
  /// guaranteed — sort as needed).
  ///
  /// Use it to check before claiming a control-transfer carrier:
  /// re-claiming an interface you already hold fails with
  /// [UsbBusyException] (deliberate leak protection — it does not
  /// distinguish "someone else holds it" from "you do"), so a recipe
  /// that skips this getter misjudges self-held interfaces as
  /// unavailable. Also usable for resource coordination among
  /// helpers.
  List<UsbInterface> get claimedInterfaces;

  /// Leases a buffer from this handle's pool — **the canonical entry
  /// point** (the pool is anchored to the handle: it keeps serving
  /// after an interface `release()`; [UsbEndpoint.allocateBuffer] is
  /// a convenience forward). Semantics as on the endpoint side:
  /// comparatively expensive, allocate once and reuse.
  UsbBuffer allocateBuffer(int length);

  /// Pool state snapshot (runtime observability for long-lived
  /// processes: unreturned count / pool bytes / free slots — leak
  /// watching without waiting for the close postmortem).
  UsbBufferStats get bufferStats;

  /// Full teardown: closes the handle and reclaims every associated
  /// resource. With [UsbInterface.release] this forms the two-level
  /// explicit contract — the handle-level single reclamation point;
  /// pool memory is reclaimed only here, as a whole.
  ///
  /// **No preconditions** (the kernel drops claims on close, all
  /// platforms); **idempotent** (a second call returns an
  /// already-completed Future, never displacing an in-flight original
  /// exception). Disposal order:
  ///
  /// 1. The equivalent of `cancelAll()` on every endpoint, waiting
  ///    for settlement — live streams end with
  ///    [UsbTransferCancelledException], sink flushes fail the same
  ///    way; in-flight control-class device-level operations (this
  ///    class's and the interface's control/alt members) are
  ///    cancelled and waited on the same way;
  /// 2. Reclaim the buffer pool (Debug mode reports unreturned
  ///    buffers here);
  /// 3. Close the fd / unregister the Windows per-device listener;
  /// 4. Tear down the in-flight transfer registry.
  ///
  /// - **Frozen from the first call**: afterwards, submit-family
  ///   calls never reach the system and settle with
  ///   [UsbTransferCancelledException]; every other use throws
  ///   `StateError` synchronously (the idempotent second close
  ///   excepted);
  /// - Cleanup errors during disconnect are silently ignored;
  /// - After [reset] still callable and still required;
  /// - A forgotten close gets a best-effort synchronous subset from a
  ///   finalizer (pool reclamation excluded) — not guaranteed to run.
  Future<void> close();
}
