// Linux control-plane helper host-protocol regression, plus a smoke-level
// check of the real-isolate per-fd shard routing (fd=-1 no-op carrier; the
// full shard state-machine regression lives in test/linux_control_shard_
// test.dart with a fake helper, runnable on all platforms).
//
// Linux-gated: the real helper executor touches libc FFI, and the
// no-device no-op carrier is `ControlClose(fd: -1)` (close(2) → EBADF,
// error ignored → ControlVoidDone). Linux has no FFI-free members the way
// macOS has (detach/attach are real ioctls), so the host-protocol group
// cannot run cross-platform. The owning-side state machine regression
// lives in test/linux_control_backend_test.dart (scripted channel, all
// platforms); the full hardware chain (open/claim/reset/setConfig/
// clearHalt FFI sequences) belongs to hardware-verification runs.
import 'dart:io' show Platform;

import 'package:dusb/src/backend/linux/linux_control_plane.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  if (!Platform.isLinux) {
    return; // See file header: the real helper touches libc FFI.
  }

  group('宿主协议（真 helper isolate + close(-1) no-op 载体）', () {
    test('请求-响应往返：no-op 载体经 helper 执行、响应必达', () async {
      final host = LinuxControlHost();
      addTearDown(host.dispose);
      final r = await host.call(const ControlClose(fd: -1));
      expect(r, isA<ControlVoidDone>());
    });

    test('FIFO 保序 + 序号对账：并发 20 请求响应按发送序回封', () async {
      final host = LinuxControlHost();
      addTearDown(host.dispose);
      final replies = <int>[];
      final futures = [
        for (var i = 0; i < 20; i++)
          host.call(ControlClose(fd: -1 - i)).then((_) => replies.add(i)),
      ];
      await Future.wait(futures);
      expect(replies, [
        for (var i = 0; i < 20; i++) i,
      ], reason: '响应按请求序（串行 helper）');
    });

    test('在飞计数归零即熄火（helper 自然退出）→ 再触达重生', () async {
      final host = LinuxControlHost();
      addTearDown(host.dispose);
      final pending = host.call(const ControlClose(fd: -1));
      final helper = host
          .bootstrapQueueForTesting
          .helperForTesting!; // grab the member reference while in flight (count > 0)
      await pending;
      // Count reaches zero: the host drops the slot synchronously and
      // enqueues the stop command; the exited proof lands asynchronously.
      expect(
        host.bootstrapQueueForTesting.helperForTesting,
        isNull,
        reason: '归零即出槽（同步）',
      );
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!helper.exitedForTesting) {
        if (DateTime.now().isAfter(deadline)) {
          fail('helper 熄火 5s 未落地（exited 未到达）');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // Rebirth: a new request spawns a fresh helper generation — the slot
      // is non-empty inside the in-flight window (new member) and drops
      // again once the count returns to zero.
      final pending2 = host.call(const ControlClose(fd: -2));
      final helper2 = host.bootstrapQueueForTesting.helperForTesting!;
      final r = await pending2;
      expect(r, isA<ControlVoidDone>());
      expect(helper2, isNot(same(helper)), reason: '重生 = 新实例（spawn ~ms 级）');
      expect(
        host.bootstrapQueueForTesting.helperForTesting,
        isNull,
        reason: '再次归零出槽',
      );
    });

    test('dispose 强拆：在飞请求以 ControlFailed（Unknown）终结不挂死', () async {
      final host = LinuxControlHost();
      final pending = host.call(const ControlClose(fd: -1));
      host.dispose();
      final r = await pending;
      expect(r, isA<ControlFailed>());
      expect((r as ControlFailed).error, isA<UsbUnknownException>());
      // New request after teardown: fails without throwing (channel death
      // is uniformly carried as ControlFailed).
      final after = await host.call(const ControlClose(fd: -1));
      expect(after, isA<ControlFailed>());
    });

    test('notExecuted 判据——排队未发 true（fd 收尸归调用方）', () async {
      // Queued but never sent: dispose runs in the synchronous section
      // right after call (the helper spawn is not yet ready, so the request
      // is still in the outbox) — the helper never sees it (no close
      // happens).
      final host1 = LinuxControlHost();
      final queued = host1.call(const ControlClose(fd: -1));
      host1.dispose();
      final rQueued = await queued;
      expect(rQueued, isA<ControlFailed>());
      expect(
        (rQueued as ControlFailed).notExecuted,
        isTrue,
        reason: '排队未发——helper 侧 close 不会发生，fd 归调用方收尸',
      );

      // Note: the "already-sent in-flight → notExecuted: false" half cannot
      // be constructed deterministically here — the no-op carrier executes
      // in microseconds and the in-flight count hits zero between awaits,
      // extinguishing the helper, so dispose can never catch a
      // "sent-but-unanswered" window. That surface is carried structurally
      // by dispose's outbox/pending split (for sent requests the stop
      // command is FIFO-ordered after them, so the helper still executes
      // and closes); asserting on it belongs to hardware runs.
    });

    test('通道死亡（拆后新请求）→ notExecuted: true', () async {
      final host = LinuxControlHost();
      host.dispose();
      final r = await host.call(const ControlClose(fd: -1));
      expect(r, isA<ControlFailed>());
      expect((r as ControlFailed).notExecuted, isTrue);
    });
  });

  // ----- Real-isolate shard-routing smoke (full state-machine regression lives in the fake-helper file) -----
  group('分片路由冒烟（真 helper + close(-1) 载体，0152 B1）', () {
    test('fd 携带调用懒孵化分片、open/close 零分片', () async {
      final host = LinuxControlHost();
      addTearDown(host.dispose);
      // ControlOpen routes to the bootstrap queue (no shard spawn; the
      // fd=-1 open is a no-device carrier whose executor fails at the node
      // open — routing only, not execution: it ends as ControlFailed and
      // the shard table must still be empty).
      await host.call(const ControlOpen(bus: 99, devnum: 99));
      expect(host.deviceQueuesForTesting, isEmpty, reason: 'open 走 bootstrap');
      // close without a shard → bootstrap (the temporary-query path shape).
      await host.call(const ControlClose(fd: -1));
      expect(
        host.deviceQueuesForTesting,
        isEmpty,
        reason: 'close 无分片走 bootstrap',
      );
    });

    test('fd 携带成员（detach 是真 ioctl——fd=-1 失败面）孵化并归零逐出分片', () async {
      final host = LinuxControlHost();
      addTearDown(host.dispose);
      // detach(fd: -1) = USBDEVFS_IOCTL on a bad fd → ControlFailed
      // (routing is unaffected by execution outcome); the shard spawns at
      // the instant of the call.
      final pending = host.call(
        const ControlDetachKernelDriver(fd: -1, interfaceNumber: 0),
      );
      expect(
        host.deviceQueuesForTesting.containsKey(-1),
        isTrue,
        reason: 'fd 键控懒孵化',
      );
      await pending;
      // Count back to zero (reply delivered) → synchronous eviction.
      expect(
        host.deviceQueuesForTesting.containsKey(-1),
        isFalse,
        reason: '归零逐出分片表',
      );
    });
  });
}
