/// Enumeration-view probe for the macOS backend (a direct translation
/// of nusb `probe_device`).
///
/// **Literal anchor of the watch ≡ list coverage invariant**:
/// `listDevices()` and hotplug arrival events share this probe — one
/// key set and one view assembly, so both paths agree on the device set
/// by construction.
///
/// **Enumeration ⊆ openable invariant**: the probe-required set is the
/// full descriptor-rebuild key set ([descriptorRebuildKeys]) —
/// enumeration-visible ⇒ open's descriptor rebuild has no stable-failure
/// shape (the residual is only the race window between the two reads, as
/// in nusb); devices with missing fields are skipped silently. This is
/// deliberately stricter than nusb, whose probe requires only 9 keys.
///
/// Pure FFI + pure data, no isolate state. Callers: the owning isolate
/// (listDevices) and the control-plane helper isolate (hotplug arrival
/// events) — one single source for both.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../../backend.dart';
import '../../bus.dart';
import '../../device.dart';
import '../../descriptors.dart';
import 'iokit_c.dart';
import 'macos_registry.dart';

/// Registry probe for one device. Missing required keys (the full
/// rebuild set + the two view-assembly keys) → null (skip the entry;
/// the check is [hasRequiredProbeProps]).
BackendDeviceInfo? probeUsbDevice(int service) {
  final registryId = registryEntryIdOf(service);
  if (registryId == null) return null;

  final props = readRegistryProperties(service);
  // Required set = the full rebuild key set ("enumeration ⊆ openable"):
  // enumeration-visible ⇒ open's rebuild always succeeds. Speed is not
  // required — missing → unknown (never invented).
  if (!hasRequiredProbeProps(props)) return null;
  final locationId = props['locationID'] as int;
  final address = props['USB Address'] as int;
  final deviceClass = props['bDeviceClass'] as int;

  // Root hub fallback filter: Apple Silicon's enumeration face never
  // contains root hubs structurally; this only catches root hubs that
  // appear as IOUSBDevice on Intel / older stacks — "bDeviceClass ==
  // 0x09 and the parent directly conforms to IOUSBController". Do not
  // key on "parent is a port nub": on Apple Silicon every device's
  // parent (including external hubs) is a port nub — that would
  // false-positive on external hubs.
  if (deviceClass == 0x09 && parentIsUsbController(service)) {
    return null;
  }

  return MacOSBackendDeviceInfo(
    id: BackendDeviceId(
      portChain: parseLocationId(locationId),
      nativeKey: registryId,
    ),
    deviceAddress: address,
    // The required check above guarantees these keys are all int
    // (direct casts, no zero-fallback channel).
    vendorId: props['idVendor'] as int,
    productId: props['idProduct'] as int,
    deviceClass: deviceClass,
    deviceSubclass: props['bDeviceSubClass'] as int,
    deviceProtocol: props['bDeviceProtocol'] as int,
    usbVersion: props['bcdUSB'] as int,
    deviceVersion: props['bcdDevice'] as int,
    // "Device Speed" 0=Low 1=Full 2=High 3=Super 4/5=SuperPlus;
    // missing or out-of-range → unknown (never invented).
    speed: props['Device Speed'] is int
        ? mapSpeed(props['Device Speed'] as int)
        : UsbSpeed.unknown,
    // Device-side busId: locationID read once and reused (same
    // derivation function as the controller-side bus probe).
    busId: macosBusIdFromLocationId(locationId),
    serialNumber: _stringOr(
      props['kUSBSerialNumberString'],
      props['USB Serial Number'],
    ),
    manufacturer: _stringOr(
      props['kUSBVendorString'],
      props['USB Vendor Name'],
    ),
    product: _stringOr(props['kUSBProductString'], props['USB Product Name']),
    interfaces: probeInterfaces(service),
    // Platform face: locationID and registry id reuse this function's
    // earlier reads (registryId is the nativeKey's source value).
    locationId: locationId,
    registryEntryId: registryId,
  );
}

/// Probe-required-set check (pure function — test matrix anchor, no
/// FFI): required = the full [descriptorRebuildKeys] set + `locationID`
/// / `USB Address`. Missing any, or a non-int value → false (the caller
/// skips the entry).
bool hasRequiredProbeProps(Map<String, Object?> props) {
  if (props['locationID'] is! int) return false;
  if (props['USB Address'] is! int) return false;
  for (final key in descriptorRebuildKeys) {
    if (props[key] is! int) return false;
  }
  return true;
}

/// locationID high byte → two-digit hex busId string (**shared by the
/// device side and the bus side**, same shape as nusb
/// `format!("{:02x}", (location_id >> 24) as u8)`). Both seams using
/// this one function is the constructive guarantee that the two ids are
/// correlatable within one domain.
String macosBusIdFromLocationId(int locationId) =>
    ((locationId >> 24) & 0xff).toRadixString(16).padLeft(2, '0');

/// Controller (bus) probe for `listBuses`. Required face = `locationID`
/// / `IOClass` / `IOProviderClass` (the registry entry ID comes
/// separately via [registryEntryIdOf]) — missing any → null (skip; the
/// same enumeration ⊆ usable defense). [type] is given by the
/// enumeration dictionary (the four dictionaries are the type criterion,
/// as in nusb — not inferred from properties).
MacOSBackendBusInfo? probeControllerBus(int service, UsbControllerType type) {
  final registryId = registryEntryIdOf(service);
  if (registryId == null) return null;

  final props = readRegistryProperties(service);
  final locationId = props['locationID'];
  final className = props['IOClass'];
  final providerClassName = props['IOProviderClass'];
  if (locationId is! int || className is! String) return null;
  if (providerClassName is! String) return null;

  // name walks the parent chain — kept separate from this-entry-only
  // reads; name and systemName share one source (nusb system_name() =
  // self.name).
  final name = searchNameProperty(service);

  return MacOSBackendBusInfo(
    // locationID high byte, two-digit hex (the same derivation function
    // as the device side).
    busId: macosBusIdFromLocationId(locationId),
    controllerType: type,
    driver: props['CFBundleIdentifier'] as String?,
    systemName: name,
    locationId: locationId,
    registryEntryId: registryId,
    className: className,
    providerClassName: providerClassName,
    name: name,
  );
}

/// Interface summaries: probe each IOService-plane child
/// (IOUSBHostInterface nub).
List<UsbInterfaceSummary> probeInterfaces(int service) {
  final out = <UsbInterfaceSummary>[];
  final plane = 'IOService'.toNativeUtf8();
  final iter = calloc<Uint32>();
  try {
    final kr = getChildIterator(service, plane, iter);
    if (kr != kIOReturnSuccess) return const [];
    int child;
    while ((child = iteratorNext(iter.value)) != 0) {
      try {
        final props = readRegistryProperties(child);
        final number = props['bInterfaceNumber'];
        if (number is int) {
          out.add(
            UsbInterfaceSummary(
              interfaceNumber: number,
              interfaceClass: _intOr(props['bInterfaceClass'], 0),
              interfaceSubclass: _intOr(props['bInterfaceSubClass'], 0),
              interfaceProtocol: _intOr(props['bInterfaceProtocol'], 0),
              interfaceString: _stringOr(
                props['kUSBString'],
                props['USB Interface Name'],
              ),
            ),
          );
        }
      } finally {
        objectRelease(child);
      }
    }
  } finally {
    // The iterator's own +1 reference is released in the finally: a
    // throw inside the loop does not leak (equivalent to nusb's
    // IoServiceIterator Drop). On failure the handle is unset (calloc
    // zeroes → 0) and 0 is skipped.
    if (iter.value != 0) objectRelease(iter.value);
    calloc.free(plane);
    calloc.free(iter);
  }
  return out;
}

/// Parent-chain check for the root hub fallback (directly attached to
/// an IOUSBController). Out-param = a handle (UInt32).
bool parentIsUsbController(int service) {
  final plane = 'IOService'.toNativeUtf8();
  final parent = calloc<Uint32>();
  try {
    final kr = getParentEntry(service, plane, parent);
    if (kr != kIOReturnSuccess || parent.value == 0) return false;
    final cls = 'IOUSBController'.toNativeUtf8();
    try {
      return objectConformsTo(parent.value, cls) != 0;
    } finally {
      calloc.free(cls);
    }
  } finally {
    calloc.free(plane);
    calloc.free(parent);
  }
}

/// `IORegistryEntryGetRegistryEntryID` (+0 borrow read — the return
/// value is the ID itself, no reference semantics). Shared by hotplug
/// left events (terminated service) and the open path.
int? registryEntryIdOf(int entry) {
  final out = calloc<Uint64>();
  try {
    if (getRegistryEntryID(entry, out) != kIOReturnSuccess) return null;
    return out.value;
  } finally {
    calloc.free(out);
  }
}

/// locationID → port chain (direct translation of nusb
/// `parse_location_id`): the top byte is the bus number (dropped by the
/// 32-bit truncation of `id << 8`), then every 4 bits is one port
/// level; Dart ints are 64-bit, so each round masks back to 32 bits to
/// emulate UInt32 semantics.
///
/// Self-check vectors (same as nusb): 0xff875000 → [8,7,5],
/// 0x08400000 → [4], 0x02040100 → [0,4,0,1], 0 → [].
List<int> parseLocationId(int id) {
  final chain = <int>[];
  var shift = (id << 8) & 0xffffffff;
  while (shift != 0) {
    chain.add(shift >> 28);
    shift = (shift << 4) & 0xffffffff;
  }
  return chain;
}

/// "Device Speed" value domain (0=Low … 4/5=SuperPlus) → [UsbSpeed];
/// out-of-range → unknown (fake data is worse than missing data).
UsbSpeed mapSpeed(int speed) => switch (speed) {
  0 => UsbSpeed.low,
  1 => UsbSpeed.full,
  2 => UsbSpeed.high,
  3 => UsbSpeed.superSpeed,
  4 || 5 => UsbSpeed.superSpeedPlus,
  _ => UsbSpeed.unknown,
};

/// Numeric fallback (serves only **non-required** keys — the interface
/// class trio; a missing device-required key skips the whole entry).
int _intOr(Object? v, int fallback) => v is int ? v : fallback;

String? _stringOr(Object? primary, Object? fallback) {
  if (primary is String && primary.isNotEmpty) return primary;
  if (fallback is String && fallback.isNotEmpty) return fallback;
  return null;
}
