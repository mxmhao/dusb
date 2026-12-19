// Linux usbfs event-pump lifecycle regression: lazy spawn, the ready
// handshake (wake-pipe write-end fd), steady-state residence, the
// resetBackend teardown path, and re-spawning after teardown.
//
// Linux-only (libc poll/pipe2 bindings; on the CI matrix the other
// platforms skip the whole group without touching Linux syscalls).
// Mirrors the structure of macos_pump_test.dart.
import 'dart:io';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/linux/linux_backend.dart';
import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

void main() {
  if (!Platform.isLinux) return; // CI matrix: macOS / Windows have no usbfs

  setUp(resetBackend);
  tearDown(resetBackend);

  test('泵孵化 → 就绪（wake pipe 写端）→ stop 拆除 → 二次孵化', () async {
    final backend1 = createLinuxBackend() as LinuxBackend;
    final pump1 = backend1.ensureEventPumpForTesting();
    await pump1.ready.timeout(const Duration(seconds: 5));
    expect(pump1.isReady, isTrue);
    expect(pump1.isDead, isFalse, reason: '正常孵化不是泵死灾难面');
    // Tear down before the second spawn — the pump isolate exits (wake
    // EOF and the shutdown command converge).
    backend1.dispose();
    // Window for teardown to land: the pump isolate's poll returns, it
    // exits, and it closes both wake ends itself.
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final backend2 = createLinuxBackend() as LinuxBackend;
    final pump2 = backend2.ensureEventPumpForTesting();
    await pump2.ready.timeout(const Duration(seconds: 5));
    expect(pump2.isReady, isTrue, reason: '拆除不残留全局态（新泵 = 新 isolate）');
    backend2.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  test('registerFd → unregisterFd 命令往返（泵不崩、常驻）', () async {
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
    expect(pump.isDead, isFalse, reason: 'NVAL 摘除是防御分支不是泵死');
    backend.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  test('watchNetlink → unwatchNetlink 命令往返（真组 1 socket——泵不崩、常驻）', () async {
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
    expect(pump.isDead, isFalse, reason: 'netlink 注册/注销不杀泵');
    usbfsClose(fd);
    backend.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  test('resetBackend：注入真后端 → 泵孵化 → 拆除 → 再注入 fake 可用', () async {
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
  });
}
