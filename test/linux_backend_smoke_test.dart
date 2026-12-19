// Linux real-backend smoke test. Both CI shapes — sysfs mounted with or
// without peripherals — are acceptable; the smoke floor is "does not crash,
// view is sane".
//
// Permission path, same shape as a local unprivileged user: sysfs
// enumeration has no permission gate and succeeds as usual; open /
// getDescriptorFor (temporary open) surfaces UsbPermissionDeniedException
// when no udev rule exists (/dev/bus/usb nodes are root-owned,
// group-writable only). The
// smoke run tolerates "success or PermissionDenied" for getDescriptorFor;
// verifying both directions with real hardware belongs to hardware-verification runs.
//
// Lower-bound assertions that do not need real hardware (root hub
// exclusion) are covered by the fake-tree pure-logic tests in
// linux_sysfs_test; this file only observes the real environment view.
//
// Skipped on non-Linux platforms (macOS / Windows are implemented natively).
import 'dart:io';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/linux/linux_sysfs.dart';
import 'package:test/test.dart';

import 'helpers/smoke_log.dart';

void main() {
  if (!Platform.isLinux) {
    test(
      'Linux real-backend smoke (skipped on non-Linux platforms)',
      () {},
      skip: 'Linux only',
    );
    return;
  }

  tearDown(resetBackend);

  test(
    'real-backend listDevices(): no crash, sane snapshot view (no sysfs permission gate)',
    () async {
      // Direct bus observation: root hub entries (usbN = host controller) are
      // structurally excluded from enumeration but observable at the raw sysfs
      // layer — first-hand evidence of whether the runner has a real USB bus
      // (printed for CI log grepping). Entry-name splitting goes through
      // fsEntryName, which handles both '.' and ':' separators.
      final busDir = Directory('/sys/bus/usb/devices');
      final busDirPresent = busDir.existsSync();
      final entries = busDirPresent
          ? busDir.listSync().map((e) => fsEntryName(e.path)).toList()
          : const <String>[];
      final rootHubCount = entries
          .where((n) => n.startsWith('usb'))
          .length; // usbN = host controller.
      print(
        'dusb-smoke[linux]: /sys/bus/usb/devices '
        '${busDirPresent ? 'entries ${entries.length} (root hub controllers $rootHubCount)' : 'absent — no USB bus shape'}',
      );
      final devices = await listDevices();
      // Enumeration result via helpers/smoke_log.dart; an empty list with no
      // peripherals is exactly the floor shape.
      printSmokeDevices('linux', devices);
      for (final d in devices) {
        // Sane-view floor: identity fields within protocol ranges, address in
        // 1-127, non-empty port chain.
        expect(d.vendorId, inInclusiveRange(1, 0xffff));
        expect(d.productId, inInclusiveRange(0, 0xffff));
        expect(d.deviceAddress, inInclusiveRange(1, 127));
        expect(d.id.portChain, isNotEmpty);
        // Root hubs (1d6b) are structurally excluded; this catches any leak.
        if (d.vendorId == 0x1d6b) {
          fail('root hub leaked into the enumeration view: $d');
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'query*String on an unopened device (getDescriptorFor temporary open): value/null or permission denied (L1 two states)',
    () async {
      final devices = await listDevices();
      if (devices.isEmpty) {
        return; // No USB in the container — floor is a no-op.
      }
      for (final d in devices) {
        try {
          // Three outcomes: a string value, null (no such string index), or
          // PermissionDenied for an unprivileged user without a udev rule —
          // enumeration still succeeds and only the temporary open is denied.
          await d.queryManufacturerString();
        } on UsbPermissionDeniedException {
          // In-contract outcome.
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'open + claim exception family well-formed (the live norm: permission denied or held by a kernel driver)',
    () async {
      final devices = await listDevices();
      if (devices.isEmpty) return;
      final d = devices.first;
      UsbDeviceHandle handle;
      try {
        // The open chain reads the device plus all configuration descriptors
        // over ep0 (the handle layer assembles deviceDescriptor /
        // configurations); without a udev rule it fails here.
        handle = await d.open();
      } on UsbPermissionDeniedException {
        return; // open itself denied — in-contract outcome; the claim surface is left to hardware runs.
      }
      try {
        // A successful open implies sane descriptors (real ep0 round trip).
        expect(handle.deviceDescriptor.vendorId, d.vendorId);
        expect(handle.deviceDescriptor.productId, d.productId);
        expect(handle.deviceDescriptor.numConfigurations, greaterThan(0));
        // claim has three common live outcomes: Busy (interface held by a
        // kernel driver), NotFound (interface number does not exist), or plain
        // success — close alone cleans up, because usbfs close(fd) makes the
        // kernel release claimed interfaces automatically.
        try {
          await handle.claimInterface(0);
        } on UsbBusyException {
          // Common in a live environment (e.g. HID/CDC interfaces held by kernel drivers).
        } on UsbNotFoundException {
          // Interface 0 does not exist (odd descriptor shape).
        }
      } finally {
        await handle.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'watchDevices(): netlink group-1 registration succeeds — no stream error, clean cancel',
    () async {
      // Smoke floor: the registration chain itself (netlink socket + bind +
      // pump spawn + watchNetlink) runs for real; with includeExisting=false,
      // no events is the quiet norm (event-stream truths — strict alternation
      // / ENOBUFS — belong to hardware runs).
      final events = <UsbHotplugEvent>[];
      final errors = <Object>[];
      final sub = watchDevices().listen(events.add, onError: errors.add);
      // Window for the registration chain to settle (core baseline legs +
      // backend command entering the pump).
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await sub.cancel();
      expect(
        errors,
        isEmpty,
        reason: 'a registration-chain failure surfaces as a stream error',
      );
      // No plug/unplug → no events (no stale-device false positives —
      // includeExisting=false baseline semantics).
      expect(events, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
