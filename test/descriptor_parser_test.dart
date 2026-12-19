// Vector-fed regression for the descriptor parser. Expectations are
// independent of the parser: golden fields are read straight from the USB
// spec byte layout, never derived from this library's own code.
import 'dart:typed_data';

import 'package:dusb/src/descriptors.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';

void main() {
  final vectors = loadDescriptorVectors();

  group(
    'golden full set: device descriptor fields (expectations read straight from spec offsets)',
    () {
      for (final v in vectors.where((v) => v.isGolden)) {
        test('${v.name} (${v.vid}:${v.pid})', () {
          final b = v.deviceDescriptor;
          final d = parseDeviceDescriptor(b);
          expect(d.usbVersion, b[2] | (b[3] << 8), reason: 'bcdUSB');
          expect(d.deviceClass, b[4]);
          expect(d.deviceSubclass, b[5]);
          expect(d.deviceProtocol, b[6]);
          expect(d.maxPacketSize0, b[7]);
          expect(d.vendorId, b[8] | (b[9] << 8));
          expect(d.productId, b[10] | (b[11] << 8));
          expect(d.deviceVersion, b[12] | (b[13] << 8));
          expect(d.manufacturerStringIndex, b[14]);
          expect(d.productStringIndex, b[15]);
          expect(d.serialNumberStringIndex, b[16]);
          expect(d.numConfigurations, b[17]);
          expect(
            d.numConfigurations,
            v.configurations.length,
            reason: 'bNumConfigurations matches the vector configuration count',
          );
        });
      }
    },
  );

  group('golden full set: configuration descriptor tree', () {
    test(
      'USB-stick primary anchor: MSC interface + two bulk endpoints 512 (multi-interface tree shape anchored)',
      () {
        final v = vectors.singleWhere((v) => v.vid == '0951');
        final blob = v.configurations.single.$2;
        final c = parseConfigurationDescriptor(blob);

        expect(c.configurationValue, blob[5]);
        expect(
          c.maxPowerInMilliamps,
          blob[8] * 2,
          reason: 'MaxPower 2mA unit conversion',
        );
        expect(c.isSelfPowered, blob[7] & 0x40 != 0);
        expect(c.supportsRemoteWakeup, blob[7] & 0x20 != 0);

        expect(c.interfaces, hasLength(1));
        final i = c.interfaces.single;
        expect(i.interfaceNumber, 0);
        expect(i.alternateSetting, 0);
        expect(i.interfaceClass, 8, reason: 'Mass Storage');
        expect(i.interfaceSubclass, 6, reason: 'SCSI');
        expect(i.interfaceProtocol, 0x50, reason: 'BOT (0x50, not 0x80)');
        expect(i.stringIndex, 0);

        expect(i.endpoints, hasLength(2));
        final inEp = i.endpoints[0];
        expect(inEp.endpointAddress, 0x81);
        expect(inEp.direction, UsbDirection.input);
        expect(inEp.type, UsbEndpointType.bulk);
        expect(inEp.maxPacketSize, 512);
        expect(inEp.bInterval, 0);
        final outEp = i.endpoints[1];
        expect(outEp.endpointAddress, 0x02);
        expect(outEp.direction, UsbDirection.output);
        expect(outEp.type, UsbEndpointType.bulk);
      },
    );

    test('HID gamepad: interrupt endpoint direction/type/bInterval', () {
      final v = vectors.singleWhere((v) => v.vid == '16c0');
      final i = parseConfigurationDescriptor(
        v.configurations.single.$2,
      ).interfaces.single;
      expect(i.interfaceClass, 3, reason: 'HID');
      expect(i.endpoints, hasLength(2));
      expect(i.endpoints[0].type, UsbEndpointType.interrupt);
      expect(i.endpoints[0].bInterval, 10);
      expect(i.endpoints[1].direction, UsbDirection.output);
    });

    test(
      'all golden: configuration value and tree traversal do not throw, interface tree non-empty',
      () {
        for (final v in vectors.where((v) => v.isGolden)) {
          for (final (value, blob) in v.configurations) {
            final c = parseConfigurationDescriptor(blob);
            expect(
              c.configurationValue,
              value,
              reason: '${v.name} config $value',
            );
            expect(c.interfaces, isNotEmpty);
            for (final i in c.interfaces) {
              expect(
                i.endpoints,
                isNotNull,
                reason: '${v.name} endpoint table in place',
              );
            }
          }
        }
      },
    );
  });

  group(
    'synthetic boundaries: all malformed rejected (zero-length/truncated/illegal length)',
    () {
      for (final v in vectors.where((v) => v.expectMalformed)) {
        test('${v.name} (boundary: ${v.boundary})', () {
          final dev = v.deviceDescriptor;
          if (v.name.contains('device')) {
            expect(
              () => parseDeviceDescriptor(dev),
              throwsFormatException,
              reason: '$v.name: device descriptor must be rejected',
            );
          }
          if (v.configurations.isNotEmpty) {
            expect(
              () => parseConfigurationDescriptor(v.configurations.single.$2),
              throwsFormatException,
              reason: '$v.name: configuration descriptor must be rejected',
            );
          }
        });
      }

      test(
        'no-string-index vector (a legal three-state carrier): all indices 0 parse normally',
        () {
          final v = vectors.singleWhere(
            (v) => v.name == 'synthetic-device-no-string-indices',
          );
          final d = parseDeviceDescriptor(v.deviceDescriptor);
          expect(d.manufacturerStringIndex, 0);
          expect(d.productStringIndex, 0);
          expect(d.serialNumberStringIndex, 0);
          // The configuration part is a valid shape.
          final c = parseConfigurationDescriptor(v.configurations.single.$2);
          expect(c.interfaces, hasLength(1));
          expect(c.interfaces.single.endpoints, isEmpty);
        },
      );
    },
  );

  group('parser boundaries (targeted constructions beyond the vectors)', () {
    test('device descriptor: bDescriptorType != 1 rejected', () {
      final b = Uint8List.fromList(
        List.generate(18, (i) => i == 1 ? 0x02 : (i == 0 ? 0x12 : 0)),
      );
      expect(() => parseDeviceDescriptor(b), throwsFormatException);
    });

    test(
      'config blob: wTotalLength declares less than actual (extra bytes) rejected',
      () {
        final blob = Uint8List.fromList([
          9, 2, 9, 0, 1, 1, 0, 0x80, 0x19, // config header declares 9 bytes
          9,
          4,
          0,
          0,
          0,
          0xff,
          0xff,
          0xff,
          0, // an extra 9-byte interface follows
        ]);
        expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
      },
    );

    test(
      'config blob: bNumInterfaces > 0 with no interface descriptor rejected (tree inconsistent)',
      () {
        final blob = Uint8List.fromList([9, 2, 9, 0, 2, 1, 0, 0x80, 0x19]);
        expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
      },
    );

    test(
      'config blob: sub-descriptor bLength = 0 rejected (walk infinite-loop guard)',
      () {
        final blob = Uint8List.fromList([
          9, 2, 11, 0, 1, 1, 0, 0x80, 0x19,
          0, 4, // fake sub-descriptor with bLength = 0
        ]);
        expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
      },
    );

    test(
      'config blob: interface bLength < 9 rejected; unknown types skipped by bLength',
      () {
        // wTotalLength must match the actual byte count (17): declaring 16
        // would be caught by the leading length check and never reach this
        // branch.
        final short = Uint8List.fromList([
          9, 2, 17, 0, 1, 1, 0, 0x80, 0x19,
          7,
          4,
          0,
          0,
          0,
          0xff,
          0xff,
          0xff, // interface bLength 7 < 9 (all 7 bytes present)
        ]);
        expect(
          () => parseConfigurationDescriptor(short),
          throwsFormatException,
        );

        // The HID vector carries class-specific descriptors (bLength 9,
        // type 0x21) — after skipping unknown types the interface/endpoint
        // tree stays complete.
        final hid = vectors.singleWhere((v) => v.vid == '16c0');
        final c = parseConfigurationDescriptor(hid.configurations.single.$2);
        expect(c.interfaces.single.endpoints, hasLength(2));
      },
    );

    // Each rejection branch is pinned individually: wTotalLength strictly
    // matches the actual byte count so the rejection lands on the intended
    // branch instead of the leading length check.
    test('incomplete sub-descriptor header: 1 stray byte rejected', () {
      final blob = Uint8List.fromList([
        9, 2, 10, 0, 1, 1, 0, 0x80, 0x19,
        9, // a stray byte: short of a sub-descriptor header (bLength + type)
      ]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test(
      'sub-descriptor out of bounds: trailing endpoint declares more bytes than present, rejected (mid-stream truncation)',
      () {
        // The second endpoint declares 7 bytes but only 3 are present
        // (wTotalLength = 28 matches the stream).
        final blob = Uint8List.fromList([
          9, 2, 28, 0, 1, 1, 0, 0x80, 0x19,
          9, 4, 0, 0, 2, 0xff, 0xff, 0xff, 0,
          7, 5, 0x81, 2, 64, 0, 0, // complete endpoint 1
          7, 5, 0x02, // endpoint 2: only 3 bytes present
        ]);
        expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
      },
    );

    test(
      'endpoint bLength < 7 rejected (5 declared bytes all present, still rejected)',
      () {
        final blob = Uint8List.fromList([
          9, 2, 23, 0, 1, 1, 0, 0x80, 0x19,
          9, 4, 0, 0, 1, 0xff, 0xff, 0xff, 0,
          5, 5, 0x81, 3, 8, // endpoint bLength 5 < 7 (all 5 bytes present)
        ]);
        expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
      },
    );

    test(
      'endpoint before any interface descriptor rejected (tree inconsistent)',
      () {
        final blob = Uint8List.fromList([
          9, 2, 16, 0, 1, 1, 0, 0x80, 0x19,
          7, 5, 0x81, 3, 8, 0, 0, // endpoint appears before any interface
        ]);
        expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
      },
    );

    test(
      'string descriptor: < 2 bytes rejected (not even a complete header)',
      () {
        expect(
          () => parseStringDescriptor(Uint8List.fromList([0x02])),
          throwsFormatException,
        );
        expect(
          () => parseStringDescriptor(Uint8List(0)),
          throwsFormatException,
        );
      },
    );

    test('string descriptor: UTF-16LE decoding; type != 3 rejected', () {
      final good = Uint8List.fromList([
        2 + 4, 3,
        0x41, 0x00, 0x42, 0x00, // 'A''B'
      ]);
      expect(parseStringDescriptor(good), 'AB');

      final bad = Uint8List.fromList([2, 2]);
      expect(() => parseStringDescriptor(bad), throwsFormatException);

      // Odd trailing byte (device short-packet form): the stray tail is
      // dropped without throwing.
      final odd = Uint8List.fromList([5, 3, 0x41, 0x00, 0x42]);
      expect(parseStringDescriptor(odd), 'A');
    });

    group('parseStringDescriptorLanguages (LANGID list — USB 2.0 9.6.7)', () {
      test(
        'single-LANGID vector (the overwhelming device shape: only 0x0409)',
        () {
          // bLength 4 / STRING / LANGID 0x0409 (fake backend default).
          expect(
            parseStringDescriptorLanguages(
              Uint8List.fromList([0x04, 0x03, 0x09, 0x04]),
            ),
            [0x0409],
          );
        },
      );

      test(
        'multi-LANGID vector: little-endian array decoded pairwise, order preserved',
        () {
          expect(
            parseStringDescriptorLanguages(
              Uint8List.fromList([
                0x08, 0x03,
                0x09, 0x04, // 0x0409 en-US
                0x04, 0x08, // 0x0804 zh-CN
                0x11, 0x04, // 0x0411 ja
              ]),
            ),
            [0x0409, 0x0804, 0x0411],
          );
        },
      );

      test(
        'odd trailing byte (stray tail) dropped without throwing — parity with nusb from_fn stopping at a half pair',
        () {
          expect(
            parseStringDescriptorLanguages(
              Uint8List.fromList([0x05, 0x03, 0x09, 0x04, 0x42]),
            ),
            [0x0409],
          );
        },
      );

      test(
        'empty payload (bLength = 2) = empty LANGID list, a legal protocol shape that does not throw',
        () {
          expect(
            parseStringDescriptorLanguages(Uint8List.fromList([0x02, 0x03])),
            isEmpty,
          );
        },
      );

      test(
        'type != 3 / truncated → FormatException (same criteria as string parsing)',
        () {
          expect(
            () => parseStringDescriptorLanguages(Uint8List.fromList([2, 2])),
            throwsFormatException,
          );
          expect(
            () => parseStringDescriptorLanguages(Uint8List.fromList([0x04])),
            throwsFormatException,
          );
        },
      );
    });
  });
}
