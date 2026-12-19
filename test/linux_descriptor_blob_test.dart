// Pure-logic regression for splitting the Linux usbfs read(2)
// kernel-cached descriptor blob into device/config slices.
//
// The unit under test is a pure top-level function in
// linux_device_handle.dart: importing it is safe on non-Linux platforms
// (top-level FFI bindings resolve lazily), so these tests run everywhere —
// same shape as linux_usbfs_layout_test.dart. The FFI read path and the
// getDescriptor dispatch surface belong to hardware runs.
//
// Vector bytes come from the golden-winusb-demo-device fixture (18-byte
// device + 32-byte single config, wTotalLength 0x20) plus synthesized
// malformed vectors; expected values are taken independently from the
// fixture JSON hex literals (not recomputed by the unit under test).
import 'dart:typed_data';

import 'package:dusb/src/backend/linux/linux_device_handle.dart';
import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

/// Fixture hex string → bytes (source of truth = fixtures JSON, not
/// derived from the unit under test).
Uint8List _hex(String s) => Uint8List.fromList([
  for (final b in s.trim().split(RegExp(r'\s+'))) int.parse(b, radix: 16),
]);

/// Device descriptor of golden-winusb-demo-device (18 bytes).
const _demoDevice = '12 01 00 02 00 00 00 40 34 12 78 56 00 01 01 02 03 01';

/// Single-config blob of golden-winusb-demo-device (32 bytes,
/// wTotalLength 0x0020).
const _demoConfig =
    '09 02 20 00 01 01 00 80 32 09 04 00 00 02 FF FF FF 00 '
    '07 05 81 02 00 02 00 07 05 02 02 00 02 00';

/// Concatenated demo fixture blob (18-byte device + 32-byte config = 50
/// bytes).
final Uint8List _demoBlob = _concatHex([_demoDevice, _demoConfig]);

/// Concatenate multiple hex parts (composes [_hex] without repeating the
/// parse loop).
Uint8List _concatHex(List<String> parts) =>
    Uint8List.fromList([for (final s in parts) ..._hex(s)]);

void main() {
  test('device 切片：blob 头 18 字节原样切出（拷贝非视图）', () {
    final slice = deviceDescriptorFromBlob(_demoBlob);
    expect(slice, _hex(_demoDevice));
    // sublist copy semantics: the slice is a different object from the
    // blob; later modifications do not bleed through.
    expect(identical(slice, _demoBlob), isFalse);
  });

  test('device 切片：截断 blob（< 18B）整段返回——精确报错归解析器', () {
    final short = _hex('12 01 00 02 00');
    final slice = deviceDescriptorFromBlob(short);
    expect(
      slice,
      short,
    ); // the whole short input as-is (no empty fabrication, no truncation throw)
    expect(
      () => parseDeviceDescriptor(slice),
      throwsFormatException, // parser reports the truncation error (5 bytes < 18)
    );
  });

  test('config 切片：按 wTotalLength 切段 + 既有解析器消化（组合回归）', () {
    final slice = configurationDescriptorFromBlob(_demoBlob, 0);
    expect(slice, _hex(_demoConfig));
    // Feed the existing parser: slice length matching wTotalLength is the
    // precondition for the parser's two-way consistency check to pass.
    final config = parseConfigurationDescriptor(slice);
    expect(config.configurationValue, 1); // demo fixture bConfigurationValue
    expect(config.interfaces.single.interfaceClass, 0xff); // vendor-specific
  });

  test('config 切片：多 config 拼接——index 1 按 wTotalLength 越过前段', () {
    // Second segment = the demo config literal with bConfigurationValue
    // (byte 5) changed to 2 — constructed independently, not derived from
    // the unit under test.
    final second = _hex(_demoConfig);
    second[5] = 0x02;
    final blob = _concatHex([_demoDevice, _demoConfig]);
    final multi = Uint8List.fromList([...blob, ...second]);
    final slice0 = configurationDescriptorFromBlob(multi, 0);
    final slice1 = configurationDescriptorFromBlob(multi, 1);
    expect(slice0, _hex(_demoConfig));
    expect(slice1, second);
    expect(parseConfigurationDescriptor(slice1).configurationValue, 2);
  });

  group('config 切片畸形族（票面工作项：畸形 blob / 截断向量）', () {
    test('目标段尾截断：wTotalLength 越出 blob 末端 → 剩余字节原样、解析器报', () {
      // 18-byte device + first 20 bytes of the config (wTotalLength claims
      // 32 — 12 bytes missing at the tail).
      final truncatedConfig = _hex(_demoConfig).sublist(0, 20);
      final blob = Uint8List.fromList([
        ..._hex(_demoDevice),
        ...truncatedConfig,
      ]);
      final slice = configurationDescriptorFromBlob(blob, 0);
      expect(
        slice,
        truncatedConfig,
      ); // clamped to the remaining bytes at the end
      expect(
        () => parseConfigurationDescriptor(slice),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('wTotalLength 32 与实际字节数 20'),
          ),
        ),
      );
    });

    test('目标段头不足 4 字节：剩余原样、解析器报截断', () {
      final blob = Uint8List.fromList([..._hex(_demoDevice), 0x09, 0x02, 0x20]);
      final slice = configurationDescriptorFromBlob(blob, 0);
      expect(slice, [0x09, 0x02, 0x20]);
      expect(
        () => parseConfigurationDescriptor(slice),
        throwsFormatException, // parser reports the truncation error (3 bytes < 9)
      );
    });

    test('越过段失轨：目标前段 wTotalLength < 9 → FormatException', () {
      // Segment 0 has wTotalLength = 5 (invalid) — requesting index 1
      // cannot advance.
      final first = _hex(_demoConfig);
      first[2] = 0x05;
      first[3] = 0x00;
      final blob = Uint8List.fromList([
        ..._hex(_demoDevice),
        ...first,
        ..._hex(_demoConfig),
      ]);
      expect(
        () => configurationDescriptorFromBlob(blob, 1),
        throwsFormatException,
      );
      // When the off-rail segment is itself the target (index 0): 5 bytes
      // are sliced per wTotalLength and handed to the parser, which
      // reports truncation rather than a walk failure.
      expect(
        () => parseConfigurationDescriptor(
          configurationDescriptorFromBlob(blob, 0),
        ),
        throwsFormatException,
      );
    });

    test('index 超出 blob 配置数 → FormatException', () {
      expect(
        () => configurationDescriptorFromBlob(_demoBlob, 1),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('blob 仅含 1 个配置段'),
          ),
        ),
      );
    });

    test('blob 无任何配置段 / blob 不足 18 字节的 config 请求 → FormatException', () {
      expect(
        () => configurationDescriptorFromBlob(_hex(_demoDevice), 0),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('blob 无任何配置段'),
          ),
        ),
      );
      expect(
        () => configurationDescriptorFromBlob(_hex('12 01 00 02 00'), 0),
        throwsFormatException, // offset start 18 is already past the blob — same family as insufficient config count
      );
    });
  });

  group('blob read(2) errno 映射（map*Errno 族同位惯例）', () {
    test('断连族：ENODEV / ESHUTDOWN → Disconnected（内核 connected() 检查）', () {
      // The kernel's usbdev_read returns -ENODEV for a disconnected device
      // (ps->dev enters USB_STATE_NOTATTACHED after unplug); ESHUTDOWN
      // follows the disconnect convention of the existing errno mapping
      // family.
      expect(
        mapDescriptorBlobReadErrno(enodev, 'read 描述符 blob'),
        isA<UsbDisconnectedException>(),
      );
      expect(
        mapDescriptorBlobReadErrno(eshutdown, 'read 描述符 blob'),
        isA<UsbDisconnectedException>(),
      );
    });

    test('表外 errno → Unknown（读路径无 STALL / 超时语义，不越族映射）', () {
      expect(
        mapDescriptorBlobReadErrno(epipe, 'read 描述符 blob'),
        isA<UsbUnknownException>(),
      );
      expect(
        mapDescriptorBlobReadErrno(etimedout, 'read 描述符 blob'),
        isA<UsbUnknownException>(),
      );
      // EFAULT = 14 (independent literal from asm-generic/errno.h; do not
      // build expectations from same-source constants).
      expect(
        mapDescriptorBlobReadErrno(14, 'read 描述符 blob'),
        isA<UsbUnknownException>(),
      );
    });
  });
}
