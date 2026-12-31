// Linux usbfs event-pump lifecycle regression: lazy spawn, the ready
// handshake (wake-pipe write-end fd), steady-state residence, the
// resetBackend teardown path, and re-spawning after teardown.
//
// Linux-only (libc poll/pipe2 bindings; on the CI matrix the other
// platforms skip the whole group without touching Linux syscalls).
// Mirrors the structure of macos_pump_test.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/linux/linux_backend.dart';
import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';
import 'helpers/package_root.dart';

void main() {
  if (!Platform.isLinux) return; // CI matrix: macOS / Windows have no usbfs

  setUp(resetBackend);
  tearDown(resetBackend);

  test(
    'pump spawn → ready (wake-pipe write end) → stop teardown → second spawn',
    () async {
      final backend1 = createLinuxBackend() as LinuxBackend;
      final pump1 = backend1.ensureEventPumpForTesting();
      await pump1.ready.timeout(const Duration(seconds: 5));
      expect(pump1.isReady, isTrue);
      expect(
        pump1.isDead,
        isFalse,
        reason: 'a normal spawn is not the pump-death disaster face',
      );
      // Tear down before the second spawn — the pump isolate exits (wake
      // EOF and the shutdown command converge).
      backend1.dispose();
      // Window for teardown to land: the pump isolate's poll returns, it
      // exits, and it closes both wake ends itself.
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final backend2 = createLinuxBackend() as LinuxBackend;
      final pump2 = backend2.ensureEventPumpForTesting();
      await pump2.ready.timeout(const Duration(seconds: 5));
      expect(
        pump2.isReady,
        isTrue,
        reason: 'teardown leaves no global residue (new pump = new isolate)',
      );
      backend2.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    },
  );

  test(
    'registerFd → unregisterFd command round trip (the pump does not crash, stays resident)',
    () async {
      final backend = createLinuxBackend() as LinuxBackend;
      final pump = backend.ensureEventPumpForTesting();
      await pump.ready.timeout(const Duration(seconds: 5));
      // Register fake fd 9999 (the process has no such fd — poll returns
      // POLLNVAL, live-firing the pump's internal removal defense: no reap,
      // no crash); unregister afterwards (NVAL already removed — idempotent
      // and harmless). This case exercises the command-channel round trip
      // and pump liveness.
      pump.registerFd(9999);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      pump.unregisterFd(9999);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        pump.isDead,
        isFalse,
        reason: 'NVAL removal is a defensive branch, not pump death',
      );
      backend.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    },
  );

  test(
    'watchNetlink → unwatchNetlink command round trip (a real group-1 socket — the pump does not crash, stays resident)',
    () async {
      final backend = createLinuxBackend() as LinuxBackend;
      final pump = backend.ensureEventPumpForTesting();
      await pump.ready.timeout(const Duration(seconds: 5));
      // A real group-1 socket (socket + bind in the synchronous section —
      // without uevents POLLIN stays quiet, so on the pump side it is just
      // one more quiet fd in the poll set; drain never fires). The command
      // round trip plus pump liveness is this case's acceptance surface
      // (event-stream truths belong to hardware runs).
      final fd = netlinkUeventSocket();
      pump.watchNetlink(fd);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(pump.isDead, isFalse);
      pump.unwatchNetlink(fd);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        pump.isDead,
        isFalse,
        reason: 'netlink register/unregister does not kill the pump',
      );
      usbfsClose(fd);
      backend.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    },
  );

  test(
    'netlinkUeventSocket → non-blocking: empty-queue recvfrom returns EAGAIN immediately',
    () async {
      // The pump drain loop reads until EAGAIN; on a blocking socket that
      // exit is unreachable and the pump parks in recvfrom forever after
      // the first uevent. The probe runs out-of-process so a blocking
      // regression cannot wedge this test isolate.
      final probe = packageRoot().uri
          .resolve('test/helpers/linux_netlink_recv_probe.dart')
          .toFilePath();
      final process = await Process.start(Platform.resolvedExecutable, [probe]);
      final out = StringBuffer();
      final err = StringBuffer();
      final stdoutDone = process.stdout
          .transform(utf8.decoder)
          .forEach(out.write);
      final stderrDone = process.stderr
          .transform(utf8.decoder)
          .forEach(err.write);
      try {
        final code = await process.exitCode.timeout(
          const Duration(seconds: 15),
        );
        await Future.wait([stdoutDone, stderrDone]);
        expect(code, 0, reason: 'stdout: $out\nstderr: $err');
        expect(out.toString().trim(), 'recvfrom=-1 errno=$eagain');
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
        fail(
          'recvfrom on an empty netlink socket blocked — the watch socket '
          'is not non-blocking (the pump drain loop never reaches EAGAIN)',
        );
      }
    },
  );

  test(
    'resetBackend: inject the real backend → pump spawn → teardown → re-inject the fake, usable',
    () async {
      debugBackend = createLinuxBackend();
      final devices =
          await listDevices(); // lazy start (enumeration path — pump not yet spawned)
      expect(devices, isA<List<UsbDevice>>());
      final linuxBackend = ensureBackend() as LinuxBackend;
      final pump = linuxBackend.ensureEventPumpForTesting();
      await pump.ready.timeout(const Duration(seconds: 5));

      resetBackend(); // tear down the spawned pump
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Back to a pristine state: after injecting a fake, the public
      // surface works as usual.
      debugBackend = FakeUsbBackend(devices: [demoAnchor()]);
      final fakeDevices = await listDevices();
      expect(fakeDevices, hasLength(1));
      expect(fakeDevices.single.vendorId, 0x0951);
    },
  );
}
