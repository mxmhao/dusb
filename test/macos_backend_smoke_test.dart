// macOS real-backend smoke test: calls the public listDevices() with no
// injection — the smoke floor is "does not crash and returns a snapshot
// list" (on a GH macOS runner with no peripherals attached that is
// exactly an empty list, since root hubs are structurally excluded from
// enumeration).
//
// Skipped on non-macOS platforms.
import 'dart:io';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/smoke_log.dart';

void main() {
  if (!Platform.isMacOS) {
    test(
      'macOS real-backend smoke (skipped on non-macOS platforms)',
      () {},
      skip: 'macOS only',
    );
    return;
  }

  tearDown(
    resetBackend,
  ); // tear the real backend down so later tests can re-inject a fake.

  test('real-backend listDevices(): no crash, sane snapshot view', () async {
    final devices = await listDevices();
    // Observability: the print goes into the CI log (grep 'dusb-smoke').
    printSmokeDevices('macos', devices);
    for (final d in devices) {
      // Sane-view floor: identity fields within protocol ranges,
      // portChain non-empty.
      expect(d.vendorId, inInclusiveRange(1, 0xffff));
      expect(d.productId, inInclusiveRange(0, 0xffff));
      expect(d.deviceAddress, inInclusiveRange(1, 127));
      expect(d.id.portChain, isNotEmpty);
    }
  }, timeout: const Timeout(Duration(seconds: 30)));
}
