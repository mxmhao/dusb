/// The USB descriptor tree (parsed read-only value objects) and
/// related enums. The parser is a platform-independent component:
/// backends supply only raw bytes; the tree is built only here.
///
/// All fields are spec-native values (no unit conversion); fields
/// whose meaning varies with speed/type keep their raw values,
/// documented as such.
///
/// Malformed input (truncation, illegal length fields, empty
/// configurations) is rejected with [FormatException]: a bad
/// descriptor is a **data** error, not a USB transfer error, and
/// does not surface through the exception family.
///
/// The sole exception is the raw blob walker [parseDescriptorBlob]:
/// a traversal tool is not a validator — bad tails **stop leniently**
/// (iteration ends without throwing, partial progress kept) and
/// entries are not interpreted.
library;

import 'dart:typed_data';

import 'debug_hints.dart';

/// bDescriptorType: device.
const int usbDescriptorTypeDevice = 0x01;

/// bDescriptorType: configuration.
const int usbDescriptorTypeConfiguration = 0x02;

/// bDescriptorType: string.
const int usbDescriptorTypeString = 0x03;

/// bDescriptorType: interface.
const int usbDescriptorTypeInterface = 0x04;

/// bDescriptorType: endpoint.
const int usbDescriptorTypeEndpoint = 0x05;

/// bDescriptorType: BOS (Binary Object Store). In its 5-byte header
/// `bLength` is always the header's own length, with the true total
/// in `wTotalLength` (same shape as configuration) — unlike strings,
/// where bLength is the total length.
const int usbDescriptorTypeBos = 0x0F;

/// Transfer direction. USB semantics: input (IN) = device → host;
/// output (OUT) = host → device.
enum UsbDirection { input, output }

/// Endpoint transfer type. Isochronous appears in descriptors only;
/// dusb provides no transfer API for it (out of scope).
enum UsbEndpointType { control, bulk, interrupt, isochronous }

/// Device speed. Unavailable speeds (platform query failure / out of
/// range) map to [unknown] — no fabricated tier (missing data beats
/// false data).
enum UsbSpeed {
  low,
  full,
  high,
  superSpeed,
  superSpeedPlus,

  /// Speed unavailable: query failure / platform value out of range /
  /// property missing. Applications should not branch on speed values
  /// (other than recognizing unknown).
  unknown,
}

/// The standard device descriptor.
final class UsbDeviceDescriptor {
  const UsbDeviceDescriptor({
    required this.usbVersion,
    required this.deviceClass,
    required this.deviceSubclass,
    required this.deviceProtocol,
    required this.maxPacketSize0,
    required this.vendorId,
    required this.productId,
    required this.deviceVersion,
    required this.manufacturerStringIndex,
    required this.productStringIndex,
    required this.serialNumberStringIndex,
    required this.numConfigurations,
  });

  /// bcdUSB, e.g. `0x0200`.
  final int usbVersion;

  /// bDeviceClass; `0` = declared per interface.
  final int deviceClass;
  final int deviceSubclass;
  final int deviceProtocol;

  /// Max packet size of endpoint 0.
  final int maxPacketSize0;

  final int vendorId;
  final int productId;

  /// bcdDevice, the firmware version.
  final int deviceVersion;

  /// String descriptor indices; `0` = not provided.
  final int manufacturerStringIndex;
  final int productStringIndex;
  final int serialNumberStringIndex;

  final int numConfigurations;
}

/// A configuration descriptor (with its interface/endpoint tree).
final class UsbConfigurationDescriptor {
  const UsbConfigurationDescriptor({
    required this.configurationValue,
    required this.maxPowerInMilliamps,
    required this.isSelfPowered,
    required this.supportsRemoteWakeup,
    required this.interfaces,
  });

  /// bConfigurationValue — the value to pass to `setConfiguration()`.
  final int configurationValue;

  /// Maximum power draw of this configuration (converted from 2 mA
  /// units).
  final int maxPowerInMilliamps;
  final bool isSelfPowered;
  final bool supportsRemoteWakeup;

  /// Interface descriptors (grouped by interfaceNumber, altSetting
  /// ascending).
  final List<UsbInterfaceDescriptor> interfaces;
}

/// An interface descriptor — one per alternate setting.
final class UsbInterfaceDescriptor {
  const UsbInterfaceDescriptor({
    required this.interfaceNumber,
    required this.alternateSetting,
    required this.interfaceClass,
    required this.interfaceSubclass,
    required this.interfaceProtocol,
    required this.stringIndex,
    required this.endpoints,
  });

  final int interfaceNumber;
  final int alternateSetting;

  /// bInterfaceClass — e.g. `0xff` vendor-specific, `0x03` HID.
  final int interfaceClass;
  final int interfaceSubclass;
  final int interfaceProtocol;

  /// iInterface; `0` = not provided.
  final int stringIndex;

  final List<UsbEndpointDescriptor> endpoints;
}

/// An endpoint descriptor.
final class UsbEndpointDescriptor {
  const UsbEndpointDescriptor({
    required this.endpointAddress,
    required this.direction,
    required this.type,
    required this.maxPacketSize,
    required this.bInterval,
  });

  /// bEndpointAddress (including the direction bit), e.g. `0x81` =
  /// endpoint 1 IN.
  final int endpointAddress;
  final UsbDirection direction;
  final UsbEndpointType type;

  /// wMaxPacketSize. IN submission lengths must be multiples of it.
  final int maxPacketSize;

  /// bInterval raw value — semantics vary with speed and endpoint
  /// type (polling interval / NAK rate); interpret per spec when
  /// needed.
  final int bInterval;
}

// ---------------------------------------------------------------------------
// Parsers (platform-independent: backends supply raw bytes; the tree
// is built only here)
// ---------------------------------------------------------------------------

/// Parses a standard device descriptor (18 bytes).
///
/// Checks: length ≥ 18, bLength == 18, bDescriptorType == 1 (DEVICE).
/// Multi-byte fields read as USB little-endian. Malformed input
/// throws [FormatException].
UsbDeviceDescriptor parseDeviceDescriptor(Uint8List bytes) {
  if (bytes.length < 18) {
    throw FormatException(
      'device descriptor truncated: ${bytes.length} bytes < 18 (bLength declares 18)',
    );
  }
  if (bytes[0] != 18) {
    throw FormatException(
      'device descriptor bLength invalid: 0x${bytes[0].toRadixString(16)} (must be 18)',
    );
  }
  if (bytes[1] != usbDescriptorTypeDevice) {
    throw FormatException(
      'device descriptor bDescriptorType invalid: '
      '0x${bytes[1].toRadixString(16)} (must be 0x01)',
    );
  }
  return UsbDeviceDescriptor(
    usbVersion: bytes[2] | (bytes[3] << 8),
    deviceClass: bytes[4],
    deviceSubclass: bytes[5],
    deviceProtocol: bytes[6],
    maxPacketSize0: bytes[7],
    vendorId: bytes[8] | (bytes[9] << 8),
    productId: bytes[10] | (bytes[11] << 8),
    deviceVersion: bytes[12] | (bytes[13] << 8),
    manufacturerStringIndex: bytes[14],
    productStringIndex: bytes[15],
    serialNumberStringIndex: bytes[16],
    numConfigurations: bytes[17],
  );
}

/// Parses a full configuration-descriptor blob (configuration header
/// + the sub-descriptor chain within wTotalLength). Malformed input
/// throws [FormatException]: header must have bLength 9 / type 2;
/// wTotalLength must match the actual byte count **both ways**
/// (truncation and surplus both rejected); bNumInterfaces == 0
/// rejected, as is a non-zero declaration with none; the walk
/// rejects bLength == 0, boundary crossings, short segments,
/// while unknown types (class-specific / vendor) are skipped by
/// bLength, not interpreted. Interfaces keep stream order — the
/// spec shape (same-number runs, altSetting ascending) satisfies
/// the "grouped, ascending" contract on
/// [UsbConfigurationDescriptor.interfaces]; every level is frozen.
UsbConfigurationDescriptor parseConfigurationDescriptor(Uint8List blob) {
  if (blob.length < 9) {
    throw FormatException(
      'configuration descriptor truncated: ${blob.length} bytes < 9',
    );
  }
  if (blob[0] != 9) {
    throw FormatException(
      'configuration descriptor bLength invalid: 0x${blob[0].toRadixString(16)} (must be 9)',
    );
  }
  if (blob[1] != usbDescriptorTypeConfiguration) {
    throw FormatException(
      'configuration descriptor bDescriptorType invalid: '
      '0x${blob[1].toRadixString(16)} (must be 0x02)',
    );
  }
  final totalLength = blob[2] | (blob[3] << 8);
  if (totalLength != blob.length) {
    throw FormatException(
      'configuration descriptor wTotalLength $totalLength inconsistent '
      'with the actual byte count ${blob.length} (truncated, or extra '
      'bytes)',
    );
  }
  final numInterfaces = blob[4];
  if (numInterfaces == 0) {
    throw FormatException(
      'empty configuration: bNumInterfaces = 0 (no interfaces at all)',
    );
  }

  // Two-phase construction: mutable drafts during the walk, frozen
  // uniformly at the end — the read-only value-object promise holds
  // at every level (outer interfaces and each interface's endpoints
  // unmodifiable).
  final drafts = <_InterfaceDraft>[];
  var offset = 9;
  while (offset < blob.length) {
    if (blob.length - offset < 2) {
      throw FormatException(
        'subdescriptor header incomplete: only ${blob.length - offset} bytes left from offset $offset',
      );
    }
    final bLength = blob[offset];
    if (bLength == 0) {
      throw FormatException(
        'subdescriptor bLength = 0 (offset $offset; cannot advance)',
      );
    }
    if (offset + bLength > blob.length) {
      throw FormatException(
        'subdescriptor out of bounds: offset $offset declares $bLength '
        'bytes, ${blob.length - offset} remain (truncated mid-way)',
      );
    }
    switch (blob[offset + 1]) {
      case usbDescriptorTypeInterface:
        if (bLength < 9) {
          throw FormatException('interface descriptor bLength $bLength < 9');
        }
        drafts.add(
          _InterfaceDraft(
            blob[offset + 2],
            blob[offset + 3],
            blob[offset + 5],
            blob[offset + 6],
            blob[offset + 7],
            blob[offset + 8],
          ),
        );
      case usbDescriptorTypeEndpoint:
        if (bLength < 7) {
          throw FormatException('endpoint descriptor bLength $bLength < 7');
        }
        if (drafts.isEmpty) {
          throw FormatException(
            'endpoint descriptor before any interface descriptor (offset $offset)',
          );
        }
        final address = blob[offset + 2];
        final attributes = blob[offset + 3];
        drafts.last.endpoints.add(
          UsbEndpointDescriptor(
            endpointAddress: address,
            direction: address & 0x80 != 0
                ? UsbDirection.input
                : UsbDirection.output,
            type: switch (attributes & 0x03) {
              0 => UsbEndpointType.control,
              1 => UsbEndpointType.isochronous,
              2 => UsbEndpointType.bulk,
              _ => UsbEndpointType.interrupt,
            },
            maxPacketSize: blob[offset + 4] | (blob[offset + 5] << 8),
            bInterval: blob[offset + 6],
          ),
        );
      default:
        break; // class-specific / vendor custom: skip by bLength, unread.
    }
    offset += bLength;
  }

  if (drafts.isEmpty) {
    throw FormatException(
      'configuration tree inconsistent: bNumInterfaces = $numInterfaces but no interface descriptors',
    );
  }
  return UsbConfigurationDescriptor(
    configurationValue: blob[5],
    maxPowerInMilliamps: blob[8] * 2,
    isSelfPowered: (blob[7] & 0x40) != 0,
    supportsRemoteWakeup: (blob[7] & 0x20) != 0,
    interfaces: List.unmodifiable([
      for (final d in drafts)
        UsbInterfaceDescriptor(
          interfaceNumber: d.number,
          alternateSetting: d.altSetting,
          interfaceClass: d.cls,
          interfaceSubclass: d.subclass,
          interfaceProtocol: d.protocol,
          stringIndex: d.stringIndex,
          endpoints: List.unmodifiable(d.endpoints),
        ),
    ]),
  );
}

/// Walk-phase interface draft (frozen uniformly into
/// [UsbInterfaceDescriptor] at the end — read-only value objects at
/// every level).
class _InterfaceDraft {
  _InterfaceDraft(
    this.number,
    this.altSetting,
    this.cls,
    this.subclass,
    this.protocol,
    this.stringIndex,
  );

  final int number;
  final int altSetting;
  final int cls;
  final int subclass;
  final int protocol;
  final int stringIndex;
  final List<UsbEndpointDescriptor> endpoints = [];
}

/// Parses a string descriptor (bLength / bDescriptorType 3 / UTF-16LE
/// payload).
///
/// type != 3 rejected; an odd trailing byte (a device short-packet
/// leftover) is dropped without throwing — the kernel already copied
/// the actually-transferred bytes, the leftover carries no
/// information.
String parseStringDescriptor(Uint8List bytes) {
  if (bytes.length < 2) {
    throw FormatException(
      'string descriptor truncated: ${bytes.length} bytes < 2',
    );
  }
  if (bytes[1] != usbDescriptorTypeString) {
    throw FormatException(
      'string descriptor bDescriptorType invalid: '
      '0x${bytes[1].toRadixString(16)} (must be 0x03)',
    );
  }
  final units = (bytes.length - 2) ~/ 2;
  return String.fromCharCodes([
    for (var i = 0; i < units; i++) bytes[2 + i * 2] | (bytes[3 + i * 2] << 8),
  ]);
}

/// Parses the LANGID list of string descriptor zero index (USB 2.0
/// §9.6.7: a little-endian LANGID array after the two header bytes).
///
/// Same checking policy as [parseStringDescriptor]: type != 3 /
/// truncation (< 2 bytes) throw [FormatException]; an odd trailing
/// byte is dropped without throwing. An empty payload (bLength = 2)
/// = an empty LANGID list — a legal protocol shape, no throw.
List<int> parseStringDescriptorLanguages(Uint8List bytes) {
  if (bytes.length < 2) {
    throw FormatException('LANGID list truncated: ${bytes.length} bytes < 2');
  }
  if (bytes[1] != usbDescriptorTypeString) {
    throw FormatException(
      'LANGID list bDescriptorType invalid: '
      '0x${bytes[1].toRadixString(16)} (must be 0x03)',
    );
  }
  return [
    for (var i = 2; i + 1 < bytes.length; i += 2)
      bytes[i] | (bytes[i + 1] << 8),
  ];
}

// ---------------------------------------------------------------------------
// Raw blob traversal (lenient stop)
// ---------------------------------------------------------------------------

/// One raw descriptor entry.
///
/// The walker does not interpret entry contents: typed parsing
/// belongs to the `parse*` functions; class-specific / vendor /
/// capability descriptors are handed to the caller as raw bytes (the
/// expected consumer face for BOS / vendor-defined descriptor
/// parsing).
final class UsbRawDescriptor {
  const UsbRawDescriptor({
    required this.descriptorType,
    required this.length,
    required this.bytes,
  });

  /// bDescriptorType (the second header byte).
  final int descriptorType;

  /// bLength (the first header byte) = this entry's total length =
  /// [bytes].length (header's two bytes included).
  final int length;

  /// The whole descriptor's bytes (bLength / bDescriptorType header
  /// included) — an independent copy of the blob; later blob
  /// modifications don't bleed through.
  final Uint8List bytes;
}

/// Walks a raw descriptor blob (a descriptor chain stepped by
/// bLength from the first byte). **Lenient stop** — a traversal tool
/// is not a validator, deliberately unlike the typed parsers'
/// FormatException face: three kinds of bad tail **end iteration
/// without throwing**, keeping already-produced entries — a leftover
/// tail < 2 bytes (silent stop); `bLength < 2` (zero-filled tails
/// included; one-time `descriptor-blength-too-small` hint via
/// [debugHintLog]); `bLength` beyond the remaining bytes (one-time
/// `descriptor-blength-out-of-bounds` hint). An empty or wholly bad
/// blob yields an empty list. No IO, no backend dependency; entry
/// bytes are independent copies. Typical consumer: parsing BOS /
/// vendor descriptors from [UsbDeviceHandle.getDescriptor] bytes.
List<UsbRawDescriptor> parseDescriptorBlob(Uint8List blob) {
  final items = <UsbRawDescriptor>[];
  var offset = 0;
  while (offset < blob.length) {
    final remaining = blob.length - offset;
    if (remaining < 2) break; // tail < 2 bytes: silent stop branch.
    final bLength = blob[offset];
    if (bLength < 2) {
      hintDescriptorBLengthTooSmall(offset, bLength);
      break;
    }
    if (bLength > remaining) {
      hintDescriptorBLengthOutOfBounds(offset, bLength, remaining);
      break;
    }
    items.add(
      UsbRawDescriptor(
        descriptorType: blob[offset + 1],
        length: bLength,
        bytes: blob.sublist(offset, offset + bLength),
      ),
    );
    offset += bLength;
  }
  return List.unmodifiable(items);
}
