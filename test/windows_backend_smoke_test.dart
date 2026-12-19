// Windows real-backend smoke test. Floor bar: does not crash and returns
// a sane snapshot list — on a GH Windows runner with no peripherals that
// is exactly an empty list.
//
// Also exercises the claim enforcement face: any present non-WinUSB
// device yields the UsbIncompatibleDriverException branches. A positive
// claim (full CreateFileW + WinUsb_Initialize chain) needs a Windows
// reference device; everything present on this machine runs non-WinUSB
// drivers.
//
// Skipped on non-Windows platforms.
import 'dart:io';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/smoke_log.dart';

void main() {
  if (!Platform.isWindows) {
    test(
      'Windows real-backend smoke (skipped on non-Windows platforms)',
      () {},
      skip: 'Windows only',
    );
    return;
  }

  tearDown(
    resetBackend,
  ); // tears the real backend down so later tests can inject fakes

  test('real-backend listDevices(): no crash, sane snapshot view', () async {
    final devices = await listDevices();
    // printSmokeDevices (helpers/smoke_log.dart) prints into the CI log
    // (grep 'dusb-smoke') — evidence for the headless-usable conclusion:
    // Windows CM enumeration works headless, and an empty list with no
    // peripherals is exactly the floor shape.
    printSmokeDevices('windows', devices, withDriver: true);
    for (final d in devices) {
      // Sane-view floor: identity fields within protocol domains and a
      // non-empty portChain.
      expect(d.vendorId, inInclusiveRange(1, 0xffff));
      expect(d.productId, inInclusiveRange(0, 0xffff));
      // Bus address (observed enumeration order 1-5; 7-bit protocol
      // domain).
      expect(d.deviceAddress, inInclusiveRange(1, 127));
      expect(d.id.portChain, isNotEmpty);
    }
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
    'claim enforcement: non-WinUSB whole-device driver → branch 1 (driverName verbatim, full hints)',
    () async {
      final devices = await listDevices();
      // No peripherals on a GH runner -> no USBSTOR/HidUsb-class objects,
      // so this case runs empty (floor-bar scope).
      final targets = devices
          .where(
            (d) =>
                d.driver != null &&
                d.driver!.toLowerCase() != 'winusb' &&
                d.driver!.toLowerCase() != 'usbccgp',
          )
          .toList();
      if (targets.isEmpty) return;
      for (final d in targets) {
        // Unplug/CM re-enumeration between snapshot and open is a
        // contract-internal transient — skip this device (same tolerance
        // as silently passing on empty targets).
        final UsbDeviceHandle handle;
        try {
          handle = await d.open();
        } on UsbDisconnectedException {
          continue;
        }
        try {
          // Hints locked with equals (contains pins neither order nor the
          // full set) plus transient tolerance: an occasional registry
          // re-query failure at claim time takes branch 2 (driverName null
          // + reversed two-entry hints) — both branch shapes are fully
          // pinned; either match passes.
          await expectLater(
            handle.claimInterface(0),
            throwsA(
              anyOf(
                isA<UsbIncompatibleDriverException>()
                    .having((e) => e.driverName, 'driverName', d.driver)
                    .having(
                      (e) => e.hints,
                      'hints (branch 1 fixed order of three)',
                      equals(const [
                        UsbDriverRemediation.useZadig,
                        UsbDriverRemediation.useVendorInf,
                        UsbDriverRemediation.useWcidFirmware,
                      ]),
                    ),
                isA<UsbIncompatibleDriverException>()
                    .having((e) => e.driverName, 'driverName', isNull)
                    .having(
                      (e) => e.hints,
                      'hints (branch 2 reversed pair — transient re-query failure shape)',
                      equals(const [
                        UsbDriverRemediation.useVendorInf,
                        UsbDriverRemediation.useZadig,
                      ]),
                    ),
              ),
            ),
          );
        } finally {
          await handle.close();
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'claim enforcement: usbccgp composite child-interface path, four well-formed outcomes',
    () async {
      final devices = await listDevices();
      final composites = devices
          .where((d) => d.driver?.toLowerCase() == 'usbccgp')
          .toList();
      for (final d in composites) {
        final UsbDeviceHandle handle;
        try {
          handle = await d.open();
        } on UsbDisconnectedException {
          continue; // unplug/re-enumeration between snapshot and open — contract-internal transient, skip
        }
        try {
          // Non-WinUSB child interface (the common case) -> branch 3 /
          // branch 4 / interface-missing — all contract-internal outcomes.
          // A present WinUSB child interface (e.g. a WCH-Link debugger's
          // MI_00 bound to WinUSB by its toolchain) makes a positive claim
          // a legal outcome too; an exclusively-held child interface
          // (ACCESS_DENIED / SHARING_VIOLATION) and re-enumeration during
          // claim are contract-internal transients. Any well-formed
          // outcome passes (branch detail is carried by the hardware-run
          // records).
          final outcome = await handle
              .claimInterface(0)
              .then<Object>((iface) => iface, onError: (Object e) => e);
          expect(
            outcome,
            anyOf(
              isA<UsbIncompatibleDriverException>(),
              isA<UsbNotFoundException>(),
              isA<UsbDisconnectedException>(),
              isA<UsbPermissionDeniedException>(),
              isA<UsbUnknownException>(),
              isA<UsbInterface>(),
            ),
          );
        } finally {
          await handle.close();
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'real registration smoke: two CM registrations succeed, stop clean, idempotent',
    () async {
      // Straight through the backend seam (the public face goes through
      // the watchDevicesImpl session orchestration — its event surface
      // belongs to hardware runs; here only the register/detach
      // primitives).
      final backend = ensureBackend();
      final handle = backend.watchDevices(onEvent: (_) {});
      handle
        ..stop()
        ..stop(); // idempotent (contract)
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
