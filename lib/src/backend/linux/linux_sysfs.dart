/// Linux sysfs enumeration probe shared by `listDevices()` and hotplug add
/// events (single source of truth for key sets and view assembly), plus the
/// bus-lane probe behind `listBuses()`.
///
/// Pure dart:io text reads, no FFI: sysfs attributes are world-readable,
/// and [sysfsRoot] is injectable so pure-logic tests build a fake sysfs
/// tree on a temp directory and run on all three OSes.
///
/// Root-hub exclusion is structural via entry names: device entries are
/// `N-P[.P...]`, interface entries `N-P:C.I` (contain `:`), root hubs
/// `usbN` (no `-`); [isUsbDeviceEntry] excludes the latter two without any
/// attribute predicate.
library;

import 'dart:io';

import 'package:meta/meta.dart';

import '../../backend.dart';
import '../../bus.dart';
import '../../descriptors.dart';
import '../../device.dart';

/// sysfs enumeration root (bus view — a symlink layer into /sys/devices).
const String sysfsBusUsbRoot = '/sys/bus/usb/devices';

/// Whether the entry name is a **device** entry (enumeration target).
///
/// Excludes interface entries (`N-P:C.I` — contain `:`) and root hubs
/// (`usbN`); a digit-first name containing `-` is a device.
bool isUsbDeviceEntry(String name) {
  if (name.isEmpty || name.contains(':')) return false;
  final first = name.codeUnitAt(0);
  if (first < 0x30 || first > 0x39) {
    return false; // non-digit first char (usbN etc.)
  }
  return name.contains('-');
}

/// File-system entry path → entry name (basename, splitting both `/` and `\`).
///
/// Production always sees `/`, but injected-root tests run on all three
/// OSes and Windows `listSync()` returns `\`-separated paths, so splitting
/// only on `/` would miss the name. Kernel-generated entry names contain no
/// separators, so the split is unambiguous.
String fsEntryName(String path) => path.split(RegExp(r'[\\/]')).last;

/// Sysfs probe of one device ([deviceDir] = full device directory path,
/// [entryName] = entry name). Missing key fields (busnum / devnum /
/// devpath / idVendor / idProduct) → null (skip the entry).
///
/// Top-level [FileSystemException] → null: the device directory may vanish
/// between attribute reads and interface listing (enumeration race). Null
/// skip aligns with the missing-key bucket so neither list nor uevent-add
/// ever sees a "present but interface-less" phantom view. All other fs
/// reads already catch their own exceptions via [_readRaw]; this wrapper
/// covers the listSync and any future fs operation.
BackendDeviceInfo? probeSysfsUsbDevice(String deviceDir, String entryName) {
  try {
    return _probeSysfsUsbDevice(deviceDir, entryName);
  } on FileSystemException {
    return null; // enumeration race: directory is vanishing
  }
}

BackendDeviceInfo? _probeSysfsUsbDevice(String deviceDir, String entryName) {
  final busnum = _readInt(deviceDir, 'busnum');
  final devnum = _readInt(deviceDir, 'devnum');
  final devpath = _readTrimmed(deviceDir, 'devpath');
  final vendorId = _readInt(deviceDir, 'idVendor', radix: 16);
  final productId = _readInt(deviceDir, 'idProduct', radix: 16);
  if (busnum == null ||
      devnum == null ||
      devpath == null ||
      vendorId == null ||
      productId == null) {
    return null;
  }

  // Active configuration (decimal text; **empty string when
  // unconfigured** — treated as 0). 0 means no interface face.
  final activeConfig = _readInt(deviceDir, 'bConfigurationValue') ?? 0;

  return LinuxBackendDeviceInfo(
    // nativeKey = bus << 8 | addr (stable within an insertion session; may
    // collide across reconnections).
    id: BackendDeviceId(
      portChain: parseDevpath(devpath),
      nativeKey: (busnum << 8) | devnum,
    ),
    deviceAddress: devnum,
    vendorId: vendorId,
    productId: productId,
    deviceClass: _readInt(deviceDir, 'bDeviceClass', radix: 16) ?? 0,
    deviceSubclass: _readInt(deviceDir, 'bDeviceSubClass', radix: 16) ?? 0,
    deviceProtocol: _readInt(deviceDir, 'bDeviceProtocol', radix: 16) ?? 0,
    usbVersion:
        parseSysfsVersion(_readTrimmed(deviceDir, 'version') ?? '') ?? 0,
    deviceVersion: _readInt(deviceDir, 'bcdDevice', radix: 16) ?? 0,
    speed: mapSysfsSpeed(_readTrimmed(deviceDir, 'speed')),
    // Device-side busId: reuses the busnum already read above; derived by
    // the same [sysfsBusId] as the bus lane (constructive join guarantee).
    busId: sysfsBusId(busnum),
    // driver is always null on Linux (kernel drivers are an
    // interface-level concept here; only Windows reports a driver).
    serialNumber: _readTrimmed(deviceDir, 'serial'),
    manufacturer: _readTrimmed(deviceDir, 'manufacturer'),
    product: _readTrimmed(deviceDir, 'product'),
    interfaces: probeSysfsInterfaces(deviceDir, entryName, activeConfig),
    // sysfsPath/busnum reuse values already read above; deviceDir is the
    // real path obtained by enumeration.
    sysfsPath: deviceDir,
    busnum: busnum,
  );
}

/// Interface summary: interface subdirectories under the device directory
/// (name = `entryName:C.I`, C = owning configuration value) filtered to the
/// **currently active configuration**. Unconfigured (0) → empty list.
///
/// Output sorted ascending by `bInterfaceNumber`: readdir order is not
/// numeric order, and for numbers ≥ 10 the name's lexicographic order
/// differs. Numbers are unique within a configuration, so the sort is
/// unambiguous.
List<UsbInterfaceSummary> probeSysfsInterfaces(
  String deviceDir,
  String entryName,
  int activeConfig,
) {
  if (activeConfig == 0) return const [];
  final prefix = '$entryName:';
  final out = <UsbInterfaceSummary>[];
  Directory(deviceDir).listSync().forEach((entry) {
    // Derive the entry name by path segments (fsEntryName also handles
    // the `\` form Windows tests produce).
    final name = fsEntryName(entry.path);
    // Shape `4-3:1.0`: the configuration value is the first segment after
    // `:` (same text form as bConfigurationValue, so string compare works).
    if (!name.startsWith(prefix)) return;
    final rest = name.substring(prefix.length);
    final colon = rest.indexOf('.');
    if (colon <= 0) return;
    if (rest.substring(0, colon) != activeConfig.toString()) return;
    final dir = entry.path;
    final number = _readInt(dir, 'bInterfaceNumber', radix: 16);
    if (number == null) return;
    out.add(
      UsbInterfaceSummary(
        interfaceNumber: number,
        interfaceClass: _readInt(dir, 'bInterfaceClass', radix: 16) ?? 0,
        interfaceSubclass: _readInt(dir, 'bInterfaceSubClass', radix: 16) ?? 0,
        interfaceProtocol: _readInt(dir, 'bInterfaceProtocol', radix: 16) ?? 0,
        interfaceString: _readTrimmed(dir, 'interface'),
      ),
    );
  });
  out.sort((a, b) => a.interfaceNumber.compareTo(b.interfaceNumber));
  return out;
}

/// `devpath` attribute (`1.2.3` port-chain text; `0` for root hubs) →
/// portChain. Empty string / non-numeric segment → [] (defensive only).
List<int> parseDevpath(String devpath) {
  if (devpath.isEmpty || devpath == '0') return const [];
  final out = <int>[];
  for (final seg in devpath.split('.')) {
    final n = int.tryParse(seg);
    if (n == null) return const [];
    out.add(n);
  }
  return out;
}

/// sysfs `speed` attribute (Mbit/s text) → [UsbSpeed].
///
/// Values follow the kernel's usb_decode_speed (1.5 / 12 / 480 / 5000 /
/// 10000 / 20000 / 40000); 10 Gbps and above map to SuperSpeedPlus.
/// Missing / unknown → unknown (never invented).
UsbSpeed mapSysfsSpeed(String? text) => switch (text) {
  '1.5' => UsbSpeed.low,
  '12' => UsbSpeed.full,
  '480' => UsbSpeed.high,
  '5000' => UsbSpeed.superSpeed,
  '10000' || '20000' || '40000' => UsbSpeed.superSpeedPlus,
  _ => UsbSpeed.unknown,
};

/// sysfs `version` attribute (dotted hex like `2.00` / `3.10`) → bcdUSB
/// u16 (0x0200 / 0x0310). Non two-segment form or either byte outside the
/// u8 range → null (checked symmetrically on both halves).
int? parseSysfsVersion(String text) {
  final dot = text.indexOf('.');
  if (dot <= 0 || dot + 1 >= text.length) return null;
  final high = int.tryParse(text.substring(0, dot), radix: 16);
  final low = int.tryParse(text.substring(dot + 1), radix: 16);
  if (high == null || low == null || high > 0xff || low > 0xff) return null;
  return (high << 8) | low;
}

// ---------------------------------------------------------------------------
// Bus lane: listBuses probe.
// ---------------------------------------------------------------------------

/// busnum → busId string (**shared by the device and bus lanes**):
/// zero-padded to three digits. Sharing one derivation across both faces is
/// the constructive join guarantee — mixing plain `toString()` with the
/// padded form would fail the join silently.
String sysfsBusId(int busnum) => busnum.toString().padLeft(3, '0');

/// Whether the entry name is a root hub entry (`usbN`, N = bus number).
///
/// The enumeration unit of [listBuses] and the complement of
/// [isUsbDeviceEntry]: root hubs never appear in `listDevices`; the bus
/// probe is their only device view.
bool isRootHubEntry(String name) => name.startsWith('usb');

/// Controller driver link name → controller type: lowercase, find the
/// `hci` substring (position must be > 0), take the **preceding character**
/// (x/e/o/v/u → xhci/ehci/ohci/vhci/uhci). Input is the basename of the
/// controller directory's `driver` symlink (e.g. `xhci_hcd`,
/// `xhci-pci-renesas`); no match → unknown.
@visibleForTesting
UsbControllerType controllerTypeFromDriverName(String driver) {
  final lower = driver.toLowerCase();
  final i = lower.indexOf('hci');
  if (i <= 0) return UsbControllerType.unknown;
  return switch (lower[i - 1]) {
    'x' => UsbControllerType.xhci,
    'e' => UsbControllerType.ehci,
    'o' => UsbControllerType.ohci,
    'v' => UsbControllerType.vhci,
    'u' => UsbControllerType.uhci,
    _ => UsbControllerType.unknown,
  };
}

/// Probe of one bus ([linkPath] = bus-view entry `/sys/bus/usb/devices/usbN`).
/// Missing essentials (canonicalize failure / busnum / root-hub probe
/// failure) → null skip. A missing parent directory keeps the entry with a
/// null driver instead of dropping it (real sysfs always has a parent;
/// defensive divergence, noted deliberately).
LinuxBackendBusInfo? probeSysfsBus(String linkPath) {
  // canonicalize is required: the bus-view entry is a symlink into
  // /sys/devices, and the controller directory (the real path's parent) is
  // only reachable via the real path.
  final String real;
  try {
    real = Directory(linkPath).resolveSymbolicLinksSync();
  } on FileSystemException {
    return null; // enumeration race: entry is vanishing
  }
  final busnum = _readInt(real, 'busnum');
  if (busnum == null) return null;
  // Probe the root hub device from its real directory. Interface
  // subdirectories are named `N-0:C.I` (a root hub is bus N port 0), so
  // entryName is passed as `N-0` to make the prefix predicate in
  // [probeSysfsInterfaces] hit; the hub-class interface 0 enters the view.
  final rootHub = probeSysfsUsbDevice(real, '$busnum-0');
  if (rootHub == null) return null;

  // Controller = the real directory's parent; its `driver` symlink basename
  // feeds both the driver field and the controllerType predicate.
  final slash = real.lastIndexOf('/');
  final driver = slash > 0 ? _readLinkBasename(real.substring(0, slash)) : null;
  return LinuxBackendBusInfo(
    // Three-digit zero padding (sysfsBusId — same source on both lanes).
    busId: sysfsBusId(busnum),
    controllerType: driver == null
        ? UsbControllerType.unknown
        : controllerTypeFromDriverName(driver),
    driver: driver,
    // systemName = the root hub's product string (the kernel's
    // conventional root-hub name, e.g. "xHCI Host Controller"); reuses the
    // `product` attribute already read by the probe.
    systemName: rootHub.product,
    sysfsPath: real,
    busnum: busnum,
    rootHub: rootHub,
  );
}

/// Guarded directory listing shared by several seams: just listSync, no
/// redundant existsSync — the vanishing window is folded back through the
/// exception. An unlistable root (missing / TOCTOU race / not a directory /
/// permission) → null; callers fold null into their own contract (empty
/// list / null fallback).
List<FileSystemEntity>? listSysfsDir(String path) {
  try {
    return Directory(path).listSync();
  } on FileSystemException {
    return null;
  }
}

/// Probe of the bus set ([sysfsRoot] = enumeration root; production uses
/// [sysfsBusUsbRoot], tests inject a fake tree). Unlistable root → empty
/// list (the floor shape for containers / USB-less machines; guarded by
/// [listSysfsDir]).
List<LinuxBackendBusInfo> probeSysfsBuses(String sysfsRoot) {
  final entries = listSysfsDir(sysfsRoot);
  if (entries == null) return const [];
  final out = <LinuxBackendBusInfo>[];
  for (final entry in entries) {
    // Entry name by path segments (fsEntryName also handles `\`).
    final name = fsEntryName(entry.path);
    if (!isRootHubEntry(name)) continue;
    final bus = probeSysfsBus(entry.path);
    if (bus != null) out.add(bus);
  }
  return out;
}

/// On-demand scan of one device's activeConfiguration (main sysfs path of
/// [LinuxBackend.getActiveConfigurationValue]): match the entry by
/// busnum / devnum, read `bConfigurationValue` (**empty string when
/// unconfigured → 0**, same convention as [probeSysfsUsbDevice]).
///
/// null = no hit / unreadable attribute / unlistable root — callers fall
/// back to the ep0 device truth (the backend seam contract). The sysfs
/// value is kernel bookkeeping: a bare SET_CONFIGURATION can diverge it
/// from the device's actual state. [sysfsRoot] injectable for tests.
int? probeSysfsActiveConfiguration({
  required int busnum,
  required int devnum,
  String sysfsRoot = sysfsBusUsbRoot,
}) {
  final entries = listSysfsDir(sysfsRoot);
  if (entries == null) return null;
  for (final entry in entries) {
    // Structural exclusion of root hubs / interface entries.
    final name = fsEntryName(entry.path);
    if (!isUsbDeviceEntry(name)) continue;
    if (_readInt(entry.path, 'busnum') != busnum) continue;
    if (_readInt(entry.path, 'devnum') != devnum) continue;
    // Empty string = unconfigured → 0; unreadable / non-integer → null to
    // trigger the ep0 fallback (never silently faked as 0). [_readRaw], not
    // [_readTrimmed] — the latter folds empty to null and would erase the
    // line between "unconfigured" and "unreadable".
    final raw = _readRaw(entry.path, 'bConfigurationValue');
    if (raw == null) return null;
    final t = raw.trim();
    if (t.isEmpty) return 0;
    return int.tryParse(t);
  }
  return null;
}

/// Basename of the `driver` symlink under a directory (bound controller
/// driver name, e.g. `xhci_hcd`; the link target is a relative path).
/// Missing link / read failure → null (driver null + controllerType
/// unknown degradation, **entry kept** — unavailable fields are null,
/// never fabricated).
String? _readLinkBasename(String dir) {
  try {
    final name = fsEntryName(Link('$dir/driver').targetSync());
    return name.isEmpty ? null : name;
  } on FileSystemException {
    return null; // no link / not a link / enumeration race
  }
}

// ---------------------------------------------------------------------------
// sysfs text attribute reads (globally readable; missing / failure = null)
// ---------------------------------------------------------------------------

/// Text attribute (trimmed; empty string → null — empty file equals missing).
String? _readTrimmed(String dir, String attr) {
  final v = _readRaw(dir, attr);
  if (v == null) return null;
  final t = v.trim();
  return t.isEmpty ? null : t;
}

/// Integer attribute (decimal by default; pass [radix] for hex attributes).
int? _readInt(String dir, String attr, {int radix = 10}) {
  final v = _readTrimmed(dir, attr);
  if (v == null) return null;
  return int.tryParse(v, radix: radix);
}

String? _readRaw(String dir, String attr) {
  try {
    return File('$dir/$attr').readAsStringSync();
  } on FileSystemException {
    return null; // missing / unreadable (enumeration race: entry vanishing)
  }
}
