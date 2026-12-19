// Regression for the four Windows driver-story exception constructors.
// Pure logic with zero FFI, so it runs in CI on all three platforms.
//
// Contract lock points: the three-part message (diagnosis + destructive
// warning/repair pointer + docs anchor), the driverName field value, the
// hints order (branch 2 reverses branches 1/3), and constant sentences
// carrying no URL. The fake-backend claim branch is covered separately in
// fake_backend_test; this file is the constructor-side regression home.
import 'package:dusb/src/backend/windows/windows_drivers.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  group('分支 1：整机驱动非 WinUSB/usbccgp', () {
    final e = deviceDriverIncompatible('HIDClass');
    test('诊断句含驱动名', () {
      expect(e.message, contains('device driver is "HIDClass"'));
      expect(e.message, contains('not WinUSB or usbccgp'));
    });
    test('破坏性警示 + 锚点指路两恒定句（§4.4）', () {
      expect(e.message, contains(driverRebindWarning));
      expect(e.message, contains('"windows-drivers" section'));
    });
    test('hints 顺序：useZadig 居首', () {
      expect(e.hints, [
        UsbDriverRemediation.useZadig,
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useWcidFirmware,
      ]);
    });
    test('driverName 字段透传', () => expect(e.driverName, 'HIDClass'));
  });

  group('分支 2：查询失败', () {
    final e = driverQueryFailed(osErrorCode: 0x25);
    test('driverName=null + osErrorCode 透传', () {
      expect(e.driverName, isNull);
      expect(e.osErrorCode, 0x25);
    });
    test('无 osErrorCode 时透传 null（生产默认形态——调用面恒缺省）', () {
      final eDefault = driverQueryFailed();
      expect(eDefault.osErrorCode, isNull);
      expect(eDefault.driverName, isNull);
    });
    test('message 含「先重查」引导；无破坏性警示（不误导）', () {
      // Locks the diagnostic sentence's opening phrase; the three-part
      // contract previously pinned only its latter two sentences.
      expect(e.message, contains('could not determine the driver'));
      expect(e.message, contains('retry before any repair action'));
      expect(e.message, isNot(contains(driverRebindWarning)));
      expect(e.message, contains(driverFixPointer));
    });
    test('hints 顺序与分支 1/3 相反：useVendorInf 居首（0059 C7）', () {
      expect(e.hints, [
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useZadig,
      ]);
    });
  });

  group('分支 3：usbccgp 子接口非 WinUSB', () {
    final e = interfaceDriverIncompatible('HidUsb');
    test('诊断句区分接口面', () {
      expect(e.message, contains('interface driver is "HidUsb"'));
      expect(e.message, contains('not WinUSB.'));
      expect(e.message, contains(driverRebindWarning));
    });
    test('hints 与分支 1 同序', () {
      expect(e.hints, [
        UsbDriverRemediation.useZadig,
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useWcidFirmware,
      ]);
    });
  });

  group('分支 4：WinUSB 缺 DeviceInterfaceGUIDs', () {
    final e = winUsbMissingInterfaceGuid();
    test("driverName='WinUSB'（驱动力已知）", () {
      expect(e.driverName, 'WinUSB');
    });
    test('修复要点=会写 GUID 的 INF 重装', () {
      // The "already WinUSB" fact is this branch's distinguishing
      // diagnostic; both substrings also appear in the repair sentence, so
      // without this lock the diagnosis could drop the fact and stay green.
      expect(e.message, contains('WinUSB is installed for this interface'));
      expect(e.message, contains('DeviceInterfaceGUIDs'));
      expect(e.message, contains('INF'));
    });
    test('hints 单项 fixInterfaceGuid', () {
      expect(e.hints, [UsbDriverRemediation.fixInterfaceGuid]);
    });
  });

  group('恒定句与判据', () {
    test('两句恒定语不含 URL（§3.3.2 锚点而非链接）', () {
      // driverFixPointer has no independent truth source; this test is its
      // only content constraint, blocking http/www host forms regardless
      // of case.
      expect(driverRebindWarning, isNot(contains('http')));
      expect(driverFixPointer.toLowerCase(), isNot(contains('http')));
      expect(driverFixPointer.toLowerCase(), isNot(contains('www.')));
    });
    test('破坏性警示句面（§4.4.1 逐字锁）', () {
      expect(
        driverRebindWarning,
        "Rebinding the driver to WinUSB will disable the device's current "
        'function (e.g. keyboard input, disk access).',
      );
    });
    test('服务名判据大小写不敏感（§3.1.2 注册表原样）', () {
      expect(isWinUsbService('WinUSB'), isTrue);
      expect(isWinUsbService('winusb'), isTrue);
      expect(isWinUsbService('WINUSB'), isTrue);
      expect(isWinUsbService('WinUsbx'), isFalse);
      expect(isCompositeParentService('usbccgp'), isTrue);
      expect(isCompositeParentService('USBCCGP'), isTrue);
      expect(isCompositeParentService('usbccgpx'), isFalse);
    });
  });
}
