// Regression for the platform-aware osErrorCode formatting used by
// UsbException.toString: literal vectors for the pure code-to-string
// function (Platform is not injectable, hence the formatOsErrorCode test
// seam, with vectors per platform form) plus current-platform toString
// assertions (branch expectations are written as literals, never derived
// by calling back into the function under test).
import 'dart:io' show Platform;

import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  group('formatOsErrorCode（0155 平台感知向量）', () {
    test('Linux：errno 十进制（FFI 正 errno / URB 完成态负 errno 双到达面）', () {
      expect(formatOsErrorCode(22, 'linux'), '22');
      expect(formatOsErrorCode(13, 'linux'), '13');
      // Negative errno arrives from URB completion status (e.g. -108):
      // printed as the signed original, never folded into a large
      // unsigned value.
      expect(formatOsErrorCode(-108, 'linux'), '-108');
    });

    test('Windows：Win32 码十进制', () {
      expect(formatOsErrorCode(31, 'windows'), '31');
      expect(formatOsErrorCode(121, 'windows'), '121');
    });

    test('macOS：无符号 32 位十六进制补齐八位（IOReturn 头文件形态）', () {
      // kIOUSBPipeStalled; IOReturn arrives as a signed 32-bit value and
      // produces the same output as the unsigned literal (mask semantics).
      expect(formatOsErrorCode(0xe000404f, 'macos'), '0xe000404f');
      expect(
        formatOsErrorCode(0xe000404f - 0x100000000, 'macos'),
        '0xe000404f',
      );
      // Rare low codes are zero-padded to eight digits (IOReturn error
      // domains are naturally eight hex digits; padding is only a
      // fallback).
      expect(formatOsErrorCode(0x2c, 'macos'), '0x0000002c');
    });

    test('Android 复用 Linux errno 域（0140 fromFd 目标平台）', () {
      expect(formatOsErrorCode(22, 'android'), '22');
    });
  });

  test('toString：无 osErrorCode 不拼码段（既有形态守卫）', () {
    expect(UsbOtherException('boom').toString(), 'UsbOtherException: boom');
  });

  test('toString：现平台码段按平台感知格式（统一「os error」前缀）', () {
    final e = UsbOtherException('boom', osErrorCode: 22);
    switch (Platform.operatingSystem) {
      case 'macos':
        expect(e.toString(), 'UsbOtherException: boom (os error 0x00000016)');
      case 'linux':
      case 'windows':
        expect(e.toString(), 'UsbOtherException: boom (os error 22)');
      default:
        // Android (Linux errno domain) and other unexpected platforms:
        // decimal fallback.
        expect(e.toString(), 'UsbOtherException: boom (os error 22)');
    }
  });
}
