// Windows-style disconnect freeze: after the disconnect flag is set, the
// submit family synthesizes a Disconnected completion; combined with the
// dead-state ranking (persistent dead states checked first, the
// disconnect flag second) and the close/release boundedness regressions
// (disconnect + new submit → close returns within a bound).
//
// Driver shape: a live watchDevices session (the flag is set when the
// BackendDeviceLeft event is orchestrated; without a watch there is no
// flag) plus the fake knob disconnectSubmissionsAccepted, which mirrors
// the Windows accepted-submission window (without the guard, an accepted
// submission hangs forever and cancellation is useless on a gone device).
// The default Linux/macOS rejection shape is already pinned in
// bulk_transfer_test and is not redone here.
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

/// Submission-settlement assertion body with the disconnect flag present
/// (the wording is the unified semantics — same source as the
/// batch-termination message).
final _disconnected = isA<UsbTransferDisconnectedException>().having(
  (e) => e.message,
  'message',
  contains('设备已断开'),
);

/// Capture face for "settles with an error": done / close must not
/// succeed (fail's Never return type must not leak into then-callback
/// inference, or the statements after it become dead code).
Future<Object> _errorOf(Future<void> f) async {
  try {
    await f;
  } on Object catch (e) {
    return e;
  }
  fail('Future 不得成功');
}

/// Stream-subscription capture leg (shared by the pipeline cases):
/// subscribe → collect the error → await done (5s bound) → unsubscribe,
/// returning the first error (an error-closed pipeline yields exactly
/// one; more than one explodes via `.single` and fails the test).
Future<Object> _errorOfStream(Stream<void> stream) async {
  final errors = <Object>[];
  final done = Completer<void>();
  final sub = stream.listen((_) {}, onError: errors.add, onDone: done.complete);
  await done.future.timeout(const Duration(seconds: 5));
  await sub.cancel();
  return errors.single;
}

/// Open + claim + endpoints + a watch (the flag-setting face). [accepted]
/// is the [FakeUsbBackend.disconnectSubmissionsAccepted] knob value
/// (default true = the Windows accepted-submission shape).
/// Returns (fake, device, handle, iface, IN, OUT, watch subscription).
Future<
  (
    FakeUsbBackend,
    FakeDevice,
    UsbDeviceHandle,
    UsbInterface,
    UsbInEndpoint,
    UsbOutEndpoint,
    StreamSubscription<UsbHotplugEvent>,
  )
>
_open({bool accepted = true}) async {
  final device = _bulkDevice();
  final fake = FakeUsbBackend(devices: [device]);
  fake.disconnectSubmissionsAccepted =
      accepted; // Windows accepted-submission shape.
  debugBackend = fake;
  final sub = watchDevices().listen((_) {});
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (
    fake,
    device,
    handle,
    iface,
    iface.endpoint(0x81) as UsbInEndpoint,
    iface.endpoint(0x02) as UsbOutEndpoint,
    sub,
  );
}

/// Disconnect + event delivery (flag set): unplug hands the in-flight
/// settlement to the core (Windows does not actively complete in-flight
/// IO on unplug; the settlement is synthesized by the core), then yields
/// one event-loop turn.
Future<void> _unplugDelivered(FakeUsbBackend fake, FakeDevice device) async {
  fake.unplug(device, backendSideFinalize: false);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('断连旗矩阵（0177——五入口模拟完成，§6.2/§7.4）', () {
    test('IN submit / read · OUT write / submit / submitZlp：以 Disconnected '
        '从完成侧模拟终结——不进后端、不占 FIFO 位', () async {
      final (fake, device, _, _, inEp, outEp, sub) = await _open();
      await _unplugDelivered(fake, device);

      // Each of the five entries: same-type settlement, and the backend's
      // submission ledger stays empty (zero acceptances — the strongest
      // observable face of "a synthesized completion takes no FIFO slot").
      await expectLater(inEp.submit(512), throwsA(_disconnected));
      await expectLater(
        inEp.read(512, timeout: const Duration(seconds: 2)),
        throwsA(_disconnected),
      );
      await expectLater(outEp.submit(Uint8List(64)), throwsA(_disconnected));
      await expectLater(outEp.submitZlp(), throwsA(_disconnected));
      await expectLater(
        outEp.write(Uint8List(64), timeout: const Duration(seconds: 2)),
        throwsA(_disconnected),
      );
      expect(fake.submissions, isEmpty, reason: '守卫在同步段短路——后端零受理');

      await sub.cancel();
    });

    test('便捷层 timed read 立即 Disconnected（0176 R1「便捷 IN timed 永挂」'
        '形态的消解面——超时定时器从不武装）', () async {
      final (fake, device, _, _, inEp, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      // The type assertion is the discriminator: if the convenience-layer
      // timeout were armed, the settlement type would be the Timeout
      // family (the real failure shape was an armed timeout with a
      // useless cancellation and a forever-pending Future; the 5s outer
      // bound turns that regression into a fast failure).
      await expectLater(
        inEp
            .read(512, timeout: const Duration(seconds: 2))
            .timeout(const Duration(seconds: 5)),
        throwsA(_disconnected),
      );
      expect(fake.submissions, isEmpty);

      await sub.cancel();
    });

    test('断连时刻在飞传输照常批量终结（旗只拦新提交——在飞面零改动）', () async {
      final (fake, device, _, _, inEp, _, sub) = await _open();
      // No script: the submission is accepted and hangs; when the
      // disconnect event arrives, the core synthesizes Disconnected (the
      // registry's message differs from the guard's — asserted by type).
      // The listener goes on first (propagation without a listener is an
      // unhandled zone error).
      final future = inEp.submit(512);
      var settled = false;
      future.then<void>(
        (_) {},
        onError: (_) {
          settled = true;
        },
      );
      await Future<void>.delayed(
        Duration.zero,
      ); // Let the submission land in flight first.
      await _unplugDelivered(fake, device);
      expect(settled, true, reason: '在飞批量终结先于断言面完成');
      await expectLater(
        future,
        throwsA(isA<UsbTransferDisconnectedException>()),
      );

      await sub.cancel();
    });
  });

  group('0173 死态格组合排名（0177——持久死态胜出、断连旗第二序）', () {
    test('×closed：断连→close 后 submit 以 Cancelled（「句柄已 close」'
        '文案——死态格第一序）', () async {
      final (fake, device, handle, _, inEp, outEp, sub) = await _open();
      await _unplugDelivered(fake, device);

      await handle
          .close(); // close after disconnect is bounded (see the group below).
      await expectLater(
        inEp.submit(512),
        throwsA(
          isA<UsbTransferCancelledException>().having(
            (e) => e.message,
            'message',
            contains('句柄已 close'),
          ),
        ),
      );
      await expectLater(
        outEp.write(Uint8List(64)),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });

    test('×released：断连→release 后 submit 以 Cancelled（「接口已 '
        'release」文案——死态格第一序）', () async {
      final (fake, device, _, iface, inEp, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      await iface
          .release(); // release after disconnect is bounded (the in-flight set is always empty).
      await expectLater(
        inEp.submit(512),
        throwsA(
          isA<UsbTransferCancelledException>().having(
            (e) => e.message,
            'message',
            contains('接口已 release'),
          ),
        ),
      );
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });

    test('×invalidated：reset→断连双旗组合 submit 以 Invalidated（文案排 '
        'invalidated——0173 排名的断连面延伸）', () async {
      final (fake, device, handle, _, inEp, _, sub) = await _open();
      await handle
          .reset(); // reset succeeds first and sets _invalidated (the fake keeps the device object).
      await _unplugDelivered(
        fake,
        device,
      ); // The disconnect then sets _disconnected.

      await expectLater(
        inEp.submit(512),
        throwsA(
          isA<UsbTransferInvalidatedException>().having(
            (e) => e.message,
            'message',
            contains('句柄已 reset/setConfiguration'),
          ),
        ),
      );
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });
  });

  group('0176 场景回归（0177 主判据——close / release 编排有界化）', () {
    test('断连 + 新 submit（被拒）→ close 有界返回（R1 五轮 >150s 永挂面'
        '的消解）', () async {
      final (fake, device, handle, _, inEp, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      // The hang report's operational sequence (disconnect → new submit →
      // close): the guard rejects the submission in the synchronous
      // section → the _cancelInFlight wait face is always empty → close is
      // no longer suppressed by a hung submission (the flag is set after
      // the batch settlement — the timing cash-in of an already-drained
      // in-flight set).
      await expectLater(inEp.submit(512), throwsA(_disconnected));
      expect(fake.submissions, isEmpty);
      await handle.close().timeout(const Duration(seconds: 5));
      await sub.cancel();
    });

    test('断连后直接 close（无新 submit）同样有界（正姿势路径不回归）', () async {
      final (fake, device, handle, _, _, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      await handle.close().timeout(const Duration(seconds: 5));
      await sub.cancel();
    });

    test('断连 + 新 submit + release：接口回收路径有界', () async {
      final (fake, device, _, iface, inEp, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      await expectLater(inEp.submit(512), throwsA(_disconnected));
      await iface.release().timeout(const Duration(seconds: 5));
      await sub.cancel();
    });
  });

  group('pipeline 三入口守卫（0178——断连后新管道立即 Disconnected 错误关闭，§6.2 pipeline 轨）', () {
    /// Scenario leg for a new stream subscription after disconnect:
    /// returns an (error, backendSubmissions) record. Both knob shapes
    /// (true = Windows accepts / false = Linux rejects) converge on the
    /// same type — after the guard short-circuits synchronously, the two
    /// shapes are indistinguishable to the backend.
    Future<({Object error, int backendSubmissions})> streamLegAfterDisconnect({
      required bool accepted,
    }) async {
      final (fake, device, _, _, inEp, _, sub) = await _open(
        accepted: accepted,
      );
      await _unplugDelivered(fake, device);

      final error = await _errorOfStream(inEp.stream(transferSize: 512));
      await sub.cancel();
      final count = fake.submissions.length;
      resetBackend(); // Self-contained leg: swapping backends requires a
      // reset first — the precondition for running both shapes back to back.
      return (error: error, backendSubmissions: count);
    }

    /// Scenario leg for a new sink enqueue after disconnect (add + close flush), same return face.
    Future<({Object error, int backendSubmissions})> sinkLegAfterDisconnect({
      required bool accepted,
      bool terminateZlp = false,
    }) async {
      final (fake, device, _, _, _, outEp, sub) = await _open(
        accepted: accepted,
      );
      await _unplugDelivered(fake, device);

      final sink = outEp.sink(terminateWithZeroLengthPacket: terminateZlp);
      Object error;
      if (terminateZlp) {
        // No add: close goes straight to the terminating ZLP — the pipelineSubmitZlp discriminator.
        error = await _errorOf(sink.close());
      } else {
        sink.add(Uint8List(64));
        error = await _errorOf(sink.done);
        await _errorOf(
          sink.close(),
        ); // Already sealed: idempotent return of the same sealed Future.
      }
      await sub.cancel();
      final count = fake.submissions.length;
      resetBackend(); // Self-contained leg: swapping backends requires a reset first.
      return (error: error, backendSubmissions: count);
    }

    test('新 stream 订阅（pipelineSubmitIn）：双形态收敛——立即 Disconnected '
        '错误关闭 + 后端零受理', () async {
      final win = await streamLegAfterDisconnect(accepted: true);
      final linux = await streamLegAfterDisconnect(accepted: false);
      expect(win.error, _disconnected, reason: 'Windows 受理形态：守卫先于后端');
      expect(linux.error, _disconnected, reason: 'Linux 受理拒形态：自然形态对齐');
      expect(win.backendSubmissions, 0, reason: '守卫在同步段短路（§7.4 不占 FIFO 位）');
      expect(linux.backendSubmissions, 0, reason: '守卫短路使受理拒形态也不达后端');
    });

    test('新 sink add（pipelineSubmitOut）：双形态收敛——done 立即 '
        'Disconnected + 后端零受理', () async {
      final win = await sinkLegAfterDisconnect(accepted: true);
      final linux = await sinkLegAfterDisconnect(accepted: false);
      expect(win.error, _disconnected, reason: 'Windows 受理形态：守卫先于后端');
      expect(linux.error, _disconnected, reason: 'Linux 受理拒形态：自然形态对齐');
      expect(win.backendSubmissions, 0, reason: '守卫在同步段短路（§7.4 不占 FIFO 位）');
      expect(linux.backendSubmissions, 0, reason: '守卫短路使受理拒形态也不达后端');
    });

    test('新 sink close 收尾 ZLP（pipelineSubmitZlp）：立即 Disconnected——'
        'close 冲刷不入挂死窗口', () async {
      final (fake, device, _, _, _, outEp, sub) = await _open();
      await _unplugDelivered(fake, device);

      final sink = outEp.sink(terminateWithZeroLengthPacket: true);
      await expectLater(sink.close(), throwsA(_disconnected));
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });

    test('sink close 无 ZLP 无排队：done 正常完成（零提交路径不受守卫波及）', () async {
      final (fake, device, _, _, _, outEp, sub) = await _open();
      await _unplugDelivered(fake, device);

      final sink = outEp.sink();
      await sink.close();
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });
  });

  group('pipeline 组合格排名（0178——死态先查、断连旗第二序，0177 同款构造序）', () {
    // The pipeline-entry combination cells are constructed through the
    // "stream() created before the dead state + listened after it" window
    // (an unsubscribed pipeline is not in the kill registry — the border
    // window between creation-face live pipelines and kill-face layering;
    // the sink side attaches at creation, so its dead state always arrives
    // via pipelineShutdown — an existing face, not this group's
    // discriminator).

    test('×closed：断连→close 后订阅以 Cancelled（「句柄已 close」文案'
        '——死态格第一序）', () async {
      final (fake, device, handle, _, inEp, _, sub) = await _open();
      final stream = inEp.stream(
        transferSize: 512,
      ); // Created before the dead state.
      await _unplugDelivered(fake, device);
      await handle.close();

      final error = await _errorOfStream(stream);
      expect(
        error,
        isA<UsbTransferCancelledException>().having(
          (e) => e.message,
          'message',
          contains('句柄已 close'),
        ),
      );
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });

    test('×released：断连→release 后订阅以 Cancelled（「接口已 release」'
        '文案——死态格第一序）', () async {
      final (fake, device, _, iface, inEp, _, sub) = await _open();
      final stream = inEp.stream(transferSize: 512);
      await _unplugDelivered(fake, device);
      await iface.release();

      final error = await _errorOfStream(stream);
      expect(
        error,
        isA<UsbTransferCancelledException>().having(
          (e) => e.message,
          'message',
          contains('接口已 release'),
        ),
      );
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });

    test('×invalidated：reset→断连双旗组合订阅以 Invalidated（文案排 '
        'invalidated——死态格第一序）', () async {
      final (fake, device, handle, _, inEp, _, sub) = await _open();
      final stream = inEp.stream(transferSize: 512);
      await handle
          .reset(); // reset succeeds first and sets _invalidated (the fake keeps the device object).
      await _unplugDelivered(
        fake,
        device,
      ); // The disconnect then sets _disconnected.

      final error = await _errorOfStream(stream);
      expect(
        error,
        isA<UsbTransferInvalidatedException>().having(
          (e) => e.message,
          'message',
          contains('句柄已 reset/setConfiguration'),
        ),
      );
      expect(fake.submissions, isEmpty);
      await sub.cancel();
    });
  });

  group('0176 回归（0178——close 旁门经 stream/sink 通道的消解）', () {
    test('断连 + 新 stream 订阅（被拒）→ close 有界返回（批记录 §二 case1 '
        '旁门形态的消解）', () async {
      final (fake, device, handle, _, inEp, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      await _errorOfStream(inEp.stream(transferSize: 512));
      expect(fake.submissions, isEmpty, reason: '登记簿恒空 → close 等待面恒空');
      await handle.close().timeout(const Duration(seconds: 5));
      await sub.cancel();
    });

    test('断连 + 新 sink 入队（被拒）→ close 有界返回（case2 旁门形态）', () async {
      final (fake, device, handle, _, _, outEp, sub) = await _open();
      await _unplugDelivered(fake, device);

      final sink = outEp.sink();
      sink.add(Uint8List(64));
      await expectLater(sink.done, throwsA(_disconnected));
      expect(fake.submissions, isEmpty);
      await handle.close().timeout(const Duration(seconds: 5));
      await sub.cancel();
    });
  });
}
