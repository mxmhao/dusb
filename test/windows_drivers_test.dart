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
  group('branch 1: whole-device driver not WinUSB/usbccgp', () {
    final e = deviceDriverIncompatible('HIDClass');
    test('diagnostic sentence carries the driver name', () {
      expect(e.message, contains('device driver is "HIDClass"'));
      expect(e.message, contains('not WinUSB or usbccgp'));
    });
    test(
      'destructive warning + docs-anchor pointer, two constant sentences',
      () {
        expect(e.message, contains(driverRebindWarning));
        expect(e.message, contains('"windows-drivers" section'));
      },
    );
    test('hints order: useZadig first', () {
      expect(e.hints, [
        UsbDriverRemediation.useZadig,
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useWcidFirmware,
      ]);
    });
    test(
      'driverName field passthrough',
      () => expect(e.driverName, 'HIDClass'),
    );
  });

  group('branch 2: query failure', () {
    final e = driverQueryFailed(osErrorCode: 0x25);
    test('driverName=null + osErrorCode passthrough', () {
      expect(e.driverName, isNull);
      expect(e.osErrorCode, 0x25);
    });
    test(
      'null passthrough when no osErrorCode (production default shape — the call face always omits it)',
      () {
        final eDefault = driverQueryFailed();
        expect(eDefault.osErrorCode, isNull);
        expect(eDefault.driverName, isNull);
      },
    );
    test(
      'message carries the retry-first guidance; no destructive warning (nothing misleading)',
      () {
        // Locks the diagnostic sentence's opening phrase; the three-part
        // contract previously pinned only its latter two sentences.
        expect(e.message, contains('could not determine the driver'));
        expect(e.message, contains('retry before any repair action'));
        expect(e.message, isNot(contains(driverRebindWarning)));
        expect(e.message, contains(driverFixPointer));
      },
    );
    test('hints order reversed vs branches 1/3: useVendorInf first', () {
      expect(e.hints, [
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useZadig,
      ]);
    });
  });

  group('branch 3: usbccgp child interface not WinUSB', () {
    final e = interfaceDriverIncompatible('HidUsb');
    test('diagnostic sentence distinguishes the interface face', () {
      expect(e.message, contains('interface driver is "HidUsb"'));
      expect(e.message, contains('not WinUSB.'));
      expect(e.message, contains(driverRebindWarning));
    });
    test('hints in the same order as branch 1', () {
      expect(e.hints, [
        UsbDriverRemediation.useZadig,
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useWcidFirmware,
      ]);
    });
  });

  group('branch 4: WinUSB missing DeviceInterfaceGUIDs', () {
    final e = winUsbMissingInterfaceGuid();
    test("driverName='WinUSB' (driver identity known)", () {
      expect(e.driverName, 'WinUSB');
    });
    test('repair pointer = reinstall with an INF that writes the GUID', () {
      // The "already WinUSB" fact is this branch's distinguishing
      // diagnostic; both substrings also appear in the repair sentence, so
      // without this lock the diagnosis could drop the fact and stay green.
      expect(e.message, contains('WinUSB is installed for this interface'));
      expect(e.message, contains('DeviceInterfaceGUIDs'));
      expect(e.message, contains('INF'));
    });
    test('hints single entry fixInterfaceGuid', () {
      expect(e.hints, [UsbDriverRemediation.fixInterfaceGuid]);
    });
  });

  group('constant sentences and criteria', () {
    test('the two constant sentences carry no URL (an anchor, not a link)', () {
      // driverFixPointer has no independent truth source; this test is its
      // only content constraint, blocking http/www host forms regardless
      // of case.
      expect(driverRebindWarning, isNot(contains('http')));
      expect(driverFixPointer.toLowerCase(), isNot(contains('http')));
      expect(driverFixPointer.toLowerCase(), isNot(contains('www.')));
    });
    test('destructive warning sentence face (pinned verbatim)', () {
      expect(
        driverRebindWarning,
        "Rebinding the driver to WinUSB will disable the device's current "
        'function (e.g. keyboard input, disk access).',
      );
    });
    test('service-name criteria case-insensitive (registry verbatim)', () {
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
