// Bulk transfer core public-surface regression: submit Future-per-transfer,
// the read/write convenience layer (per-transfer timeouts), cancelAll
// snapshot semantics, cancellation races decided by whichever fires first,
// timeouts carrying partialData, disconnect/reset close-out types, the
// close/release disposal order, submission-side failure classification,
// argument-domain rejection delivered from the completion side, and the
// synchronous-throw backend-breach defense.
//
// Fake injected, everything through the public API. resetBackend resets
// transferId to a deterministic in-process order (first submission = 1),
// so script steps address transfers by submission order. Per-case
// isolation as in handle_chain_test: resetBackend before and after.
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (flash-drive vector: interface 0, bulk IN 0x81 + bulk OUT
/// 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Interrupt device (HID vector: interface 0, interrupt IN 0x81 + OUT
/// 0x02, mps 64).
FakeDevice _interruptDevice() =>
    fakeDeviceFromVector(_vector('golden-hid-gamepad'));

/// Boilerplate for open + claim + endpoint lookup: returns
/// (fake, handle, iface, IN, OUT).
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

  group('提交与完成（默认通道，§1.2/§5.1.2）', () {
    test('IN submit：成功 + 短读截断（actualLength 生效）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(1024);
      fake.script([
        complete(1, data: [1, 2, 3]),
      ]); // 3-byte short read
      final result = await future;

      expect(result.actualLength, 3);
      expect(result.data, Uint8List.fromList([1, 2, 3]));
    });

    test('IN submit：零长成功（ZLP / 空读）交付空 data（0186 n==0 早退形态钉）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(512);
      fake.script([
        complete(1),
      ]); // no data and actualLength = zero-length success
      final result = await future;

      expect(result.actualLength, 0);
      expect(
        result.data,
        isEmpty,
        reason: 'n == 0 维持 Uint8List(0) 早退，不进 owned 拷出件',
      );
    });

    test('完成 FIFO 基线（烟雾级）：同端点等时延按提交序交付', () async {
      // Baseline only: with arrivals in submission order this test would
      // still pass without any reorder buffer — the discriminating cases
      // live in the out-of-order groups of fifo_reorder_test. Here we
      // only lock the ordered-arrival → ordered-delivery baseline.
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final order = <int>[];
      final f1 = inEp.submit(512).then((r) => order.add(1));
      final f2 = inEp.submit(512).then((r) => order.add(2));
      fake.script([
        complete(1, data: [10]),
        complete(2, data: [20]),
      ]);
      await Future.wait([f1, f2]);
      expect(order, [1, 2]);
    });

    test('OUT submit：完成值 = 设备 ACK 字节数', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final future = outEp.submit(Uint8List.fromList(List.filled(300, 7)));
      fake.script([complete(1, actualLength: 300)]);
      expect(await future, 300);
    });

    test('pending 计数：提交即在飞、终结即离表（登记簿一表三用之 pending）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      expect(inEp.pending, 0);
      final future = inEp.submit(512);
      expect(inEp.pending, 1);
      fake.script([
        complete(1, data: [1]),
      ]);
      await future;
      expect(inEp.pending, 0);
    });
  });

  group('参数域完成侧拒绝（§1.7 模拟完成不占位）', () {
    test('IN：零长与非 maxPacketSize 整数倍以 InvalidTransfer 终结', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());

      await expectLater(
        inEp.submit(0),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await expectLater(
        inEp.submit(100), // 100 % 512 != 0
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await expectLater(
        inEp.read(0),
        throwsA(isA<UsbInvalidTransferException>()),
      );
    });

    test('OUT：零长 data 与无 buffer 给 length 同款拒绝', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());

      await expectLater(
        outEp.submit(Uint8List(0)),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await expectLater(
        outEp.submit(Uint8List.fromList([1]), length: 1),
        throwsA(isA<UsbInvalidTransferException>()),
        reason: '无 buffer 而给 length = 误用（buffers §3.3.1）',
      );
      await expectLater(
        outEp.write(Uint8List(0)),
        throwsA(isA<UsbInvalidTransferException>()),
      );
    });

    test('模拟完成不占 FIFO 位（§7.4）：拒绝后同端点正常提交照常交付', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final rejectedCheck = expectLater(
        // rejected (never enters the system)
        inEp.submit(100),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      // A simulated completion takes no id / FIFO slot: the rejected
      // one is unregistered, so the normal submission gets id 1.
      final ok = inEp.submit(512);
      fake.script([
        complete(1, data: [9]),
      ]);
      await rejectedCheck;
      expect((await ok).data, [9]);
    });
  });

  group('cancelAll（唯一取消粒度，§4.1/§4.2）', () {
    test('快照语义：取消在飞集合，其后新 submit 不受影响；返回于全部终结后', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      // Attach assertions first (an erroring completion arriving before a
      // listener becomes an unhandled async error — inherent Dart Future
      // behavior).
      final f1Check = expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      final f2Check = expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await inEp.cancelAll(); // no script steps → both get cancelled
      await f1Check;
      await f2Check;
      expect(inEp.pending, 0);

      // Submissions afterwards deliver normally (snapshot semantics).
      final f3 = inEp.submit(512);
      fake.script([
        complete(3, data: [5]),
      ]);
      expect((await f3).data, [5]);
    });

    test('返回时机（§4.1.2）：Future 于被取消集合全部终结后完成', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());

      final f1 = inEp.submit(512);
      final settled = <int>[];
      f1.then((_) => settled.add(1), onError: (_) => settled.add(1));
      await inEp.cancelAll();
      // By the time the cancelAll Future completes, f1 must already be
      // settled.
      expect(settled, [1]);
    });

    test('已完成不改写（§4.2.1）：先完成的传输保持真实结果', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final f1 = inEp.submit(512);
      fake.script([
        complete(1, data: [8]),
      ]);
      await f1;
      await inEp
          .cancelAll(); // already-settled transfers are not in the snapshot
      final result =
          await f1; // the Future is fixed: the real result can be re-read
      expect(result.data, [8]);
    });

    test('无在飞 cancelAll 立即完成、端点不受影响', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());
      var done = false;
      final cancelling = inEp.cancelAll().whenComplete(() => done = true);
      // Discriminable form of "completes immediately": after one event
      // loop turn it is done — the cancelled set is empty and there is
      // nothing to wait for.
      await Future<void>.delayed(Duration.zero);
      expect(done, isTrue, reason: '空在飞集合：cancelAll 无终结可等');
      await cancelling;
      expect(inEp.pending, 0);
      // Submissions afterwards work normally (snapshot semantics:
      // cancellation only affects the in-flight set at call time).
      final future = inEp.submit(512);
      fake.script([
        complete(1, data: [9]),
      ]);
      expect((await future).data, [9]);
    });
  });

  group('便捷层超时（单传输实现，§4.1.3/§4.3.1/§5.1.7）', () {
    test('timed read 超时 → UsbTimeoutException（定时器 + 单传输取消载体）', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());

      await expectLater(
        inEp.read(512, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<UsbTimeoutException>()),
        reason: '无剧本步指向 = 挂起；定时器触发单传输取消 → 超时类型',
      );
      expect(inEp.pending, 0, reason: '超时传输已离表');
    });

    test('Duration.zero = 立即超时（0086-C3）：不进系统', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());

      await expectLater(
        inEp.read(512, timeout: Duration.zero),
        throwsA(isA<UsbTimeoutException>()),
      );
      expect(inEp.pending, 0);
    });

    test('cancelAll 先落地 → Cancelled（先触发者定类型，§4.3.1）', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());

      final timed = inEp.read(512, timeout: const Duration(milliseconds: 500));
      // cancelAll lands first (the timer is far from due).
      final cancelFuture = inEp.cancelAll();
      await expectLater(timed, throwsA(isA<UsbTransferCancelledException>()));
      await cancelFuture;
    });

    test('定时器先落地、cancelAll 后到 → Timeout（§4.3.1 先触发者定类型）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());
      // Knob: delays the completion delivery of a single-transfer cancel —
      // creating a window where the timer has fired (cancelTransfer has
      // retired the transfer), the cancelAll snapshot lands afterwards,
      // and the completion has not yet arrived.
      fake.singleCancelDeliveryDelay = const Duration(milliseconds: 300);

      // Attach assertions first (erroring completion before a listener =
      // unhandled async error, inherent to Dart).
      final timedCheck = expectLater(
        inEp.read(512, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<UsbTimeoutException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // At this point the timer has fired, the transfer is retired, and
      // the completion is in flight (t+300ms) — cancelAll lands after the
      // timer: whoever fires first fixes the type → Timeout (not
      // Cancelled).
      await inEp.cancelAll();
      await timedCheck;
    });

    test('timedOut 类别携带 partialData（macOS 内核 TO 的完成侧形态，§5.1.7）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(1024);
      fake.script([
        failWith(1, BackendTransferError.timedOut, partialData: [1, 2, 3, 4]),
      ]);
      await expectLater(
        future,
        throwsA(
          isA<UsbTimeoutException>()
              .having((e) => e.partialData, 'partialData', [1, 2, 3, 4])
              .having((e) => e.actualLength, 'actualLength', 4),
        ),
      );
    });

    test('bulk 共存正向（§4.1.3/§3.1.10）：timed 调用与并发 submit 无拒绝', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final held = inEp.submit(
        512,
      ); // concurrent in-flight (no script step = parked)
      final timed = inEp.read(512, timeout: const Duration(milliseconds: 30));
      await expectLater(timed, throwsA(isA<UsbTimeoutException>()));

      // The in-flight one was not killed by mistake: delivers after a
      // normal completion.
      fake.script([
        complete(1, data: [6]),
      ]);
      expect((await held).data, [6]);
    });

    test('timed write 超时同规（OUT 方向）', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());

      await expectLater(
        outEp.write(
          Uint8List.fromList([1, 2]),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<UsbTimeoutException>()),
      );
    });

    test('untimed read/write：submit + 等待语义（null = 不限时）', () async {
      final (fake, _, _, inEp, outEp) = await _open(_bulkDevice());

      final reading = inEp.read(512);
      final writing = outEp.write(Uint8List.fromList([1, 2, 3]));
      fake.script([
        complete(1, data: [4, 4]),
        complete(2, actualLength: 3),
      ]);
      expect(await reading, [4, 4]);
      expect(await writing, 3);
    });

    // The full battery of timed convenience calls on interrupt endpoints
    // (both-direction exclusivity / atomicity / partialData / platform
    // gating) lives in interrupt_exclusive_test.

    test('负时长：同步 ArgumentError（与控制传输两极把关同款）', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());
      expect(
        () => inEp.read(512, timeout: const Duration(milliseconds: -1)),
        throwsArgumentError,
      );
    });
  });

  group('错误族装配（§5.1.1 映射表）', () {
    test('STALL / Fault / other / unknown 类别 → 对应异常子族', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      Future<Object> run(FakeStep step) async {
        final future = inEp.submit(512);
        fake.script([step]);
        try {
          await future;
          fail('expected completion failure');
        } catch (e) {
          return e;
        }
      }

      final stall = await run(failWith(1, BackendTransferError.stall));
      expect(stall, isA<UsbStallException>());
      expect(
        stall,
        isNot(isA<UsbAmbiguousStallException>()),
        reason: 'macOS/Linux 完成码单射，恒以父型出场（§5.1.4）',
      );
      expect(
        await run(failWith(2, BackendTransferError.fault)),
        isA<UsbFaultException>(),
      );
      expect(
        await run(failWith(3, BackendTransferError.other)),
        isA<UsbOtherException>()
            .having((e) => e.partialData, 'partialData', isNull)
            .having((e) => e.actualLength, 'actualLength', 0),
      );
      expect(
        await run(
          failWith(4, BackendTransferError.unknown, platformCode: -536875370),
        ),
        isA<UsbUnknownTransferException>().having(
          (e) => e.osErrorCode,
          'osErrorCode',
          -536875370,
        ),
      );
      // invalid (a kernel-side -EINVAL completion): same rule as other —
      // no partialData by semantics (a partial length reported by the
      // completion side is dropped) and actualLength always 0.
      expect(
        await run(failWith(5, BackendTransferError.invalid, partialData: [9])),
        isA<UsbInvalidTransferException>()
            .having((e) => e.partialData, 'partialData', isNull)
            .having((e) => e.actualLength, 'actualLength', 0),
      );
    });

    test('ambiguousStall：核心登记簿构造腿端到端（§5.1.4——测试审查批）', () async {
      // The Windows backend test only covers the enumeration half
      // (mapWinTransferCompletionError producing
      // BackendTransferError.ambiguousStall); this end-to-end case feeds
      // the enum straight through failWith to exercise the registry-side
      // construction of UsbAmbiguousStallException.
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(512);
      fake.script([
        failWith(1, BackendTransferError.ambiguousStall, platformCode: 31),
      ]);
      await expectLater(
        future,
        throwsA(
          isA<UsbAmbiguousStallException>()
              .having((e) => e.osErrorCode, 'osErrorCode', 31)
              .having(
                (e) => e.message,
                '文案点名成因',
                contains('ERROR_GEN_FAILURE'),
              ),
        ),
      );
    });

    test('OUT 错误路径 actualLength 保留 + partialData 恒 null（§5.1.9——'
        '测试审查批：failWith 此前无独立 actualLength 注入位，本面零覆盖）', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      // The device already ACKed 300 bytes before the STALL — the
      // criterion for where a retry would resume.
      final future = outEp.submit(Uint8List.fromList(List.filled(512, 1)));
      fake.script([
        failWith(
          1,
          BackendTransferError.stall,
          actualLength: 300,
          platformCode: 9,
        ),
      ]);
      await expectLater(
        future,
        throwsA(
          isA<UsbStallException>()
              .having((e) => e.actualLength, 'actualLength（已 ACK）', 300)
              .having((e) => e.partialData, 'partialData（OUT 恒 null）', isNull),
        ),
      );
    });

    test('受理后失败完成（§5.1.2）：完成侧 other，submit 不同步抛', () async {
      // The script's failWith takes the accepted-then-failed-completion
      // path; a true submission-side failure (accepted signal false) is
      // covered by the next test.
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final future = outEp.submit(Uint8List.fromList([1]));
      fake.script([failWith(1, BackendTransferError.other)]);
      await expectLater(future, throwsA(isA<UsbOtherException>()));
    });

    test('提交系统调用失败（§7.2 / §3.1.5 ENOMEM 型）：受理 false、'
        '完成侧 other、不进在飞表', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      fake.failNextSubmissions = 1;
      final future = outEp.submit(Uint8List.fromList([1]));
      // A submission that failed acceptance never enters the fake's
      // in-flight bookkeeping (complements the pending-count assertion
      // in fifo_reorder_test; here we pin the bookkeeping itself).
      await expectLater(future, throwsA(isA<UsbOtherException>()));
      expect(fake.submissions, isEmpty, reason: '受理失败不进在飞表');
      expect(fake.failNextSubmissions, 0, reason: '旋钮恰消耗一次');
    });
  });

  group('后端违约同步抛防御（§1.2，0171 守护——违约 ≠ 受理失败）', () {
    // A well-formed fake never throws, and the previous group pinned
    // failed acceptance (a legal contract path) — this group injects a
    // "submit throws synchronously" contract breach via
    // throwOnNextSubmission and pins the core's fallback: an `other`
    // simulated completion that takes no FIFO slot (`catch (_)` also
    // swallows Errors — pinned as-is).
    test('IN：违约 Future 以 other 终结 + 不占位（不被队头压住、不压住'
        '后继）+ 旋钮恰消耗一次', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final held = inEp.submit(
        512,
      ); // 1: queue head parked (no script completion)
      fake.throwOnNextSubmission = true;
      final breached = inEp.submit(
        512,
      ); // 2: sync breach throw → other fallback
      await expectLater(breached, throwsA(isA<UsbOtherException>()));
      expect(inEp.pending, 1, reason: '违约传输不占位——仅队头在飞');
      expect(fake.throwOnNextSubmission, isFalse, reason: '旋钮恰消耗一次');

      final next = inEp.submit(512); // 3: next submission after the breach
      fake.script([
        complete(1, data: [10]),
        complete(3, data: [30]),
      ]);
      // 3 is delivered after 1 via the FIFO (legitimate ordering); if 2
      // had occupied a zombie head slot, 3 would never be delivered —
      // this await landing is itself the observable proof that a breach
      // takes no slot.
      expect((await next).data, [30]);
      expect((await held).data, [10]);
    });

    test('OUT：同款兜底（违约形态以 Error 出场——catch (_) 吞 Error 系'
        '钉现状）+ 旋钮单发不粘后续提交', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      fake.throwOnNextSubmission = true;
      final breached = outEp.submit(Uint8List.fromList([1, 2, 3]));
      await expectLater(breached, throwsA(isA<UsbOtherException>()));
      expect(outEp.pending, 0, reason: '违约传输不占位');
      expect(fake.throwOnNextSubmission, isFalse, reason: '旋钮恰消耗一次');

      // The knob is single-shot: the next submission is accepted and
      // delivered normally (a breach does not contaminate later
      // submissions).
      final next = outEp.submit(Uint8List.fromList([4, 5]));
      fake.script([complete(2, actualLength: 2)]);
      expect(await next, 2);
    });
  });

  group('断连收尾（§6.1/§6.2/§5.1.3 表注）', () {
    test('在飞以 Disconnected 终结 + partialData 拷出', () async {
      final device = _bulkDevice();
      final (fake, _, _, inEp, _) = await _open(device);

      final future = inEp.submit(1024);
      fake.script([
        failWith(1, BackendTransferError.disconnected, partialData: [7, 7]),
      ]);
      await expectLater(
        future,
        throwsA(
          isA<UsbTransferDisconnectedException>().having(
            (e) => e.partialData,
            'partialData',
            [7, 7],
          ),
        ),
      );
    });

    test('断连后新 submit：提交侧归类为 Disconnected（§5.1.3）', () async {
      final device = _bulkDevice();
      final (fake, _, _, inEp, _) = await _open(device);

      fake.unplug(device);
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferDisconnectedException>()),
        reason: '断连后新 submit 不进系统、以 Disconnected 从完成侧终结',
      );
    });
  });

  group('reset / setConfiguration 收尾（§6.6/§6.8 类型分立）', () {
    test('reset 在飞 → Invalidated（非 Disconnected 出场断言）+ 新 submit 同型', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(512);
      await handle.reset();
      await expectLater(
        future,
        throwsA(
          isA<UsbTransferInvalidatedException>().having(
            (e) => e is! UsbTransferDisconnectedException,
            '成因分立（0072）',
            isTrue,
          ),
        ),
      );
      // After reset the handle's IO is dead: new submissions terminate
      // with a simulated Invalidated.
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferInvalidatedException>()),
      );
    });

    test('setConfiguration 前置违反（已 claim）→ Busy；在飞不受波及', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbBusyException>()),
      );

      final future = inEp.submit(512);
      await expectLater(
        handle.setConfiguration(0),
        throwsA(isA<UsbBusyException>()),
        reason: 'claim 在场仍拒绝——前置违反不触发收尾',
      );
      expect(inEp.pending, 1, reason: '前置违反路径在飞不受影响');
      fake.script([
        complete(1, data: [3]),
      ]);
      expect((await future).data, [3]);
    });
  });

  group('生命周期收尾（§8.1/§8.2 处置顺序）', () {
    test('close：在飞以 Cancelled 终结 → close Future 完成于其后；冻结后 submit 同型', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(512);
      final settled = <String>[];
      future.then(
        (_) => settled.add('ok'),
        onError: (Object e) => settled.add('err'),
      );
      await handle.close();
      expect(settled, ['err'], reason: 'close Future 完成时在飞已先行终结');
      await expectLater(future, throwsA(isA<UsbTransferCancelledException>()));
      // Frozen from the call site: after close the submit family delivers
      // simulated Cancelled from the completion side.
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        inEp.read(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
    });

    test('release：在飞先取消并等待终结，其后端点死态（§8.1）', () async {
      final (_, handle, iface, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(512);
      final settled = <String>[];
      future.then(
        (_) => settled.add('ok'),
        onError: (Object e) => settled.add('err'),
      );
      await iface.release();
      expect(settled, ['err']);
      await expectLater(future, throwsA(isA<UsbTransferCancelledException>()));
      expect(() => inEp.pending, throwsStateError);
      await handle.close();
    });

    test('setAltSetting 在飞 → Busy（§1.2 设备级操作）', () async {
      final (fake, _, iface, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(512);
      // Endpoint-in-hand (already established by _open's endpoint()) and
      // in-flight transfers are the two combined criteria — on the public
      // API in-flight always implies endpoint-in-hand (submission goes
      // through endpoint()); the message must name the in-flight clause.
      await expectLater(
        iface.setAltSetting(0),
        throwsA(
          isA<UsbBusyException>().having(
            (e) => e.message,
            'message',
            contains('在飞传输 1 个'),
          ),
        ),
      );
      fake.script([
        complete(1, data: [1]),
      ]);
      await future;
    });
  });

  group('submitZlp（§3.4.3/§3.4.9 端点类型边界）', () {
    test('bulk 端点：零长 OUT 提交、正常完成', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final future = outEp.submitZlp();
      fake.script([complete(1, actualLength: 0)]);
      await future;
    });

    test('排队语义（§3.4.2）：排在之前全部在飞写之后、FIFO 末位（测试审查批）', () async {
      // "Queued after all writes already submitted on this endpoint" —
      // with a held write present, the ZLP's submission order must come
      // after it (the premise for the endpoint FIFO guaranteeing wire
      // order).
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final writeFuture = outEp.submit(Uint8List.fromList(List.filled(8, 1)));
      final zlpFuture = outEp.submitZlp();
      final ids = fake.submissions.map((s) => s.transferId).toList();
      expect(ids, [1, 2], reason: '写在前、零长 OUT 在末位');
      expect(fake.submissions.last.length, 0, reason: 'ZLP = 零长 OUT');

      final done = <String>[];
      final w = writeFuture.then((_) => done.add('w'));
      final z = zlpFuture.then((_) => done.add('z'));
      fake.script([complete(1, actualLength: 8), complete(2, actualLength: 0)]);
      await Future.wait([w, z]);
      expect(done, ['w', 'z'], reason: 'ZLP 最后完成（终止包语义）');
    });

    test('interrupt 端点：InvalidTransfer 完成侧终结（ZLP 是 bulk 终止语义）', () async {
      final (_, _, _, _, outEp) = await _open(_interruptDevice());

      await expectLater(
        outEp.submitZlp(),
        throwsA(isA<UsbInvalidTransferException>()),
      );
    });
  });
}
