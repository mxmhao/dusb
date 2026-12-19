// Descriptor vector library checks: a mix of golden captures from real
// devices and synthetic boundary vectors.
//
// This file asserts the vectors themselves (metadata triple, hex
// decodability, golden byte layout independently checked against the USB
// spec — expectations come from the spec field layout, never from this
// library's parser code).
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

/// Walk a config blob's sub-descriptors (stepping by bLength after the
/// 9-byte config header, independent of the parser): interface number set,
/// alt set per interface, misc type set (type outside {interface 4,
/// endpoint 5}), and non-standard length set (bLength outside {7, 9}) —
/// byte-level evidence for the pathological families.
class _ConfigShape {
  _ConfigShape(this.interfaces, this.alts, this.miscTypes, this.oddLengths);
  final Set<int> interfaces;
  final Map<int, Set<int>> alts;
  final Set<int> miscTypes;
  final Set<int> oddLengths;
}

_ConfigShape _walkConfig(List<int> blob) {
  var i = 9; // start after the 9-byte config header
  final interfaces = <int>{};
  final alts = <int, Set<int>>{};
  final miscTypes = <int>{};
  final oddLengths = <int>{};
  while (i < blob.length) {
    final length = blob[i];
    final type = blob[i + 1];
    if (type == 0x04) {
      interfaces.add(blob[i + 2]);
      (alts[blob[i + 2]] ??= {}).add(blob[i + 3]);
    } else if (type != 0x05) {
      miscTypes.add(type);
    }
    if (length != 7 && length != 9) oddLengths.add(length);
    i += length;
  }
  expect(
    i,
    blob.length,
    reason: 'the sub-descriptor chain must walk exactly wTotalLength',
  );
  return _ConfigShape(interfaces, alts, miscTypes, oddLengths);
}

void main() {
  final vectors = loadDescriptorVectors();

  test(
    'both source kinds in place from the first batch: golden mainline + synthetic boundaries',
    () {
      final golden = vectors.where((v) => v.isGolden).toList();
      final synthetic = vectors.where((v) => v.isSynthetic).toList();
      expect(golden.length, greaterThanOrEqualTo(3));
      expect(synthetic.length, greaterThanOrEqualTo(3));
      expect(
        synthetic.map((v) => v.boundary).toSet(),
        containsAll(['truncated', 'illegal-length', 'zero-config']),
        reason:
            'the first synthetic batch must cover the three named boundary kinds',
      );
    },
  );

  test(
    'first seed = the three --demo anchors (flash-drive primary anchor / HID gamepad secondary anchor / Win anchor placeholder)',
    () {
      final golden = vectors.where((v) => v.isGolden).toList();
      expect(
        golden.map((v) => v.vid).toSet(),
        containsAll(['0951', '16c0', '1234']),
        reason:
            'one-to-one with the three --demo anchor samples in bin/dusb.dart '
            '(expansion batches only add, never remove — the equality '
            'assertion opens up when the recording expands)',
      );
      for (final v in golden) {
        expect(v.origin, isNotEmpty, reason: '${v.name}: origin note required');
        expect(
          v.platform,
          isNotEmpty,
          reason: '${v.name}: capture platform required',
        );
      }
    },
  );

  test('real-machine expansion batch: linux golden ≥3 + string keys = true indexes', () {
    final linuxGolden = vectors
        .where((v) => v.isGolden && v.platform == 'linux')
        .toList();
    expect(
      linuxGolden.length,
      greaterThanOrEqualTo(3),
      reason:
          'acceptance criterion: descriptor-vector expansion with ≥3 real-machine samples',
    );
    for (final v in linuxGolden) {
      final d = v.deviceDescriptor;
      // Keys are the true USB string indices (observed order is not
      // always 1/2/3 — ASM105x = 2/3/1, Synaptics = 0/0/1; keying by
      // position would read the serial as the manufacturer).
      expect(
        v.strings.keys.toSet(),
        {d[14], d[15], d[16]}..remove(0),
        reason:
            '${v.name}: strings keys must map one-to-one onto the non-zero device-descriptor indexes',
      );
    }
    // Directed carrier for the position-order trap: ASM105x iMfg=2/iProd=3/iSer=1.
    final asm = linuxGolden.singleWhere((v) => v.vid == '174c');
    expect(asm.strings[2], 'ASMT');
    expect(asm.strings[3], 'ASM105x');
    expect(asm.strings[1], '00000000000000000000');
    expect(
      fakeDeviceFromVector(asm).info.manufacturer,
      'ASMT',
      reason:
          'the fake enumeration view derives by descriptor index (not by position 1/2/3)',
    );
    // The opposite pole: Synaptics has no manufacturer/product strings,
    // only iSerial=1.
    final syn = linuxGolden.singleWhere((v) => v.vid == '06cb');
    expect(syn.strings.keys, {1});
    expect(fakeDeviceFromVector(syn).info.manufacturer, isNull);
  });

  test(
    'four pathological families covered (testing): multi-interface / multi-alt / misc / non-standard length',
    () {
      // Expectations come from walking the bytes of real sysfs captures
      // (independent of this library's parser).
      final shapes = {
        for (final v in vectors.where(
          (v) => v.isGolden && v.platform == 'linux',
        ))
          v.vid: _walkConfig(v.configurations.single.$2),
      };

      // Multiple interfaces: camera and bluetooth are both dual-interface
      // (IAD and composite carriers).
      expect(shapes['5986']!.interfaces, {0, 1});
      expect(shapes['0bda']!.interfaces, {0, 1});
      // Multiple alt settings: ASM105x IF0 has two alts (BOT+UAS), bluetooth
      // IF1 has six, the camera streaming interface twelve (alt 0 with zero
      // endpoints plus alts 1-11 with increasing isoc sizes).
      expect(shapes['174c']!.alts[0], {0, 1});
      expect(shapes['0bda']!.alts[1]!.length, 6);
      expect(shapes['5986']!.alts[1]!.length, 12);
      // Misc descriptors: IAD (0x0b) / class-specific (0x24, 0x25) on the
      // camera and SS endpoint companion (0x30) on the ASM105x — any type
      // outside {INTERFACE, ENDPOINT}.
      expect(shapes['5986']!.miscTypes, containsAll([0x0b, 0x24, 0x25]));
      expect(shapes['174c']!.miscTypes, containsAll([0x24, 0x30]));
      // Non-standard length combos: IAD 8B / companion 6B / class-specific
      // 4B (ASM) and variable-length CS (camera up to 46B) — bLength
      // outside {7, 9}.
      expect(shapes['174c']!.oddLengths, {4, 6});
      expect(shapes['5986']!.oddLengths, containsAll([8, 6, 46]));
    },
  );

  test(
    'golden device-descriptor byte layout independently checked (USB spec field offsets)',
    () {
      // Expectations read bytes directly per the USB 2.0 device descriptor
      // layout — no parser involved.
      final dt = vectors.singleWhere((v) => v.vid == '0951').deviceDescriptor;
      expect(dt.length, 18);
      expect(dt[0], 0x12, reason: 'bLength');
      expect(dt[1], 0x01, reason: 'bDescriptorType = DEVICE');
      expect(dt[8] | (dt[9] << 8), 0x0951, reason: 'idVendor (little-endian)');
      expect(
        dt[10] | (dt[11] << 8),
        0x1666,
        reason: 'idProduct (little-endian)',
      );
      expect(dt[17], 1, reason: 'bNumConfigurations');
      expect(dt[14], 1, reason: 'iManufacturer string index 1');

      final pad = vectors.singleWhere((v) => v.vid == '16c0').deviceDescriptor;
      expect(pad[8] | (pad[9] << 8), 0x16c0);
      expect(pad[10] | (pad[11] << 8), 0x05e1);
    },
  );

  test(
    'golden config interface/endpoint bytes checked against the USB spec (MSC BOT protocol 0x50 included)',
    () {
      // Hazard note: the demo source's protocol 80 is decimal (= 0x50 BOT)
      // and was once mistranscribed as 0x80 — this byte is independently
      // checked here.
      final dt = vectors.singleWhere((v) => v.vid == '0951');
      final blob = dt.configurations.single.$2;
      // The interface descriptor follows the 9-byte config header:
      // 09 04 bNum bAlt bEPs cls sub prot iIf
      expect(blob[9], 0x09, reason: 'interface bLength');
      expect(blob[10], 0x04, reason: 'bDescriptorType = INTERFACE');
      expect(blob[14], 0x08, reason: 'bInterfaceClass = Mass Storage');
      expect(blob[15], 0x06, reason: 'bInterfaceSubClass = SCSI');
      expect(
        blob[16],
        0x50,
        reason: 'bInterfaceProtocol = BOT (0x50, not 0x80)',
      );
      // First endpoint 0x81 bulk IN 512, after the 9-byte interface header.
      expect(blob[18 + 2], 0x81, reason: 'bEndpointAddress = 1 IN');
      expect(blob[18 + 3] & 0x03, 0x02, reason: 'transfer type bulk');
      expect(blob[18 + 4] | (blob[18 + 5] << 8), 512, reason: 'wMaxPacketSize');
    },
  );

  test(
    'the no-string-index carrier of the string three states: iMfg/iProduct/iSerial all 0',
    () {
      final v = vectors.singleWhere(
        (v) => v.name == 'synthetic-device-no-string-indices',
      );
      final d = v.deviceDescriptor;
      expect(d[14], 0, reason: 'iManufacturer = 0');
      expect(d[15], 0, reason: 'iProduct = 0');
      expect(d[16], 0, reason: 'iSerialNumber = 0');
      expect(v.strings, isEmpty);
      final device = fakeDeviceFromVector(v);
      expect(device.info.manufacturer, isNull);
      expect(device.info.product, isNull);
      expect(device.info.serialNumber, isNull);
      expect(
        device.info.usbVersion,
        0x0200,
        reason: 'bcdUSB derived from the vector bytes',
      );
      // The 0951:1666 vector's 0x0210 is derived the same way — the
      // view and the descriptor bytes agree.
      final dt = fakeDeviceFromVector(
        vectors.singleWhere((v) => v.vid == '0951'),
      );
      expect(dt.info.usbVersion, 0x0210);
    },
  );

  test(
    'golden config blob self-consistent: wTotalLength = actual byte count',
    () {
      for (final v in vectors.where((v) => v.isGolden)) {
        for (final (value, blob) in v.configurations) {
          expect(blob[0], 9, reason: '${v.name} config bLength');
          expect(blob[1], 0x02, reason: '${v.name} bDescriptorType = CONFIG');
          final declared = blob[2] | (blob[3] << 8);
          expect(
            declared,
            blob.length,
            reason:
                '${v.name} config $value: wTotalLength must equal the byte stream',
          );
        }
      }
    },
  );

  test(
    'synthetic boundary shapes in place: truncated / illegal length / zero-length config (not capturable from real machines)',
    () {
      final truncated = vectors.singleWhere(
        (v) => v.name == 'synthetic-device-truncated',
      );
      expect(truncated.deviceDescriptor.length, 10);
      expect(
        truncated.deviceDescriptor[0],
        0x12,
        reason: 'bLength still declares 18',
      );

      final illegal = vectors.singleWhere(
        (v) => v.name == 'synthetic-device-illegal-blength',
      );
      expect(illegal.deviceDescriptor[0], 0xC8);
      expect(illegal.deviceDescriptor.length, 18);

      final zeroCfg = vectors.singleWhere(
        (v) => v.name == 'synthetic-config-zero-interfaces',
      );
      final (_, blob) = zeroCfg.configurations.single;
      expect(blob.length, 9);
      expect(blob[4], 0, reason: 'bNumInterfaces = 0');
      expect(
        blob[2] | (blob[3] << 8),
        9,
        reason: 'wTotalLength exactly the config header',
      );
    },
  );

  test(
    'vectors wired into the fake: getDescriptorFor serves golden bytes and strings verbatim',
    () async {
      final v = vectors.singleWhere((v) => v.vid == '0951');
      final device = fakeDeviceFromVector(v);
      final fake = FakeUsbBackend(devices: [device]);

      final got = await fake.getDescriptorFor(
        device.info.id,
        descriptorType: 1,
        descriptorIndex: 0,
      );
      expect(got, v.deviceDescriptor);

      final cfg = await fake.getDescriptorFor(
        device.info.id,
        descriptorType: 2,
        descriptorIndex: 0,
      );
      expect(cfg, v.configurations.single.$2);

      final str = await fake.getDescriptorFor(
        device.info.id,
        descriptorType: 3,
        descriptorIndex: 2,
      );
      expect(str.length, 2 + 'DataTraveler 3.0'.length * 2);

      expect(
        () => fake.getDescriptorFor(
          device.info.id,
          descriptorType: 3,
          descriptorIndex: 9,
        ),
        throwsA(isA<UsbStallException>()),
        reason:
            'the vector does not provide that string index (read-failure state)',
      );
    },
  );
}
