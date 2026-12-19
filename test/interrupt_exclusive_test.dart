// Exclusive reservation of timed convenience calls on interrupt
// endpoints. Coverage: the pipeline-level criterion (any in-flight or
// live pipeline on the endpoint), UsbEndpointExclusiveException from the
// completion side in both directions (typed apart from the
// invalid-transfer parameter error), the timeout vehicle = timer plus
// endpoint-level cancellation, timeouts carrying partialData, atomicity
// of concurrent double timed calls (criterion check + reservation in
// the synchronous section), positive coexistence on bulk endpoints
// (single-transfer vehicle), platform gating (no exclusivity in the
// Windows/Linux shape), and the clearHalt landing surface.
//
// Fake injection, all through the public API; the `interruptTimedExclusive`
// knob set to true simulates the macOS platform capability (default
// false = the Windows/Linux shape). resetBackend resets transfer ids to
// a deterministic sequence (first submission = 1).
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Interrupt device (HID gamepad vector: interface 0 interrupt IN 0x81 +
/// OUT 0x02, mps 64).
FakeDevice _interruptDevice() =>
    fakeDeviceFromVector(_vector('golden-hid-gamepad'));

/// Bulk device (flash-drive vector: interface 0 bulk IN 0x81 + OUT 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Boilerplate open + claim + endpoint pickup: [exclusive] sets the macOS platform-capability knob.
Future<
  (FakeUsbBackend, UsbDeviceHandle, UsbInterface, UsbInEndpoint, UsbOutEndpoint)
>
_open(FakeDevice device, {bool exclusive = true}) async {
  final fake = FakeUsbBackend(devices: [device]);
  fake.interruptTimedExclusive = exclusive;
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

/// Exclusive assertion helper: typed apart — Exclusive, not
/// InvalidTransfer — and the message names the mutual-exclusion cause
/// (a human-readable contract; programmatic checks use the type).
Matcher _exclusive() => isA<UsbEndpointExclusiveException>()
    .having(
      (e) => e,
      '非参数错误一型（0071-B 分型）',
      isNot(isA<UsbInvalidTransferException>()),
    )
    .having(
      (e) => e.message,
      '文案点名互斥成因（§4.3.3）',
      contains('macOS interrupt 端点上带 timeout 的便捷调用与并发传输互斥'),
    );

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('方向一：timed 调用撞在飞/活跃管道（§4.3.2，0071-A）', () {
    test('timed read 撞在飞 submit → Exclusive 完成侧拒绝', () async {
      final (fake, _, _, inEp, _) = await _open(_interruptDevice());

      final held = inEp.submit(64); // in flight (no script step = pending)
      await expectLater(
        inEp.read(64, timeout: const Duration(seconds: 5)),
        throwsA(_exclusive()),
        reason:
            '模拟完成、不进系统——判据含任何在飞传输（非仅 timed）；'
            '同步拒绝不竞速，余量几秒级（0182）',
      );
      expect(inEp.pending, 1, reason: '被拒者不登记（不占 FIFO 位，§7.4）');

      // The pre-existing in-flight transfer is unharmed: it delivers once completed normally.
      fake.script([
        complete(1, data: [7]),
      ]);
      expect((await held).data, [7]);
      fake.checkDrained();
    });

    test('timed write 撞在飞 → 同款拒绝（OUT 方向）', () async {
      final (fake, _, _, _, outEp) = await _open(_interruptDevice());

      final held = outEp.submit(Uint8List.fromList([1, 2]));
      await expectLater(
        outEp.write(
          Uint8List.fromList([3]),
          timeout: const Duration(seconds: 5),
        ),
        throwsA(_exclusive()),
        reason: '同步拒绝不竞速，余量几秒级（0182）',
      );
      fake.script([complete(1, actualLength: 2)]);
      await held;
      fake.checkDrained();
    });

    test('判据管道级（0071-A）：零在飞窗口不放行——untimed 在飞同拒', () async {
      final (_, _, _, inEp, _) = await _open(_interruptDevice());

      final untimed = inEp.read(64); // no timeout: an untimed in-flight read
      final untimedCheck = expectLater(
        untimed,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        inEp.read(64, timeout: const Duration(seconds: 5)),
        throwsA(_exclusive()),
        reason:
            '「无 timed 在飞」不构成放行——任何在飞传输都会被端点级取消'
            '误杀；同步拒绝不竞速，余量几秒级（0182）',
      );
      // Criterion release: once the untimed transfer settles, timed calls are admitted again (see the retry-succeeds case).
      await inEp.cancelAll();
      await untimedCheck;
    });

    test('Duration.zero = 立即超时不要求独占（0086-C3 两极）', () async {
      final (_, _, _, inEp, _) = await _open(_interruptDevice());

      final held = inEp.submit(64);
      final heldCheck = expectLater(
        held,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        inEp.read(64, timeout: Duration.zero),
        throwsA(isA<UsbTimeoutException>()),
        reason: '立即超时不进系统、无取消动作——无爆炸半径即无独占前置',
      );
      await inEp.cancelAll();
      await heldCheck;
    });
  });

  group('方向二：timed 在飞期间到达的提交（§4.3.2）', () {
    test('submit / read 同款拒绝；判据端点级——他端点照常进系统', () async {
      final (fake, _, _, inEp, outEp) = await _open(_interruptDevice());

      final timed = inEp.read(64, timeout: const Duration(milliseconds: 10));
      await expectLater(inEp.submit(64), throwsA(_exclusive()));
      await expectLater(
        inEp.read(64),
        throwsA(_exclusive()),
        reason: 'untimed read 亦属 submit 家族——会被端点级取消误杀',
      );
      // OUT is a different endpoint (0x02) — outside the IN endpoint's exclusivity blast radius, it delivers normally.
      final writing = outEp.write(Uint8List.fromList([1]));
      await expectLater(timed, throwsA(isA<UsbTimeoutException>()));
      fake.script([complete(2, actualLength: 1)]);
      expect(await writing, 1);
      fake.checkDrained();
    });

    test('timed 终结后重试即成功（时序冲突型的处置依据，0071-B）', () async {
      final (fake, _, _, inEp, _) = await _open(_interruptDevice());

      // Round one: the timed read times out (submissions during it are rejected).
      await expectLater(
        inEp.read(64, timeout: const Duration(milliseconds: 10)),
        throwsA(isA<UsbTimeoutException>()),
      );
      // Round two: the reservation died with it — the submission enters the system normally.
      final future = inEp.submit(64);
      fake.script([
        complete(2, data: [9]),
      ]);
      expect((await future).data, [9]);
      fake.checkDrained();
    });

    test('cancelAll 先落地释放独占：Cancelled 终结后新提交照常（§4.3.1）', () async {
      final (fake, _, _, inEp, _) = await _open(_interruptDevice());

      final timed = inEp.read(64, timeout: const Duration(seconds: 5));
      final cancelled = inEp.cancelAll();
      await expectLater(
        timed,
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '用户取消先落地 → Cancelled（先触发者定类型）',
      );
      await cancelled;
      final future = inEp.submit(64);
      fake.script([
        complete(2, data: [1]),
      ]);
      expect((await future).data, [1]);
      fake.checkDrained();
    });
  });

  group('超时载体：定时器 + 端点级取消（§4.1.3/§4.3.1/§5.1.7）', () {
    test('timed read 超时 → Timeout（无剧本步挂起，定时器触发端点取消）', () async {
      final (_, _, _, inEp, _) = await _open(_interruptDevice());

      await expectLater(
        inEp.read(64, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<UsbTimeoutException>()),
      );
      expect(inEp.pending, 0);
    });

    test('timed write 超时同规（OUT 方向）', () async {
      final (_, _, _, _, outEp) = await _open(_interruptDevice());

      await expectLater(
        outEp.write(
          Uint8List.fromList([1, 2, 3]),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<UsbTimeoutException>()),
      );
    });

    test('超时携带 partialData（§5.1.7——端点取消召回的部分字节恒拷贝）', () async {
      final (fake, _, _, inEp, _) = await _open(_interruptDevice());
      fake.endpointCancelPartialData = [1, 2, 3, 4];

      await expectLater(
        inEp.read(64, timeout: const Duration(milliseconds: 30)),
        throwsA(
          isA<UsbTimeoutException>()
              .having((e) => e.partialData, 'partialData', [1, 2, 3, 4])
              .having((e) => e.actualLength, 'actualLength', 4),
        ),
        reason: '定时器（timerFired）+ 端点取消（cancelled 类别）→ Timeout 型',
      );
    });
  });

  // Discriminating test for the "timer fires first" half: in the macOS
  // shape (knob true) that race cannot be constructed — direction one
  // rejects a timed call meeting any in-flight transfer or live pipeline,
  // direction two rejects the submit family while a timed call is in
  // flight (never registered), and double timed calls are rejected
  // atomically; when the timer fires the in-flight set is exactly
  // {the timed transfer}, so the single-transfer cancel has no collateral
  // surface, and the fake delivers endpoint-level cancels immediately.
  // The typing path is shared by both shapes, so this half lands on the
  // Windows/Linux shape (knob false, single-transfer cancelTransfer —
  // other in-flight transfers are KEPT): the window is built like the
  // bulk side (see bulk_transfer_test's timer-lands-first group;
  // singleCancelDeliveryDelay defers completion delivery, mirroring
  // CancelIoEx / DISCARDURB retire-then-complete ordering).
  group('§4.3.1 竞态判别：「定时器先触发」半边（0161，Windows/Linux 形态）', () {
    test('定时器先落地、cancelAll 后到 → Timeout（先触发者定类型）', () async {
      final (fake, _, _, inEp, _) = await _open(
        _interruptDevice(),
        exclusive: false,
      );
      // Knob: defer the single-transfer cancel's completion delivery —
      // building the window "timer fired (cancelTransfer retired the
      // transfer), cancelAll snapshot lands next, completion still in
      // transit".
      fake.singleCancelDeliveryDelay = const Duration(milliseconds: 300);

      // Attach assertions first (an error completing before its listener becomes an unhandled async error — inherent to Dart).
      final timedCheck = expectLater(
        inEp.read(64, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<UsbTimeoutException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // The timer has fired and the completion is in transit (t+300ms) —
      // cancelAll lands after it (the snapshot still catches the
      // unsettled record): first trigger wins → Timeout, not Cancelled.
      expect(
        inEp.pending,
        1,
        reason:
            '窗口成立性：退役 ≠ 终结——完成在途的'
            ' timed 仍在表，cancelAll 快照才捕得到（§4.1.1）',
      );
      await inEp.cancelAll();
      await timedCheck;
    });

    test(
      '定时器先赢 × 同端点其它在飞：timed=Timeout、其它=Cancelled（cancelAll 所杀，非定时器误杀）',
      () async {
        final (fake, _, _, inEp, _) = await _open(
          _interruptDevice(),
          exclusive: false,
        );
        fake.singleCancelDeliveryDelay = const Duration(milliseconds: 300);

        final otherCheck = expectLater(
          inEp.submit(
            64,
          ), // another in-flight transfer (id 1, no script step = pending)
          throwsA(isA<UsbTransferCancelledException>()),
        );
        final timedCheck = expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 30)), // id 2
          throwsA(isA<UsbTimeoutException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        // The timer has fired: the single-transfer cancel retired only
        // the timed transfer (id 2) — the other (id 1) is KEPT (the
        // single-transfer vehicle never kills bystanders) and only
        // cancelAll settles it as Cancelled. This pins the reachable
        // verdict for "timer wins with another in-flight on the same
        // endpoint": it dies with the user's cancelAll, not the timer.
        // pending=2 also pins the window (a mistaken endpoint-level
        // cancel would have drained both records to 0 by now).
        expect(inEp.pending, 2);
        await inEp.cancelAll();
        await otherCheck;
        await timedCheck;
        expect(inEp.pending, 0, reason: '双终结均离表');
        fake.checkDrained();
      },
    );
  });

  group('并发双 timed 原子性（0103-C8——同步段判据检查 + 独占占位）', () {
    test('双 timed 不得双双通过判据：恰一进系统、另一 Exclusive', () async {
      final (_, _, _, inEp, _) = await _open(_interruptDevice());

      final first = inEp.read(64, timeout: const Duration(milliseconds: 10));
      final second = inEp.read(64, timeout: const Duration(seconds: 5));
      await expectLater(
        second,
        throwsA(_exclusive()),
        reason: '次调同步段即拒——余量几秒级（0182，不与定时器竞速）',
      );
      await expectLater(first, throwsA(isA<UsbTimeoutException>()));
    });

    test('占位在同步段内完成：首调返回即 pending=1、次调即时可判（无事件循环轮次）', () async {
      final (_, _, _, inEp, _) = await _open(_interruptDevice());

      final firstCheck = expectLater(
        inEp.read(64, timeout: const Duration(seconds: 5)),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      expect(inEp.pending, 1, reason: '登记在 read 同步段内完成——判据检查与占位原子');
      expectLater(
        inEp.read(64, timeout: const Duration(seconds: 5)),
        throwsA(_exclusive()),
      );
      await inEp.cancelAll();
      await firstCheck;
    });

    test('IN/OUT 两端点各自独占：交叉并发不互相拒绝', () async {
      final (_, _, _, inEp, outEp) = await _open(_interruptDevice());

      final reading = inEp.read(64, timeout: const Duration(milliseconds: 10));
      final writing = outEp.write(
        Uint8List.fromList([1]),
        timeout: const Duration(milliseconds: 10),
      );
      // Both enter the system (each endpoint has its own criterion) and each times out.
      await expectLater(reading, throwsA(isA<UsbTimeoutException>()));
      await expectLater(writing, throwsA(isA<UsbTimeoutException>()));
    });
  });

  group('平台门控与 bulk 共存正向（§4.1.3/§4.3.2 分野）', () {
    test('bulk 端点：timed 调用与并发 submit 完全共存（单传输超时载体）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final held = inEp.submit(512); // concurrent in-flight transfer
      await expectLater(
        inEp.read(512, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<UsbTimeoutException>()),
      );
      fake.script([
        complete(1, data: [6]),
      ]);
      expect((await held).data, [6], reason: '在飞者未被误杀');
      fake.checkDrained();
    });

    test('Windows/Linux 形态（旋钮 false）：interrupt timed 无独占、走单传输取消', () async {
      final (fake, _, _, inEp, _) = await _open(
        _interruptDevice(),
        exclusive: false,
      );

      final held = inEp.submit(
        64,
      ); // in flight (not a rejection criterion in the non-macOS shape)
      await expectLater(
        inEp.read(64, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<UsbTimeoutException>()),
        reason: '单传输取消载体俱在——timed 与并发在飞共存（§4.3.2 第二款）',
      );
      fake.script([
        complete(1, data: [8]),
      ]);
      expect((await held).data, [8], reason: '单传输取消未误杀在飞者');
      fake.checkDrained();
    });

    // ----- Windows-face rerun: positive coexistence of timed
    // convenience calls with pipelines (live streams/sinks). The same
    // scenario is an Exclusive rejection in the macOS shape (see the
    // corresponding group in stream_sink_test); the single-transfer
    // cancel vehicle (CancelIoEx / DISCARDURB) means no rejection and
    // no collateral damage. -----

    test('Windows 形态：interrupt timed × 活跃 stream 共存——不拒、不误杀', () async {
      final (fake, _, _, inEp, _) = await _open(
        _interruptDevice(),
        exclusive: false,
      );

      final received = <Uint8List>[];
      final sub = inEp.stream().listen(received.add);
      await Future<void>.delayed(
        Duration.zero,
      ); // subscription refills enter the system (ids 1, 2)

      await expectLater(
        inEp.read(64, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<UsbTimeoutException>()),
        reason: '活跃管道非拒绝判据（§4.3.2 第二款——判据仅 macOS interrupt）',
      );

      // The stream pipeline survives the single-transfer cancel: in-flight refills deliver normally.
      fake.script([
        complete(1, data: [3]),
        complete(2, data: [4]),
      ]);
      await fake.idle();
      await sub.cancel();
      expect(received, [
        Uint8List.fromList([3]),
        Uint8List.fromList([4]),
      ], reason: 'timed 终结后管道存活、交付不受扰');
      fake.checkDrained();
    });

    test('Windows 形态：interrupt timed write × 活跃 sink 共存——不拒、在飞不受扰', () async {
      final (fake, _, _, _, outEp) = await _open(
        _interruptDevice(),
        exclusive: false,
      );

      final sink = outEp
          .sink(); // no batching by default: add submits immediately (id 1)
      sink.add(Uint8List.fromList(List.filled(64, 9)));

      await expectLater(
        outEp.write(
          Uint8List.fromList([1]),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<UsbTimeoutException>()),
        reason: 'timed write 与活跃 sink 共存（macOS 形态此场景为 Exclusive）',
      );

      fake.script([complete(1, actualLength: 64)]);
      await sink.close(); // in-flight write settles → done completes normally
      fake.checkDrained();
    });

    test('超时两极：负时长同步 ArgumentError、null 不限时照常（0086-C3）', () async {
      final (fake, _, _, inEp, _) = await _open(_interruptDevice());

      expect(
        () => inEp.read(64, timeout: const Duration(milliseconds: -1)),
        throwsArgumentError,
      );
      final reading = inEp.read(
        64,
      ); // null = no time limit: no exclusivity required
      fake.script([
        complete(1, data: [5]),
      ]);
      expect(await reading, [5]);
      fake.checkDrained();
    });

    test('untimed × 活跃管道共存（§4.3.2 首句放行半边——测试审查批：'
        '既有 null 用例无管道在场）', () async {
      // In the macOS shape the exclusivity criterion applies only to
      // convenience calls with a timeout: untimed read/write with a live
      // stream/sink run normally — pulling null into the criterion goes
      // red here.
      final (fake, _, _, inEp, outEp) = await _open(
        _interruptDevice(),
        exclusive: true,
      );

      final received = <Uint8List>[];
      final sub = inEp.stream().listen(received.add);
      await Future<void>.delayed(
        Duration.zero,
      ); // stream refills in flight (ids 1, 2)

      final reading = inEp.read(64); // no timeout — no exclusivity required
      final sink = outEp.sink();
      final writing = outEp.write(Uint8List.fromList(List.filled(64, 7)));

      // All lanes deliver normally (id order: 1, 2 stream, 3 read, 4
      // write — the sink holds no id until add; matches the script).
      fake.script([
        complete(1, data: [1]),
        complete(2, data: [2]),
        complete(3, data: [3]),
        complete(4, actualLength: 64),
      ]);
      expect(await reading, [3], reason: 'untimed read 不入独占判据');
      expect(await writing, 64, reason: 'untimed write 不入独占判据');
      await fake.idle();
      await sub.cancel();
      expect(received, hasLength(2), reason: 'stream 管道未被误杀');
      await sink.close();
      fake.checkDrained();
    });
  });

  group('clearHalt（12 号票落地面，§7.5）', () {
    test('活态调用：经后端到达且地址正确（测试审查批——原零断言）', () async {
      final (fake, _, iface, inEp, outEp) = await _open(_interruptDevice());
      await inEp.clearHalt();
      await outEp.clearHalt();
      expect(fake.clearHaltCalls, [
        0x81,
        0x02,
      ], reason: '核心转发到达后端、端点地址逐次正确（fake 记录即语义）');
      // The interface is not released: the record keeps accumulating.
      await iface.endpoint(0x81).clearHalt();
      expect(fake.clearHaltCalls, hasLength(3));
    });

    test('dead 态：同步 StateError（§8.1 端点随接口死）', () async {
      final (_, _, iface, inEp, _) = await _open(_interruptDevice());
      await iface.release();
      expect(inEp.clearHalt, throwsStateError);
    });
  });
}
