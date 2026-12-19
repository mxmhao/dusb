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
  group('twoPhaseReadHeadLength（首段 wLength）', () {
    test('bLength 型 2 字节；BOS 5 字节（USB_DT_BOS_SIZE 同款）', () {
      expect(twoPhaseReadHeadLength(usbDescriptorTypeString), 2);
      expect(twoPhaseReadHeadLength(usbDescriptorTypeDevice), 2);
      expect(twoPhaseReadHeadLength(0xEE), 2); // vendor-defined
      expect(twoPhaseReadHeadLength(usbDescriptorTypeBos), 5);
    });
  });

  group('twoPhaseReadFullLength（全长决策，0 = 首段原样交上层）', () {
    test('BOS：wTotalLength 为全长（E8 锚真头 33）', () {
      expect(
        twoPhaseReadFullLength(
          usbDescriptorTypeBos,
          Uint8List.fromList([5, 0x0F, 0x21, 0x00, 1]),
        ),
        33,
      );
    });
    test('BOS：空 BOS（wTotalLength=5、bNumDeviceCaps=0）→ 5', () {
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
    test('BOS：wTotalLength < 5 → 0（与内核 total < bLength 拒绝同向）', () {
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
    });
    test('BOS：首段短读不足 5B 头 → 0（原样交上层）', () {
      expect(
        twoPhaseReadFullLength(
          usbDescriptorTypeBos,
          Uint8List.fromList([5, 0x0F, 0x21, 0x00]),
        ),
        0,
      );
      expect(twoPhaseReadFullLength(usbDescriptorTypeBos, Uint8List(0)), 0);
    });
    test('字符串：bLength 即全长（首字节语义维持）', () {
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
    });
    test('bLength 型：bLength ≤ 2 → 0（既有放弃判据维持）', () {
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
    });
    test('bLength 型：头不足 2 字节 → 0（含空头）', () {
      expect(twoPhaseReadFullLength(usbDescriptorTypeString, Uint8List(1)), 0);
      expect(twoPhaseReadFullLength(usbDescriptorTypeDevice, Uint8List(0)), 0);
    });
    test('厂商自定义：bLength 尽力语义维持', () {
      expect(twoPhaseReadFullLength(0xEE, Uint8List.fromList([0x08, 0xEE])), 8);
    });
  });
}
