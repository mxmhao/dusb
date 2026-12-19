/// Shared IOKit registry-property reads for the macOS backend:
/// enumeration probing and interface-number matching (claim path) share
/// one implementation and one key table (the single source of truth for
/// key names). CFNumber is commonly stored as Float64 (read as Float64,
/// then truncate); CFString and numeric forms are both tolerated.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'iokit_c.dart';

/// Reads an entry's own properties (this entry only — parent-chain
/// mixing pollutes locationID), filtered by [probeKeys]. A failed read
/// returns an empty map.
Map<String, Object?> readRegistryProperties(int entry) {
  final dictPtr = calloc<Pointer<Void>>();
  // Hoisted above try: Create-rule output belongs to the caller —
  // releasing only on the success path would leak on a throw inside the
  // loop. The finally null-guards the early-return branch (dict may be
  // unset; cfRelease(nullptr) is unsafe).
  Pointer<Void> dict = nullptr;
  try {
    final kr = createCFProperties(
      entry,
      dictPtr,
      nullptr, // kCFAllocatorDefault
      0, // read only this entry's own properties
    );
    if (kr != kIOReturnSuccess || dictPtr.value == nullptr) return const {};
    dict = dictPtr.value;
    final out = <String, Object?>{};
    for (final key in probeKeys) {
      final value = _dictGet(dict, key);
      if (value == nullptr) continue;
      final dart = _cfToDart(value);
      if (dart != null) out[key] = dart;
    }
    return out;
  } finally {
    if (dict != nullptr) cfRelease(dict);
    calloc.free(dictPtr);
  }
}

/// Probe key set (nusb's enumeration key set + descriptor-rebuild fields
/// + interface-number matching). **Single source of truth for key
/// names**: reads filter strictly by this table and every key literal in
/// this directory must be a subset of it — a typo'd key shows up as a
/// missing key (claim cannot find the interface / enumeration skips),
/// never as a silent fallback. Sections: **device-required** = the first
/// 14 keys (the full [descriptorRebuildKeys] set + `locationID` /
/// `USB Address`; missing any one → the probe returns null);
/// **device-optional** = speed (missing → `UsbSpeed.unknown`, never
/// invented) + three strings (missing → null); **interface** =
/// probeInterfaces (`bInterfaceNumber` required, class trio → 0).
const List<String> probeKeys = [
  // ---- Device-required (missing any → probeUsbDevice returns null; the
  //      12 rebuild keys must match descriptorRebuildKeys) ----
  'locationID',
  'idVendor',
  'idProduct',
  'USB Address',
  'bcdUSB',
  'bcdDevice',
  'bDeviceClass',
  'bDeviceSubClass',
  'bDeviceProtocol',
  'bMaxPacketSize0',
  'iManufacturer',
  'iProduct',
  'iSerialNumber',
  'bNumConfigurations',
  // ---- Device-optional (missing → unknown / null; never invented) ----
  'Device Speed',
  'kUSBVendorString',
  'kUSBProductString',
  'kUSBSerialNumberString',
  'USB Vendor Name',
  'USB Product Name',
  'USB Serial Number',
  // ---- Interface face (probeInterfaces) ----
  'bInterfaceNumber',
  'bInterfaceClass',
  'bInterfaceSubClass',
  'bInterfaceProtocol',
  'kUSBString',
  'USB Interface Name',
  // ---- Controller face (listBuses probe; locationID reuses the device
  //      key) ----
  'IOClass',
  'IOProviderClass',
  'CFBundleIdentifier',
];

/// Device-descriptor rebuild key set: the registry fields consumed by
/// `MacOsDeviceHandle._rebuildDeviceDescriptor` (same key set as nusb's
/// `device_descriptor_from_fields`). The probe-required set is this plus
/// `locationID` / `USB Address` — enumeration visible ⇒ rebuild always
/// succeeds (no "listed but open throws" trap); changing this table
/// requires syncing `_rebuildDeviceDescriptor` (and vice versa).
const List<String> descriptorRebuildKeys = [
  'bcdUSB',
  'bDeviceClass',
  'bDeviceSubClass',
  'bDeviceProtocol',
  'bMaxPacketSize0',
  'idVendor',
  'idProduct',
  'bcdDevice',
  'iManufacturer',
  'iProduct',
  'iSerialNumber',
  'bNumConfigurations',
];

Pointer<Void> _dictGet(Pointer<Void> dict, String key) {
  // keyCStr must be held in a variable: toNativeUtf8's native buffer
  // belongs to the caller — inlining it would leak continuously on the
  // hot path (~30 keys × entry × enumeration round). The double
  // try/finally also covers a throw during construction.
  final keyCStr = key.toNativeUtf8();
  try {
    final keyPtr = stringCreateWithCString(
      nullptr,
      keyCStr,
      kCFStringEncodingUTF8,
    );
    try {
      if (keyPtr == nullptr) return nullptr;
      // Get rule: the value belongs to the dict, never released here.
      return dictGetValue(dict, keyPtr);
    } finally {
      if (keyPtr != nullptr) cfRelease(keyPtr);
    }
  } finally {
    calloc.free(keyCStr);
  }
}

/// Recursively searches the parent chain for the `name` property and
/// converts it to a string (controller instance-level nub names; same
/// semantics as nusb options=0x3).
///
/// Deliberately separate from this-entry-only [readRegistryProperties]:
/// parent-chain mixing pollutes locationID, so this serves only the one
/// key known to live on ancestors. The `name` property is CFData ASCII
/// with a trailing NUL — the NUL is stripped; a miss or type mismatch
/// → null.
String? searchNameProperty(int entry) {
  final plane = 'IOService'.toNativeUtf8();
  final keyCStr = 'name'.toNativeUtf8();
  // The key is a CFStringRef (opaque CF object) — build it with
  // CFStringCreateWithCString (passing raw C-string bytes = SEGV).
  final key = stringCreateWithCString(nullptr, keyCStr, kCFStringEncodingUTF8);
  try {
    if (key == nullptr) return null;
    final value = registryEntrySearchCFProperty(
      entry,
      plane,
      key,
      nullptr, // kCFAllocatorDefault
      0x3, // kIORegistryIterateParents | kIORegistryIterateRecursively
    );
    if (value == nullptr) return null;
    try {
      if (cfGetTypeID(value) != cfDataGetTypeID()) return null;
      final len = dataGetLength(value);
      final ptr = dataGetBytePtr(value);
      // Strip the NUL (CFData carries a trailing NUL; the non-NUL
      // prefix is the name).
      final bytes = ptr.asTypedList(len);
      final end = bytes.indexOf(0);
      return String.fromCharCodes(bytes, 0, end < 0 ? len : end);
    } finally {
      cfRelease(value);
    }
  } finally {
    if (key != nullptr) cfRelease(key);
    // calloc.free on a toNativeUtf8 buffer is a correct pairing: the
    // Utf8 extension family and the calloc family share one underlying
    // free function.
    calloc.free(keyCStr);
    calloc.free(plane);
  }
}

Object? _cfToDart(Pointer<Void> value) {
  final typeId = cfGetTypeID(value);
  if (typeId == cfNumberGetTypeID()) {
    final buf = calloc<Double>();
    try {
      if (numberGetValue(value, kCFNumberFloat64Type, buf.cast()) == 0) {
        return null;
      }
      final v = buf.value;
      // Integer-valued properties (locationID / vid / pid ...) stay
      // lossless well within 2^53.
      return v == v.truncateToDouble() ? v.toInt() : v;
    } finally {
      calloc.free(buf);
    }
  }
  if (typeId == cfStringGetTypeID()) {
    // Two-phase read: a fixed small buffer drops overlong strings
    // entirely (CFStringGetCString returns false → null) — probe the
    // UTF-16 length first, then allocate the UTF-8 upper bound
    // (4×len+1: worst case 3B per unit, surrogate pairs 2 units → 4B).
    final len = stringGetLength(value);
    final capacity = len * 4 + 1;
    final buf = calloc<Uint8>(capacity).cast<Utf8>();
    try {
      if (stringGetCString(value, buf, capacity, kCFStringEncodingUTF8) == 0) {
        return null;
      }
      return buf.toDartString();
    } finally {
      calloc.free(buf.cast());
    }
  }
  return null; // CFBoolean / CFData etc. are outside the accepted set.
}
