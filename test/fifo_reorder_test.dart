// FIFO reorder regression: script-injected out-of-order arrivals must be
// delivered in submission order.
//
// The reorder buffer lives in the core delivery layer (platform-neutral,
// shared by all three backends; Windows is the platform that actually
// needs it). With the fake backend the script order is the delivery
// order: a step order different from the submission order is the
// out-of-order injection. Coverage:
// - out-of-order arrivals delivered in submission order (deliver only
//   when the head arrives, cascading flush, data lands on the right
//   future);
// - death notifications skip the queue (cancelled / timedOut settle
//   immediately — a timed call must not be dragged down by a pending
//   head on the same endpoint);
// - acceptance failures take no FIFO slot (a submission whose acceptance
//   signal is false settles immediately);
// - disconnect / cancelAll bulk settlement x the reorder buffer (already
//   established real completions are never rewritten; every snapshot
//   member settles, nothing hangs).
//
// Fake injection, all through the public API; resetBackend resets
// transfer ids to a deterministic sequence.
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (flash-drive vector: interface 0 bulk IN 0x81 + bulk OUT 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Boilerplate: open + claim + endpoint pickup (same as bulk_transfer_test).
Future<
  (FakeUsbBackend, UsbDeviceHandle, UsbInterface, UsbInEndpoint, UsbOutEndpoint)
>
_open(FakeDevice device) async {
  final fake = FakeUsbBackend(devices: [device]);
  debugBackend = fake;
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (
    fake,
    handle,
    iface,
    iface.endpoint(0x81) as UsbInEndpoint,
    iface.endpoint(0x02) as UsbOutEndpoint,
  );
}

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('乱序到达按提交序交付（§7.3，testing §3.3 表 0079 行）', () {
    test('完全逆序到达：头位到齐才交付、级联冲刷', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final order = <int>[];
      final f1 = inEp
          .submit(512)
          .then(
            (r) => order
              ..add(1)
              ..add(r.data[0]),
          );
      final f2 = inEp
          .submit(512)
          .then(
            (r) => order
              ..add(2)
              ..add(r.data[0]),
          );
      final f3 = inEp
          .submit(512)
          .then(
            (r) => order
              ..add(3)
              ..add(r.data[0]),
          );
      // Script order is delivery order: 3 → 2 → 1, fully reversed.
      fake.script([
        complete(3, data: [30]),
        complete(2, data: [20]),
        complete(1, data: [10]),
      ]);
      await Future.wait([f1, f2, f3]);

      // Delivery order = submission order (1, 2, 3), with data landing on the right future.
      expect(order, [1, 10, 2, 20, 3, 30]);
    });

    test('早到者静候：队头未完成时后继 Future 不终结', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final f1 = inEp.submit(512);
      final f2 = inEp.submit(512);
      fake.script([
        complete(
          2,
          data: [20],
        ), // 2 arrives first — 1 is in flight, holding it back
      ]);
      await fake.idle();
      var f2Settled = false;
      f2.then((_) => f2Settled = true);
      await Future<void>.delayed(Duration.zero);
      expect(f2Settled, isFalse, reason: '队头 1 未完成——2 静候（头位到齐才交付）');

      fake.script([
        complete(1, data: [10]), // 1 arrives — cascade delivers 1 and 2
      ]);
      expect((await f1).data, [10]);
      expect((await f2).data, [20]);
    });

    test('部分乱序（2、3 先到、1 收尾）+ pending 计数随交付推进', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final f1 = inEp.submit(512);
      final f2 = inEp.submit(512);
      final f3 = inEp.submit(512);
      fake.script([
        complete(2, data: [20]),
        complete(3, data: [30]),
      ]);
      await fake.idle();
      expect(inEp.pending, 3, reason: '完成已到达未交付——仍在飞（Future 未终结）');

      fake.script([
        complete(1, data: [10]),
      ]);
      expect((await f1).data, [10]);
      expect((await f2).data, [20]);
      expect((await f3).data, [30]);
      expect(inEp.pending, 0);
    });

    test('OUT 端点同规：乱序 ACK 按提交序交付', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final order = <int>[];
      final f1 = outEp
          .submit(Uint8List.fromList(List.filled(100, 1)))
          .then((n) => order.add(n));
      final f2 = outEp
          .submit(Uint8List.fromList(List.filled(100, 2)))
          .then((n) => order.add(n));
      fake.script([
        complete(2, actualLength: 100),
        complete(1, actualLength: 50),
      ]);
      await Future.wait([f1, f2]);
      expect(order, [50, 100]); // 1's ACK first, 2's after
    });

    test('跨端点独立：A 端点队头压住不影响 B 端点交付（§7.3 端点间无约束）', () async {
      final (fake, _, _, inEp, outEp) = await _open(_bulkDevice());

      final heldIn = inEp.submit(512); // IN head held pending (no script step)
      final out1 = outEp.submit(Uint8List.fromList([1]));
      fake.script([
        complete(2, actualLength: 1), // OUT completes first
      ]);
      expect(await out1, 1, reason: '端点间无相互约束——OUT 不被 IN 压住');

      fake.script([
        complete(1, data: [9]),
      ]);
      expect((await heldIn).data, [9]);
    });

    test('stream 数据面乱序：chunk 按提交序出（管道内部提交同规）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <int>[];
      final sub = inEp.stream().listen((data) => chunks.add(data[0]));
      // The first two internal submissions are ids 1 and 2; completing them in reverse still yields chunks in submission order.
      await fake.idle(); // wait for the first two submissions to land
      final ids = fake.submissions.map((s) => s.transferId).toList();
      fake.script([
        complete(ids[1], data: [20]),
        complete(ids[0], data: [10]),
      ]);
      // Event-loop determinism instead of a real sleep: chunk delivery
      // is a microtask chain and needs no wall-clock time.
      await fake.idle();
      await Future<void>.delayed(Duration.zero);
      expect(chunks.take(2), [10, 20]);
      await sub.cancel();
    });
  });

  group('死亡通知跳位（§4.3.1 超时时限 × §7.3 重排的合成推论）', () {
    test('timed read 不被同端点挂起队头拖死：超时按时限落地', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final held = inEp.submit(
        512,
      ); // head held pending (no script step = NAK-style)
      final timed = inEp.read(512, timeout: const Duration(milliseconds: 30));
      await expectLater(timed, throwsA(isA<UsbTimeoutException>()));
      expect(inEp.pending, 1, reason: '仅剩队头在飞——timed 已跳位终结');

      // The head later completes normally (not killed by mistake).
      fake.script([
        complete(1, data: [6]),
      ]);
      expect((await held).data, [6]);
    });

    test('跳位终结放行已缓冲的后继；未完成的队头仍压住其余', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final held = inEp.submit(512); // 1: held head
      final buffered = inEp.submit(
        512,
      ); // 2: its completion arrives first (buffered)
      final timed = inEp.read(
        512,
        timeout: const Duration(milliseconds: 30),
      ); // 3
      fake.script([
        complete(2, data: [20]), // 2 arrives — 1 holds it, waiting
      ]);
      await fake.idle();
      await expectLater(timed, throwsA(isA<UsbTimeoutException>()));
      // After 3 skips out of the queue: 1 still holds 2 back (skipping does not deliver buffered data out of order).
      var buffered2Settled = false;
      final probe = buffered.then((_) => buffered2Settled = true);
      await Future<void>.delayed(Duration.zero);
      expect(buffered2Settled, isFalse);

      fake.script([
        complete(1, data: [10]),
      ]); // head arrives — cascade 1 and 2
      expect((await held).data, [10]);
      expect((await buffered).data, [20]);
      await probe;
    });
  });

  group('受理失败不占位（§7.2/§7.4，受理信号面）', () {
    test('提交系统调用失败（ENOMEM 型）：立即 Other 终结、不受队头压住', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final held = inEp.submit(512); // head held pending
      fake.failNextSubmissions = 1;
      final failed = inEp.submit(
        512,
      ); // acceptance failure — takes no FIFO slot
      await expectLater(failed, throwsA(isA<UsbOtherException>()));
      expect(inEp.pending, 1, reason: '未受理传输不占位——仅队头在飞');

      fake.script([
        complete(1, data: [10]),
      ]); // the head delivers as usual
      expect((await held).data, [10]);
    });
  });

  group('批量终结 × 重排缓冲（§6.1/§4.1.1 相容——终结不丢不乱）', () {
    test('断连：队头终结放行已缓冲的真实完成（先成立的事实不改写，§4.2）', () async {
      final device = _bulkDevice();
      final (fake, _, _, inEp, _) = await _open(device);

      final held = inEp.submit(512); // 1: held head
      final buffered = inEp.submit(512); // 2: its real completion arrives first
      fake.script([
        complete(2, data: [20]),
      ]);
      await fake.idle();
      var bufferedSettled = false;
      buffered.then((_) => bufferedSettled = true);
      await Future<void>.delayed(Duration.zero);
      expect(bufferedSettled, isFalse, reason: '断连前 2 静候队头');

      fake.unplug(
        device,
      ); // bulk settlement: 1 gets a synthetic disconnected, 2's real completion already stands
      await expectLater(held, throwsA(isA<UsbTransferDisconnectedException>()));
      expect((await buffered).data, [
        20,
      ], reason: '完成已到达（fake 已 resolved）——取消对其 no-op，真实完成交付');
    });

    test('cancelAll：快照成员全部终结不挂死；已到达的真实完成不被改写', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final held = inEp.submit(512); // 1: held head
      final buffered = inEp.submit(512); // 2: real completion first (buffered)
      final tail = inEp.submit(512); // 3: pending
      fake.script([
        complete(2, data: [20]),
      ]);
      await fake.idle();

      // Attach assertions first (an error completing before its listener
      // becomes an unhandled async error — same convention as
      // bulk_transfer_test).
      final heldDone = expectLater(
        held,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      final tailDone = expectLater(
        tail,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await inEp.cancelAll(); // snapshot {1, 2, 3} — wait for all to settle
      expect((await buffered).data, [
        20,
      ], reason: '§4.2 竞态裁决：完成先于取消落地（已 resolved）——不改写');
      await heldDone;
      await tailDone;
      expect(inEp.pending, 0);
    });
  });
}
