/// Parent-hub ioctl carrier: descriptor reads and connection info for a
/// device go through synchronous DeviceIoControl on its parent hub, not
/// through the device itself. Shared by `query*String` on unopened
/// devices and getDescriptor on open handles — single source of truth.
///
/// The descriptor ioctl pads its data area beyond what was transferred —
/// always trim to the descriptor's own declared length (bLength /
/// wTotalLength); see [trimDescriptor].
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../descriptors.dart';
import '../../exceptions.dart';
import 'win32_c.dart';
import 'windows_errors.dart';

/// Lightweight hub-handle + port binding (one open, many ioctls).
final class HubConnection {
  HubConnection._(this._handle, this.port);

  final int _handle;
  final int port;
  bool _closed = false;

  /// Last [open] failure code (valid when open returned null): read
  /// **immediately** after the CreateFileW refusal — the `free` in the
  /// finally block overwrites last error. All callers are synchronous on
  /// one isolate, so there is no interleaving.
  static int lastOpenError = 0;

  /// Last [rawDescriptor] ioctl failure code (valid when it returned
  /// null): read immediately for the same reason — the double `free` in
  /// the finally block overwrites it (a real 0x1f STALL otherwise drifts
  /// into a bogus Unknown).
  int lastDescriptorError = 0;

  /// Open a hub device interface path (synchronous handle).
  static HubConnection? open(String hubInterfacePath, int port) {
    final p = hubInterfacePath.toNativeUtf16();
    try {
      final h = createFileW(
        p,
        genericRead | genericWrite,
        fileShareReadWrite,
        nullptr,
        openExisting,
        0, // no OVERLAPPED — synchronous ioctl
        0,
      );
      if (h == invalidHandleValue) {
        lastOpenError = getLastError(); // read now — finally free comes later
        return null;
      }
      return HubConnection._(h, port);
    } finally {
      calloc.free(p);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    closeHandle(_handle);
  }

  /// Device descriptor + speed + bus address (one _EX call).
  HubConnectionInfo? queryConnectionInfo() {
    if (_closed) return null;
    final buf = calloc<Uint8>(
      64,
    ); // 35-byte head + pipe table (only the head is read)
    final returned = calloc<Uint32>();
    try {
      buf.cast<Uint32>().asTypedList(1)[0] = port;
      final ok = deviceIoControl(
        _handle,
        ioctlUsbGetNodeConnectionInformationEx,
        buf,
        64,
        buf,
        64,
        returned,
        nullptr,
      );
      if (ok == 0) return null;
      return parseConnectionInformationEx(
        Uint8List.fromList(buf.asTypedList(exOffsetPipeList)),
      );
    } finally {
      calloc.free(buf);
      calloc.free(returned);
    }
  }

  /// _V2 Flags (speed bits, Win8+): input ConnectionIndex + Length=16 +
  /// protocol bits 0x07, output Flags@12 in the same buffer. Failure
  /// (older systems / ioctl refusal) → null; callers fall back to
  /// _EX.Speed.
  int? queryConnectionInfoV2Flags() {
    if (_closed) return null;
    final buf = calloc<Uint8>(16);
    final returned = calloc<Uint32>();
    try {
      final u32 = buf.cast<Uint32>().asTypedList(4);
      u32[0] = port;
      u32[1] = 16;
      u32[2] = usbProtocolsV2Input;
      u32[3] = 0;
      final ok = deviceIoControl(
        _handle,
        ioctlUsbGetNodeConnectionInformationExV2,
        buf,
        16,
        buf,
        16,
        returned,
        nullptr,
      );
      if (ok == 0) return null;
      return u32[3];
    } finally {
      calloc.free(buf);
      calloc.free(returned);
    }
  }

  /// GET_DESCRIPTOR_FROM_NODE_CONNECTION: 12-byte header + data area.
  ///
  /// Returns the **untrimmed** raw data area (full wLength, padding
  /// included) — trimming belongs to [trimDescriptor].
  Uint8List? rawDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    int length = hubDescriptorMaxLength,
  }) {
    if (_closed) {
      // Defensive: a null return must still carry this failure's code, not
      // a stale code left over from an earlier failure.
      lastDescriptorError = errorOperationAborted;
      return null;
    }
    final total = 12 + length;
    final buf = calloc<Uint8>(total);
    final returned = calloc<Uint32>();
    try {
      final u32 = buf.cast<Uint32>().asTypedList(3);
      final u16 = buf.cast<Uint16>().asTypedList(6);
      u32[0] = port;
      buf[4] = 0x80; // bmRequestType: device-receipt IN
      buf[5] = 0x06; // GET_DESCRIPTOR
      u16[3] = (descriptorType << 8) | descriptorIndex;
      u16[4] = language & 0xffff;
      u16[5] = length & 0xffff;
      final ok = deviceIoControl(
        _handle,
        ioctlUsbGetDescriptorFromNodeConnection,
        buf,
        total,
        buf,
        total,
        returned,
        nullptr,
      );
      if (ok == 0) {
        lastDescriptorError =
            getLastError(); // read now — finally free comes later
        return null;
      }
      // sublist already copies (sublistView exists for the no-copy case).
      return buf.asTypedList(total).sublist(12);
    } finally {
      calloc.free(buf);
      calloc.free(returned);
    }
  }

  /// rawDescriptor + trimming via [trimDescriptor] — the descriptor read
  /// on an already-open connection. Failure → null (error mapping is the
  /// caller's).
  Uint8List? descriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    int length = hubDescriptorMaxLength,
  }) {
    final raw = rawDescriptor(
      descriptorType: descriptorType,
      descriptorIndex: descriptorIndex,
      language: language,
      length: length,
    );
    if (raw == null) return null;
    return trimDescriptor(raw, descriptorType);
  }
}

/// Head-field view of _EX (the pipe table is not consumed).
final class HubConnectionInfo {
  const HubConnectionInfo({
    required this.deviceDescriptor,
    required this.currentConfigurationValue,
    required this.speedCode,
    required this.isHub,
    required this.deviceAddress,
    required this.numberOfOpenPipes,
    required this.connectionStatusCode,
  });

  final Uint8List deviceDescriptor; // 18 bytes
  final int currentConfigurationValue;
  final int speedCode; // usbDeviceSpeed* value domain
  final bool isHub;
  final int deviceAddress;
  final int numberOfOpenPipes;
  final int connectionStatusCode;
}

/// _EX output head (≤35 bytes) → [HubConnectionInfo]; null on short
/// input or malformed descriptor.
@visibleForTesting
HubConnectionInfo? parseConnectionInformationEx(Uint8List head) {
  if (head.length < exOffsetPipeList) return null;
  final desc = Uint8List.sublistView(
    head,
    exOffsetDeviceDescriptor,
    exOffsetDeviceDescriptor + 18,
  );
  if (desc[0] != 18 || desc[1] != 1) return null; // bLength/bDescriptorType
  int le32(int off) =>
      head[off] |
      head[off + 1] << 8 |
      head[off + 2] << 16 |
      head[off + 3] << 24;
  return HubConnectionInfo(
    deviceDescriptor: Uint8List.fromList(desc),
    currentConfigurationValue: head[exOffsetCurrentConfigurationValue],
    speedCode: head[exOffsetSpeed],
    isHub: head[exOffsetDeviceIsHub] != 0,
    deviceAddress:
        head[exOffsetDeviceAddress] | head[exOffsetDeviceAddress + 1] << 8,
    numberOfOpenPipes: le32(exOffsetNumberOfOpenPipes),
    connectionStatusCode: le32(exOffsetConnectionStatus),
  );
}

/// Raw ioctl data area → exactly-sized descriptor bytes.
///
/// Trimming by type: DEVICE → bLength (18); CONFIGURATION / BOS →
/// wTotalLength from the header; STRING and others → bLength (falling
/// back to the full buffer when out of range).
@visibleForTesting
Uint8List trimDescriptor(Uint8List raw, int descriptorType) {
  if (raw.isEmpty) return raw;
  final declared = switch (descriptorType) {
    usbDescriptorTypeConfiguration ||
    usbDescriptorTypeBos => raw.length >= 4 ? raw[2] | raw[3] << 8 : 0,
    _ => raw[0],
  };
  if (declared > 0 && declared <= raw.length) {
    return Uint8List.sublistView(raw, 0, declared);
  }
  return raw;
}

/// Descriptor-read orchestration (shared by unopened devices and
/// handles): devinst → parent hub → interface path → open → ioctl →
/// trim. A vanished devnode/parent hub → [UsbDisconnectedException];
/// ioctl failures go through [mapWinControlError] (the hub relays ep0
/// requests, so STALL / kernel-timeout codes match the WinUSB control
/// path).
Uint8List hubQueryDescriptor(
  int devinst, {
  required int descriptorType,
  required int descriptorIndex,
  int language = 0,
  int length = hubDescriptorMaxLength,
}) {
  final conn = openParentHubConnection(devinst);
  try {
    final trimmed = conn.descriptor(
      descriptorType: descriptorType,
      descriptorIndex: descriptorIndex,
      language: language,
      length: length,
    );
    if (trimmed == null) {
      // The failure code was captured at the ioctl refusal point — calling
      // getLastError() here would read the residue left by the two frees
      // in rawDescriptor's finally block.
      final err = conn.lastDescriptorError;
      throw mapWinControlError(
        err,
        'GET_DESCRIPTOR(type $descriptorType, index $descriptorIndex)',
      );
    }
    return trimmed;
  } finally {
    conn.close();
  }
}

/// Default descriptor-read entry (shared by backend.getDescriptorFor and
/// handle getDescriptor): language==0 falls back to 0x0409, except for
/// string index 0 (the LANGID query itself, wIndex always 0).
Uint8List descriptorFromHub(
  int devinst, {
  required int descriptorType,
  required int descriptorIndex,
  int language = 0,
}) {
  return hubQueryDescriptor(
    devinst,
    descriptorType: descriptorType,
    descriptorIndex: descriptorIndex,
    language: hubDescriptorLanguage(descriptorType, descriptorIndex, language),
  );
}

/// wIndex decision for the hub ioctl path: string index 0 (LANGID query)
/// passes the caller's value through; other string reads fall back to
/// 0x0409 when language==0; non-string types pass through (language is
/// meaningless).
@visibleForTesting
int hubDescriptorLanguage(
  int descriptorType,
  int descriptorIndex,
  int language,
) {
  if (descriptorType != usbDescriptorTypeString) return language;
  if (descriptorIndex == 0) return language; // LANGID query: wIndex stays 0
  return language == 0 ? 0x0409 : language;
}

/// devinst → parent hub connection (port from DEVPKEY_Device_Address).
HubConnection openParentHubConnection(int devinst) {
  final parent = calloc<Uint32>();
  try {
    if (cmGetParent(parent, devinst, 0) != crSuccess) {
      throw UsbDisconnectedException(
        'dusb: device devnode already gone (CM_Get_Parent failed) — '
        'unplugged or re-enumerated between snapshot and query',
      );
    }
    final hubPath = _hubInterfacePathFor(parent.value);
    if (hubPath == null) {
      throw UsbDisconnectedException(
        'dusb: parent hub device interface path unavailable — device unplugged, or the hub stack is abnormal',
      );
    }
    final port = devnodeUint32Property(devinst, devpropKeyDeviceAddress);
    final conn = HubConnection.open(hubPath, port ?? 0);
    if (conn == null) {
      throw UsbDisconnectedException(
        'dusb: parent hub open failed (GetLastError '
        '${HubConnection.lastOpenError}) — device unplugged, or permission '
        'denied',
      );
    }
    return conn;
  } finally {
    calloc.free(parent);
  }
}

/// devinst → canonical instance ID (case-preserving; null on failure).
String? deviceInstanceIdOf(int devinst) {
  final buf = calloc<Uint16>(1024);
  try {
    if (cmGetDeviceIdW(devinst, buf.cast(), 1024, 0) != crSuccess) return null;
    return buf.cast<Utf16>().toDartString();
  } finally {
    calloc.free(buf);
  }
}

/// devinst → child devnode list (CM_Get_Child then CM_Get_Sibling to the
/// end). No children / query failure → empty list.
List<int> devnodeChildren(int devinst) {
  final out = <int>[];
  final cur = calloc<Uint32>();
  try {
    if (cmGetChild(cur, devinst, 0) != crSuccess) return const [];
    while (true) {
      out.add(cur.value);
      if (cmGetSibling(cur, cur.value, 0) != crSuccess) break;
    }
    return out;
  } finally {
    calloc.free(cur);
  }
}

/// devnode single-value string property — empty string becomes null.
String? devnodeStringProperty(int devinst, Pointer<Uint8> key) {
  final type = calloc<Uint32>();
  final size = calloc<Uint32>()..value = 2048;
  final buf = calloc<Uint8>(2048);
  try {
    final cr = cmGetDevNodePropertyW(devinst, key, type, buf, size, 0);
    if (cr != crSuccess) return null;
    if (type.value != devpropTypeString) return null;
    return decodeDevPropString(buf, size.value);
  } finally {
    calloc.free(type);
    calloc.free(size);
    calloc.free(buf);
  }
}

/// CM property buffer (UTF-16LE) → string: NUL-truncated, empty → null
/// (single source for both property readers). [byteLength] is in bytes;
/// an odd trailing byte is dropped.
@visibleForTesting
String? decodeDevPropString(Pointer<Uint8> buf, int byteLength) {
  final units = buf.cast<Uint16>().asTypedList(byteLength ~/ 2);
  final s = String.fromCharCodes(units);
  final end = s.indexOf('\u0000');
  final v = end < 0 ? s : s.substring(0, end);
  return v.isEmpty ? null : v;
}

/// Device-interface-path single-value string property
/// (CM_Get_Device_Interface_PropertyW): call failure / type mismatch /
/// empty string → null. Decoding shares [decodeDevPropString].
String? deviceInterfaceStringProperty(
  String interfacePath,
  Pointer<Uint8> key,
) {
  final pathP = interfacePath.toNativeUtf16();
  final type = calloc<Uint32>();
  final size = calloc<Uint32>()..value = 2048;
  final buf = calloc<Uint8>(2048);
  try {
    final cr = cmGetDeviceInterfacePropertyW(pathP, key, type, buf, size, 0);
    if (cr != crSuccess) return null;
    if (type.value != devpropTypeString) return null;
    return decodeDevPropString(buf, size.value);
  } finally {
    calloc.free(pathP);
    calloc.free(type);
    calloc.free(size);
    calloc.free(buf);
  }
}

/// devnode single-value UINT32 property.
int? devnodeUint32Property(int devinst, Pointer<Uint8> key) {
  final type = calloc<Uint32>();
  final size = calloc<Uint32>()..value = 16;
  final buf = calloc<Uint8>(16);
  try {
    final cr = cmGetDevNodePropertyW(devinst, key, type, buf, size, 0);
    if (cr != crSuccess || type.value != devpropTypeUint32) return null;
    if (size.value < 4) return null;
    return buf[0] | buf[1] << 8 | buf[2] << 16 | buf[3] << 24;
  } finally {
    calloc.free(type);
    calloc.free(size);
    calloc.free(buf);
  }
}

/// devnode MULTI_SZ property (STRING_LIST).
List<String> devnodeStringListProperty(int devinst, Pointer<Uint8> key) {
  final type = calloc<Uint32>();
  final size = calloc<Uint32>()..value = 4096;
  final buf = calloc<Uint8>(4096);
  try {
    final cr = cmGetDevNodePropertyW(devinst, key, type, buf, size, 0);
    if (cr != crSuccess || type.value != devpropTypeStringList) return const [];
    final units = buf.cast<Uint16>().asTypedList(size.value ~/ 2);
    return parseMultiSz(units);
  } finally {
    calloc.free(type);
    calloc.free(size);
    calloc.free(buf);
  }
}

/// MULTI_SZ (UTF-16 units, double-NUL terminated) → string list.
@visibleForTesting
List<String> parseMultiSz(List<int> units) {
  final out = <String>[];
  var start = 0;
  for (var i = 0; i < units.length; i++) {
    if (units[i] == 0) {
      if (i == start) break; // double-NUL terminator
      out.add(String.fromCharCodes(units.sublist(start, i)));
      start = i + 1;
    }
  }
  return out;
}

/// Symbolic-link paths for an interface-class GUID (PRESENT flag filters
/// phantoms; [deviceId] optionally filters by instance ID).
List<String> deviceInterfaceList(Pointer<Void> guid, {String? deviceId}) {
  final idP = deviceId?.toNativeUtf16();
  final len = calloc<Uint32>();
  try {
    var cr = cmGetDeviceInterfaceListSizeW(
      len,
      guid,
      idP ?? nullptr,
      cmListFlagPresent,
    );
    if (cr != crSuccess) return const [];
    for (var attempt = 0; attempt < 4; attempt++) {
      final buf = calloc<Uint16>(len.value);
      try {
        cr = cmGetDeviceInterfaceListW(
          guid,
          idP ?? nullptr,
          buf,
          len.value,
          cmListFlagPresent,
        );
        if (cr == crSuccess) {
          return parseMultiSz(buf.asTypedList(len.value));
        }
        // Race window: re-read the size and retry (CR_BUFFER_SMALL).
        cmGetDeviceInterfaceListSizeW(
          len,
          guid,
          idP ?? nullptr,
          cmListFlagPresent,
        );
      } finally {
        calloc.free(buf);
      }
    }
    return const [];
  } finally {
    if (idP != null) calloc.free(idP);
    calloc.free(len);
  }
}

String? _hubInterfacePathFor(int hubDevinst) {
  final hubInst = deviceInstanceIdOf(hubDevinst);
  if (hubInst == null) return null;
  final paths = deviceInterfaceList(guidDevInterfaceUsbHub, deviceId: hubInst);
  return paths.isEmpty ? null : paths.first;
}
