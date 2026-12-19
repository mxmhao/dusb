/// Claim-path resolution and driver enforcement: `(devinst, interface
/// number)` → `(WinUSB device interface path, first interface of the
/// carrying group)`:
/// - whole-device driver WinUSB → USB_DEVICE GUID interface path, first
///   interface always 0;
/// - usbccgp → child PDO location (`&MI_nn` tag, largest ≤ target) →
///   child driver check → registry DeviceInterfaceGUIDs → custom-GUID
///   interface path, first interface = the child PDO's number;
/// - anything else → [UsbIncompatibleDriverException] (constructors in
///   windows_drivers.dart).
///
/// Handle opening and the group-sharing model live in
/// windows_device_handle.dart.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../../exceptions.dart';
import 'win32_c.dart';
import 'windows_drivers.dart';
import 'windows_hub.dart';

/// Claim resolution result: WinUSB device interface path + the carrying group's first interface number.
final class ResolvedClaimTarget {
  const ResolvedClaimTarget({required this.path, required this.firstInterface});

  /// `\\?\USB#...#{guid}` symbolic-link path (the CreateFileW target).
  final String path;

  /// First interface of the group (0 for whole-device WinUSB; the child
  /// PDO's &MI number for usbccgp). Other interfaces derive via
  /// WinUsb_GetAssociatedInterface(delta − 1).
  final int firstInterface;
}

/// Hardware ID → usbccgp child PDO interface number (2 hex digits after
/// the **last** `&MI_` occurrence).
int? parseHardwareIdInterfaceNumber(String hardwareId) {
  final i = hardwareId.lastIndexOf('&MI_');
  if (i < 0) return null;
  final tail = hardwareId.substring(i + 4); // '&MI_'.length == 4
  if (tail.length < 2) return null;
  return int.tryParse(tail.substring(0, 2), radix: 16);
}

/// Pick the child PDO carrying the target interface: the entry with the
/// **largest** interface number that is ≤ [target] (null = no `&MI_` tag;
/// nearest carrier below the target for multi-interface PDOs). Returns
/// the index, or -1 when no candidate exists.
int selectUsbccgpChildIndex(List<int?> childInterfaceNumbers, int target) {
  var best = -1;
  var bestNum = -1;
  for (var i = 0; i < childInterfaceNumbers.length; i++) {
    final n = childInterfaceNumbers[i];
    if (n == null || n > target || n <= bestNum) continue;
    bestNum = n;
    best = i;
  }
  return best;
}

/// Enforcement + path resolution entry point (the whole system-call
/// surface of the claim synchronous section). Throws synchronously:
/// [UsbDisconnectedException] / [UsbNotFoundException] /
/// [UsbIncompatibleDriverException].
ResolvedClaimTarget resolveClaimTarget(
  int devinst,
  String instanceId,
  int interfaceNumber,
) {
  final driver = devnodeStringProperty(devinst, devpropKeyDeviceService);
  if (driver == null) {
    // Branch 2: query failure — hints suggest retrying first.
    throw driverQueryFailed();
  }
  if (isWinUsbService(driver)) {
    // Whole-device WinUSB: the interface path always exists (enumeration
    // came from this GUID's list), so a miss means it vanished between
    // query and open. First interface is always 0.
    final paths = deviceInterfaceList(
      guidDevInterfaceUsbDevice,
      deviceId: instanceId,
    );
    if (paths.isEmpty) {
      throw UsbDisconnectedException(
        'dusb: the WinUSB device interface path for $instanceId is '
        'unavailable — unplugged or re-enumerated between claim and open',
      );
    }
    return ResolvedClaimTarget(path: paths.first, firstInterface: 0);
  }
  if (isCompositeParentService(driver)) {
    return _resolveUsbccgpChild(devinst, interfaceNumber);
  }
  // Branch 1: whole-device driver is neither WinUSB nor usbccgp.
  throw deviceDriverIncompatible(driver);
}

/// usbccgp branch: child PDO location → child driver check → registry GUID → interface path.
ResolvedClaimTarget _resolveUsbccgpChild(int devinst, int interfaceNumber) {
  final children = devnodeChildren(devinst);
  final numbers = [for (final c in children) usbccgpChildInterfaceNumber(c)];
  final idx = selectUsbccgpChildIndex(numbers, interfaceNumber);
  if (idx < 0) {
    throw UsbNotFoundException(
      'dusb: interface $interfaceNumber nonexistent (no &MI_ carrier at '
      'or under that number among the usbccgp child PDOs)',
    );
  }
  final child = children[idx];
  final childDriver = devnodeStringProperty(child, devpropKeyDeviceService);
  if (childDriver == null) {
    // Child driver query failure — same shape as branch 2.
    throw driverQueryFailed();
  }
  if (!isWinUsbService(childDriver)) {
    // Branch 3: child interface driver is not WinUSB (HidUsb etc.).
    throw interfaceDriverIncompatible(childDriver);
  }
  final path = _winUsbChildInterfacePath(child);
  if (path == null) {
    // Branch 4: registry key / GUID value / path unavailable.
    throw winUsbMissingInterfaceGuid();
  }
  return ResolvedClaimTarget(path: path, firstInterface: numbers[idx]!);
}

/// Child PDO's first parsable HardwareIds entry → interface number
/// (null when unparsable). Shared with the usbccgp interface-string
/// fill-in in windows_probe.
int? usbccgpChildInterfaceNumber(int child) {
  for (final hwId in devnodeStringListProperty(
    child,
    devpropKeyDeviceHardwareIds,
  )) {
    final n = parseHardwareIdInterfaceNumber(hwId);
    if (n != null) return n;
  }
  return null;
}

/// usbccgp child PDO → its custom-GUID device interface path (first
/// PRESENT entry). Any step failing → null.
String? _winUsbChildInterfacePath(int child) {
  final guid = calloc<Uint8>(16);
  try {
    if (!_readInterfaceGuid(child, guid)) return null;
    final childInstanceId = deviceInstanceIdOf(child);
    if (childInstanceId == null) return null;
    final paths = deviceInterfaceList(
      guid.cast<Void>(),
      deviceId: childInstanceId,
    );
    return paths.isEmpty ? null : paths.first;
  } finally {
    calloc.free(guid);
  }
}

/// DeviceInterfaceGUIDs (MULTI_SZ, first element) / DeviceInterfaceGUID
/// (SZ) from the child PDO hardware key → 16-byte GUID (plural form
/// first, singular fallback).
bool _readInterfaceGuid(int child, Pointer<Uint8> out16) {
  final hkey = calloc<IntPtr>();
  try {
    if (cmOpenDevNodeKey(
          child,
          keyRead,
          0,
          regDispositionOpenExisting,
          hkey,
          cmRegistryHardware,
        ) !=
        crSuccess) {
      return false;
    }
    try {
      final list = _regValueFirstString(hkey.value, 'DeviceInterfaceGUIDs');
      final text = (list != null && list.isNotEmpty)
          ? list
          : _regValueFirstString(hkey.value, 'DeviceInterfaceGUID');
      if (text == null || text.isEmpty) return false;
      final canonical = text.startsWith('{') ? text : '{$text}';
      final p = canonical.toNativeUtf16();
      try {
        return iidFromString(p, out16) == sOk;
      } finally {
        calloc.free(p);
      }
    } finally {
      regCloseKey(hkey.value);
    }
  } finally {
    calloc.free(hkey);
  }
}

/// Hardware-key value (SZ / MULTI_SZ both allowed) → first string
/// (NUL-truncated); ERROR_MORE_DATA retries once, other failures → null.
String? _regValueFirstString(int hkey, String name) {
  final nameP = name.toNativeUtf16();
  final size = calloc<Uint32>()..value = 128; // GUID text ≤ 78 chars
  var buf = calloc<Uint8>(size.value);
  try {
    for (var attempt = 0; attempt < 3; attempt++) {
      final r = regGetValueW(
        hkey,
        nullptr,
        nameP,
        rrfRtRegSz | rrfRtRegMultiSz,
        nullptr,
        buf,
        size,
      );
      if (r == errorSuccess) {
        final units = buf.cast<Uint16>().asTypedList(size.value ~/ 2);
        var end = units.indexOf(0);
        if (end < 0) end = units.length;
        return String.fromCharCodes(units.sublist(0, end));
      }
      if (r != errorMoreData || attempt == 2) return null;
      calloc.free(buf);
      buf = calloc<Uint8>(size.value);
    }
    return null;
  } finally {
    calloc.free(nameP);
    calloc.free(size);
    calloc.free(buf);
  }
}
