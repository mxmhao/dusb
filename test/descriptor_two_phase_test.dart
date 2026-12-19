// Pure decision functions for the ep0 two-phase read head lengths (shared
// by the macOS / Linux backends).
//
// Vector ground truth is independent of the code under test. BOS header
// layout follows USB spec 9.6.2: bLength is always 5 for the header
// itself and the full length lives in the little-endian wTotalLength at
// bytes 2-3; a BOS first read is therefore 5 bytes. String, non-zero-index
// device, and vendor-defined descriptors use bLength as the full length.
import 'dart:typed_data';

import 'package:dusb/src/backend/descriptor_two_phase.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:test/test.dart';

void main() {
  group('twoPhaseReadHeadLength (first-phase wLength)', () {
    test(
      'bLength kinds 2 bytes; BOS 5 bytes (the same as USB_DT_BOS_SIZE)',
      () {
        expect(twoPhaseReadHeadLength(usbDescriptorTypeString), 2);
        expect(twoPhaseReadHeadLength(usbDescriptorTypeDevice), 2);
        expect(twoPhaseReadHeadLength(0xEE), 2); // vendor-defined
        expect(twoPhaseReadHeadLength(usbDescriptorTypeBos), 5);
      },
    );
  });

  group(
    'twoPhaseReadFullLength (full-length decision, 0 = the first phase handed up as-is)',
    () {
      test(
        'BOS: wTotalLength is the full length (the E8 anchor real head 33)',
        () {
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeBos,
              Uint8List.fromList([5, 0x0F, 0x21, 0x00, 1]),
            ),
            33,
          );
        },
      );
      test('BOS: empty BOS (wTotalLength=5, bNumDeviceCaps=0) → 5', () {
        // A real 5-byte empty BOS and a truncated BOS look alike — trust the
        // declared wTotalLength of 5 (not the coincidental bLength).
        expect(
          twoPhaseReadFullLength(
            usbDescriptorTypeBos,
            Uint8List.fromList([5, 0x0F, 5, 0x00, 0]),
          ),
          5,
        );
      });
      test(
        'BOS: wTotalLength < 5 → 0 (the same direction as the kernel total < bLength rejection)',
        () {
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeBos,
              Uint8List.fromList([5, 0x0F, 4, 0x00, 1]),
            ),
            0,
          );
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeBos,
              Uint8List.fromList([5, 0x0F, 0, 0x00, 0]),
            ),
            0,
          );
        },
      );
      test(
        'BOS: first-phase short read under a 5-byte header → 0 (handed up as-is)',
        () {
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeBos,
              Uint8List.fromList([5, 0x0F, 0x21, 0x00]),
            ),
            0,
          );
          expect(twoPhaseReadFullLength(usbDescriptorTypeBos, Uint8List(0)), 0);
        },
      );
      test(
        'string: bLength is the full length (first-byte semantics kept)',
        () {
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeString,
              Uint8List.fromList([0x24, 0x03]),
            ),
            36,
          );
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeString,
              Uint8List.fromList([0xFF, 0x03]),
            ),
            255,
          );
        },
      );
      test(
        'bLength kinds: bLength ≤ 2 → 0 (the existing give-up criterion kept)',
        () {
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeString,
              Uint8List.fromList([2, 0x03]),
            ),
            0,
          );
          expect(
            twoPhaseReadFullLength(
              usbDescriptorTypeString,
              Uint8List.fromList([0, 0x03]),
            ),
            0,
          );
        },
      );
      test(
        'bLength kinds: header under 2 bytes → 0 (the empty header included)',
        () {
          expect(
            twoPhaseReadFullLength(usbDescriptorTypeString, Uint8List(1)),
            0,
          );
          expect(
            twoPhaseReadFullLength(usbDescriptorTypeDevice, Uint8List(0)),
            0,
          );
        },
      );
      test('vendor-defined: bLength best-effort semantics kept', () {
        expect(
          twoPhaseReadFullLength(0xEE, Uint8List.fromList([0x08, 0xEE])),
          8,
        );
      });
    },
  );
}
