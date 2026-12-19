/// Enumeration-view probe: one entry-point convention for listDevices,
/// listBuses, and hotplug arrival events — interface path → devnode
/// location → devnode property assembly. `listDevices()` and the hotplug
/// arrival path share this probe (watch ≡ list: one key set, one view
/// assembly).
///
/// Chain: PRESENT interface list → path-parsed instance ID → root-hub
/// prefix defense → NORMAL location (phantom double-check) → devnode
/// properties (Service / Address / LocationPaths /
/// BusReportedDeviceDesc) → parent-hub _EX (device descriptor + speed +
/// bus address). serial is read eagerly during enumeration on the same
/// hub connection (the hub driver has the string descriptor cached, no
/// bus IO); manufacturer / interfaces come from the lazy source
/// [WindowsLazyDeviceInfo] on first access.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../backend.dart';
import '../../bus.dart';
import '../../descriptors.dart';
import '../../device.dart';
import '../../exceptions.dart';
import 'win32_c.dart';
import 'windows_claim.dart';
import 'windows_drivers.dart';
import 'windows_hub.dart';

/// Symbolic-link path → instance ID (parsed form).
///
/// `\\?\USB#VID_046D&PID_C077#5&2cf64626&0&6#{guid}` →
/// `USB\VID_046D&PID_C077\5&2cf64626&0&6`. Path segments are lowercase;
/// CM_Locate_DevNodeW is case-insensitive, so this form is a lookup key
/// only — display uses the canonical casing from [deviceInstanceIdOf].
/// Non-standard shapes → null.
@visibleForTesting
String? instanceIdFromPath(String path) {
  final m = RegExp(
    r'^\\\\\?\\([^#{}]+)#([^#{}]+)#([^#{}]+)#\{',
  ).firstMatch(path);
  if (m == null) return null;
  return '${m.group(1)}\\${m.group(2)}\\${m.group(3)}';
}

/// Two-path instanceId resolution: regex fast-path (zero FFI), falling
/// back to a CM interface-property read — the failure surfaces are
/// complementary (regex loses on non-standard path shapes, the property
/// read on CM stack faults). [propertyReader] is a test injection seam.
String? resolveInstanceId(
  String interfacePath, {
  String? Function(String)? propertyReader,
}) {
  final fast = instanceIdFromPath(interfacePath);
  if (fast != null) return fast;
  final read = propertyReader ?? _instanceIdPropertyRead;
  return read(interfacePath);
}

String? _instanceIdPropertyRead(String interfacePath) =>
    deviceInterfaceStringProperty(interfacePath, devpropKeyDeviceInstanceId);

/// Root-hub prefix predicate (defense: root hubs register only HUB-class
/// interfaces, so the merged HUB list is filtered here). Case-insensitive
/// — the parsed form is lowercase, the canonical form uppercase.
@visibleForTesting
bool isRootHubInstanceId(String instanceId) =>
    instanceId.toUpperCase().startsWith('USB\\ROOT_HUB');

/// LocationPaths → port chain (root hub down to the device). Windows
/// emits two shapes:
/// - `PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(6)` — take the `USB(n)`
///   sequence (USBROOT is the root hub itself, not a port);
/// - `ACPI(...)#ACPI(RHUB)#ACPI(HS06)` — HS##/SS## are port names.
///
/// PCIROOT wins (it expresses hub cascades naturally); a full miss falls
/// back to [fallbackPort] (DEVPKEY_Device_Address — depth lost, non-empty
/// contract kept).
@visibleForTesting
List<int> portChainFromLocationPaths(
  List<String> locationPaths, {
  required int fallbackPort,
}) {
  final usbSeg = RegExp(r'USB\((\d+)\)');
  for (final path in locationPaths) {
    if (!path.startsWith('PCIROOT(')) continue;
    final chain = [
      for (final m in usbSeg.allMatches(path)) int.parse(m.group(1)!),
    ];
    if (chain.isNotEmpty) return chain;
  }
  // ACPI shape: the first HS##/SS## segment after RHUB is the device port.
  final acpiSeg = RegExp(r'(?:HS|SS)(\d{2})\)');
  for (final path in locationPaths) {
    if (!path.startsWith('ACPI(')) continue;
    final rhub = path.indexOf('RHUB');
    if (rhub < 0) continue;
    final m = acpiSeg.firstMatch(path.substring(rhub));
    if (m != null) return [int.parse(m.group(1)!)];
  }
  return [fallbackPort];
}

/// LocationPaths → busId: the first path containing `#USBROOT(`, taking
/// the prefix from the start through that segment's closing paren
/// (`PCIROOT(0)#PCI(1400)#USBROOT(0)`). Windows has no real bus number —
/// the topology prefix is the bus identity. Full miss (ACPI shape) →
/// **null** rather than an empty string.
@visibleForTesting
String? busIdFromLocationPaths(List<String> locationPaths) {
  const marker = '#USBROOT(';
  for (final path in locationPaths) {
    final start = path.indexOf(marker);
    if (start < 0) continue;
    final close = path.indexOf(')', start + marker.length);
    if (close < 0) continue;
    return path.substring(0, close + 1);
  }
  return null;
}

/// Controller service name → type: lowercase, find `hci` (position > 0),
/// classify by the preceding character (x/e/o/v/u → xhci/ehci/ohci/vhci/
/// uhci); no match → unknown.
@visibleForTesting
UsbControllerType controllerTypeFromServiceName(String service) {
  final lower = service.toLowerCase();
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

/// Speed decision: _V2.Flags **bit intersection** for Super/SuperPlus
/// (operating ∧ capable); the lower three fall back to `_EX.Speed`. A
/// null [v2Flags] (_V2 unavailable) degrades to a plain Speed mapping —
/// speed is informational, so degrading one field beats dropping the
/// device. Out-of-range → [UsbSpeed.unknown].
@visibleForTesting
UsbSpeed mapDeviceSpeed(int speedCode, {int? v2Flags}) {
  if (v2Flags != null) {
    const superPlus =
        v2FlagOperatingAtSuperSpeedPlusOrHigher |
        v2FlagSuperSpeedPlusCapableOrHigher; // 0x0C
    const superSpeed =
        v2FlagOperatingAtSuperSpeedOrHigher |
        v2FlagSuperSpeedCapableOrHigher; // 0x03
    if (v2Flags & superPlus == superPlus) return UsbSpeed.superSpeedPlus;
    if (v2Flags & superSpeed == superSpeed) return UsbSpeed.superSpeed;
  }
  return switch (speedCode) {
    usbDeviceSpeedLow => UsbSpeed.low,
    usbDeviceSpeedFull => UsbSpeed.full,
    usbDeviceSpeedHigh => UsbSpeed.high,
    usbDeviceSpeedSuper => UsbSpeed.superSpeed,
    usbDeviceSpeedSuperPlus => UsbSpeed.superSpeedPlus,
    _ => UsbSpeed.unknown,
  };
}

/// _EX ConnectionStatus alive check (unplug-transient defense): anything
/// other than DeviceConnected (0 or a failure code) means the devnode
/// lingers while the hub port holds a stale descriptor view — enumeration
/// must not surface it.
@visibleForTesting
bool isConnectionAlive(HubConnectionInfo conn) =>
    conn.connectionStatusCode == usbConnectionStatusDeviceConnected;

/// devinst presence triple (open-time defense):
/// openParentHubConnection → queryConnectionInfo → [isConnectionAlive];
/// any failure → false (callers translate to [UsbDisconnectedException]).
/// One transient retry — only two failures mean absent. [probeOnce] is a
/// test injection seam.
bool probeDevicePresence(int devinst, {bool Function(int)? probeOnce}) {
  final probe = probeOnce ?? _presenceProbeOnce;
  if (probe(devinst)) return true;
  return probe(devinst); // one transient retry — a first failure can misjudge
}

bool _presenceProbeOnce(int devinst) {
  try {
    final hub = openParentHubConnection(devinst);
    try {
      final conn = hub.queryConnectionInfo();
      if (conn == null) return false;
      return isConnectionAlive(conn);
    } finally {
      hub.close();
    }
  } on UsbDisconnectedException {
    return false; // parent hub / devnode already gone
  }
}

/// String-index offsets in the device descriptor (usb2 table 9-8: 14 =
/// iManufacturer, 15 = iProduct, 16 = iSerialNumber) — shared by the
/// eager probe reads and [WindowsLazyDeviceInfo].
const int _descOffsetManufacturerIndex = 14;
const int _descOffsetProductIndex = 15;
const int _descOffsetSerialIndex = 16;

/// One PRESENT interface path → [BackendDeviceInfo]; unusable (parse
/// failure / root hub / phantom / _EX unavailable / port not alive) →
/// null (enumeration skips it).
BackendDeviceInfo? probeUsbDevice(String interfacePath) {
  final parsedId = resolveInstanceId(interfacePath);
  if (parsedId == null) return null;
  if (isRootHubInstanceId(parsedId)) return null;

  final devinst = _locate(parsedId);
  if (devinst == null) return null; // phantom double-check

  final canonicalId = deviceInstanceIdOf(devinst);
  if (canonicalId == null) return null;

  // Parent-hub _EX (descriptor + speed + bus address in one ioctl); the
  // speed bits need a separate _V2 on the same connection. serial rides
  // along eagerly (hub driver caches the string descriptor, zero bus IO);
  // failure → null, the lazy source backfills later.
  HubConnectionInfo? conn;
  int? v2Flags;
  String? serial;
  var product = devnodeStringProperty(devinst, devpropKeyBusReportedDeviceDesc);
  try {
    final hub = openParentHubConnection(devinst);
    try {
      conn = hub.queryConnectionInfo();
      v2Flags = hub.queryConnectionInfoV2Flags();
      final serialIndex = conn?.deviceDescriptor[_descOffsetSerialIndex] ?? 0;
      if (serialIndex != 0) {
        serial = _stringFromHubConnection(hub, serialIndex);
      }
      // product fallback via an eager descriptor read on the same
      // connection when BusReportedDeviceDesc is absent.
      final productIndex = conn?.deviceDescriptor[_descOffsetProductIndex] ?? 0;
      if (product == null && productIndex != 0) {
        product = _stringFromHubConnection(hub, productIndex);
      }
    } finally {
      hub.close();
    }
  } on UsbDisconnectedException {
    return null; // transient unplug during the query — skip
  }
  if (conn == null) return null;
  if (!isConnectionAlive(conn)) {
    return null; // unplug transient — stale port view
  }

  final desc = conn.deviceDescriptor;
  final port = devnodeUint32Property(devinst, devpropKeyDeviceAddress);
  final locationPaths = devnodeStringListProperty(
    devinst,
    devpropKeyDeviceLocationPaths,
  );
  final driver = devnodeStringProperty(devinst, devpropKeyDeviceService);

  return WindowsBackendDeviceInfo(
    // Platform face: instanceId in canonical form (parsedId is a lookup
    // key only); parentInstanceId from one registry property read (null
    // when unavailable, never fabricated); locationPaths reused from the
    // same property read as portChain above.
    instanceId: canonicalId,
    parentInstanceId: devnodeStringProperty(devinst, devpropKeyDeviceParent),
    locationPaths: locationPaths,
    id: BackendDeviceId(
      portChain: portChainFromLocationPaths(
        locationPaths,
        fallbackPort: port ?? 0,
      ),
      nativeKey: devinst, // Windows DevInst (stable within a session)
    ),
    deviceAddress: conn.deviceAddress,
    vendorId: desc[8] | desc[9] << 8,
    productId: desc[10] | desc[11] << 8,
    deviceClass: desc[4],
    deviceSubclass: desc[5],
    deviceProtocol: desc[6],
    usbVersion: desc[2] | desc[3] << 8,
    deviceVersion: desc[12] | desc[13] << 8,
    speed: mapDeviceSpeed(conn.speedCode, v2Flags: v2Flags),
    // Device-side busId derived from the same LocationPaths read as
    // portChain above — the same derivation [probeBus] uses, so joins
    // are constructive; ACPI-root shapes → null, not fabricated.
    busId: busIdFromLocationPaths(locationPaths),
    driver: driver,
    serialNumber: serial, // eagerly read; null falls back to the lazy source
    manufacturer:
        null, // not read at enumeration time (often wrong) — lazy source
    // product: BusReported cache first, eager iProduct read as fallback.
    product: product,
    // Interface summaries stay empty here — the lazy source fills them
    // from the active config descriptor on first access.
    interfaces: const [],
    lazySource: WindowsLazyDeviceInfo(
      devinst: devinst,
      manufacturerIndex: desc[_descOffsetManufacturerIndex],
      serialIndex: desc[_descOffsetSerialIndex],
      activeConfiguration: conn.currentConfigurationValue,
      driver: driver,
    ),
  );
}

/// HUB-class interface paths (the `listBuses` entry domain): root hubs
/// register only HUB-class interfaces, so one list suffices; external
/// hubs are filtered by [probeBus]'s root predicate.
List<String> hubInterfacePaths() => deviceInterfaceList(guidDevInterfaceUsbHub);

/// One HUB interface path → [WindowsBackendBusInfo]; unusable (not a
/// root hub / parse failure / phantom / parent chain unavailable) →
/// null. Failure-path trade-offs: parent unreadable → drop the entry
/// (controller identity is a bus entry's existence precondition); parent
/// Service unreadable → controllerType unknown + driver null (degrade,
/// don't drop); DeviceDesc unreadable → systemName null; ACPI-shape
/// LocationPaths → busId null.
WindowsBackendBusInfo? probeBus(String interfacePath) {
  // Same two-path resolution as the device side; the canonical fallback
  // form is a drop-in (lookup and root predicate are case-insensitive).
  final parsedId = resolveInstanceId(interfacePath);
  if (parsedId == null) return null;
  // Predicate runs the other way than probeUsbDevice: non-root (external hub) → filtered out.
  if (!isRootHubInstanceId(parsedId)) return null;

  final devinst = _locate(parsedId);
  if (devinst == null) return null; // phantom double-check

  final instanceId = deviceInstanceIdOf(devinst); // canonical casing
  if (instanceId == null) return null;

  // The root hub's parent is the controller devnode; NORMAL location
  // suffices (controllers are always present).
  final parentInstanceId = devnodeStringProperty(
    devinst,
    devpropKeyDeviceParent,
  );
  if (parentInstanceId == null) return null;
  final parentDevinst = _locate(parentInstanceId);
  if (parentDevinst == null) return null;

  // Parent Service feeds both controllerType and driver (the
  // controller's bound driver, uniform across platforms).
  final parentService = devnodeStringProperty(
    parentDevinst,
    devpropKeyDeviceService,
  );
  final locationPaths = devnodeStringListProperty(
    devinst,
    devpropKeyDeviceLocationPaths,
  );
  return WindowsBackendBusInfo(
    busId: busIdFromLocationPaths(locationPaths),
    controllerType: parentService == null
        ? UsbControllerType.unknown
        : controllerTypeFromServiceName(parentService),
    driver: parentService,
    systemName: devnodeStringProperty(devinst, devpropKeyDeviceDeviceDesc),
    instanceId: instanceId,
    parentInstanceId: parentInstanceId,
    locationPaths: locationPaths,
    devinst: devinst,
  );
}

/// String read on an already-open hub connection (eager probe use, no
/// extra open). Failure / malformed → null (best-effort).
String? _stringFromHubConnection(HubConnection hub, int index) {
  final bytes = hub.descriptor(
    descriptorType: usbDescriptorTypeString,
    descriptorIndex: index,
    language: 0x0409, // no LANGID probing channel on the hub ioctl path
  );
  if (bytes == null) return null;
  try {
    return parseStringDescriptor(bytes);
  } on FormatException {
    return null;
  }
}

/// String read on a devinst (lazy-source use — opens a fresh parent hub
/// each time). Any failure → null, never throws (seam contract).
String? _hubStringFor(int devinst, int index) {
  try {
    return parseStringDescriptor(
      descriptorFromHub(
        devinst,
        descriptorType: usbDescriptorTypeString,
        descriptorIndex: index,
        language: 0x0409,
      ),
    );
  } on Object {
    return null; // unplug / ioctl failure / malformed — getter null fallback
  }
}

/// Windows lazy data source — the [BackendDeviceLazySource]
/// implementation. Probe-time constants: string indexes and the active
/// configuration from _EX, driver from the CM Service property (the
/// usbccgp interface-string discriminator). Reads open a fresh parent hub
/// each time (same source as query*String).
final class WindowsLazyDeviceInfo implements BackendDeviceLazySource {
  WindowsLazyDeviceInfo({
    required this.devinst,
    required this.manufacturerIndex,
    required this.serialIndex,
    required this.activeConfiguration,
    required this.driver,
  });

  final int devinst;
  final int manufacturerIndex;
  final int serialIndex;
  final int activeConfiguration;
  final String? driver;

  @override
  String? readManufacturer() {
    if (manufacturerIndex == 0) return null; // no string index: no IO
    return _hubStringFor(devinst, manufacturerIndex);
  }

  @override
  String? readSerialNumber() {
    if (serialIndex == 0) return null; // no string index: no IO
    return _hubStringFor(devinst, serialIndex);
  }

  @override
  List<UsbInterfaceSummary>? readInterfaces() {
    // Unconfigured (0) has no interface face — short-circuit, no IO.
    if (activeConfiguration == 0) return null;
    // Batch on one connection: read the config blob once, then read
    // interface strings for first-alt-setting interfaces with
    // iInterface ≠ 0 on the same connection (one ioctl per interface);
    // usbccgp overwrite semantics unchanged. Failures → null overall.
    try {
      final hub = openParentHubConnection(devinst);
      try {
        final blob = hub.descriptor(
          descriptorType: usbDescriptorTypeConfiguration,
          // index = value − 1 (value ≥ 1 here, no underflow).
          descriptorIndex: activeConfiguration - 1,
        );
        if (blob == null) return null;
        final summaries = interfaceSummariesFromConfiguration(
          blob,
          activeConfiguration,
          readInterfaceString: (index) => _stringFromHubConnection(hub, index),
        );
        if (summaries == null) return null;
        if (driver != null && isCompositeParentService(driver!)) {
          return _withUsbccgpInterfaceStrings(devinst, summaries);
        }
        return summaries;
      } finally {
        hub.close();
      }
    } on Object {
      return null; // unplug / ioctl failure / malformed — null fallback
    }
  }
}

/// Active-config descriptor blob → interface summary list (one entry per
/// first alt setting; config-value mismatch / malformed → null).
/// [readInterfaceString] is called per first-alt-setting interface with
/// iInterface ≠ 0 (the caller manages connection reuse; null lands in
/// interfaceString as-is); absent → strings are not read.
@visibleForTesting
List<UsbInterfaceSummary>? interfaceSummariesFromConfiguration(
  Uint8List blob,
  int activeConfiguration, {
  String? Function(int index)? readInterfaceString,
}) {
  final UsbConfigurationDescriptor config;
  try {
    config = parseConfigurationDescriptor(blob);
  } on FormatException {
    return null;
  }
  if (config.configurationValue != activeConfiguration) return null;
  final seen = <int>{};
  return [
    // First occurrence of an interface number in stream order = first
    // alt setting.
    for (final i in config.interfaces)
      if (seen.add(i.interfaceNumber))
        UsbInterfaceSummary(
          interfaceNumber: i.interfaceNumber,
          interfaceClass: i.interfaceClass,
          interfaceSubclass: i.interfaceSubclass,
          interfaceProtocol: i.interfaceProtocol,
          interfaceString: readInterfaceString == null || i.stringIndex == 0
              ? null
              : readInterfaceString(i.stringIndex),
        ),
  ];
}

/// usbccgp child `BusReportedDeviceDesc` → interface-string fill-in: a
/// child PDO interface number (`&MI_` tag) matching a summary overwrites
/// its interfaceString; misses are skipped.
List<UsbInterfaceSummary> _withUsbccgpInterfaceStrings(
  int devinst,
  List<UsbInterfaceSummary> base,
) {
  final out = List<UsbInterfaceSummary>.of(base);
  for (final child in devnodeChildren(devinst)) {
    final number = usbccgpChildInterfaceNumber(child);
    if (number == null) continue;
    final s = devnodeStringProperty(child, devpropKeyBusReportedDeviceDesc);
    if (s == null) continue;
    final idx = out.indexWhere((i) => i.interfaceNumber == number);
    if (idx < 0) continue;
    final t = out[idx];
    out[idx] = UsbInterfaceSummary(
      interfaceNumber: t.interfaceNumber,
      interfaceClass: t.interfaceClass,
      interfaceSubclass: t.interfaceSubclass,
      interfaceProtocol: t.interfaceProtocol,
      interfaceString: s,
    );
  }
  return out;
}

int? _locate(String instanceId) {
  final p = instanceId.toNativeUtf16();
  final out = calloc<Uint32>();
  try {
    if (cmLocateDevNodeW(out, p, 0) != crSuccess) return null;
    return out.value;
  } finally {
    calloc.free(p);
    calloc.free(out);
  }
}

/// USB device + hub dual-GUID interface paths — the single source of the
/// watch ≡ list key set and the input domain of [probeUsbDevice].
/// External hubs register only HUB-class interfaces, so a device-only
/// list would miss them; root hubs enter with the HUB list and are
/// filtered by [isRootHubInstanceId].
List<String> usbInterfacePaths() => [
  ...deviceInterfaceList(guidDevInterfaceUsbDevice),
  ...deviceInterfaceList(guidDevInterfaceUsbHub),
];

/// Interface path → [BackendDeviceId] (the identity source for the
/// baseline and removal side). No parent-hub ioctl — pure CM queries,
/// assembling the id exactly as [probeUsbDevice] does. Root hub / parse
/// failure / phantom → null.
BackendDeviceId? usbIdForInterfacePath(String interfacePath) {
  final parsedId = resolveInstanceId(interfacePath);
  if (parsedId == null) return null;
  if (isRootHubInstanceId(parsedId)) return null;
  final devinst = _locate(parsedId);
  if (devinst == null) return null;
  final port = devnodeUint32Property(devinst, devpropKeyDeviceAddress);
  final locationPaths = devnodeStringListProperty(
    devinst,
    devpropKeyDeviceLocationPaths,
  );
  return BackendDeviceId(
    portChain: portChainFromLocationPaths(
      locationPaths,
      fallbackPort: port ?? 0,
    ),
    nativeKey: devinst,
  );
}
