// Public-API regression suite for the stream / sink assembly layer: stream
// subscription cancellation, cancelAll teardown of live pipelines, slow
// consumer pause / resume refill behavior, unbounded sink add queuing,
// default batching and flush-on-full, close flushing and
// terminateWithZeroLengthPacket, sink exclusivity rejections and ZLP
// endpoint-type boundaries, release / close / disconnect / reset /
// setConfiguration outcome typing for live pipelines, and the one-shot
// mixed-submission-face debug hint. All tests drive the public API over
// the injected fake backend; resetBackend yields deterministic transfer
// ids (the first submission = 1).
import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/debug_hints.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (flash-drive vector: interface 0 bulk IN 0x81 + bulk OUT 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Interrupt device (HID vector: interface 0 interrupt IN 0x81 + OUT 0x02, mps 64).
FakeDevice _interruptDevice() =>
    fakeDeviceFromVector(_vector('golden-hid-gamepad'));

Future<
  (FakeUsbBackend, UsbDeviceHandle, UsbInterface, UsbInEndpoint, UsbOutEndpoint)
>
_open(FakeDevice device, {bool interruptTimedExclusive = false}) async {
  final fake = FakeUsbBackend(devices: [device]);
  fake.interruptTimedExclusive = interruptTimedExclusive;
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

Uint8List _bytes(int n, [int fill = 7]) =>
    Uint8List.fromList(List.filled(n, fill));

void main() {
  setUp(() {
    resetBackend();
    resetDebugLogs();
  });
  tearDown(resetBackend);

  group('stream 组装基线（buffers §3.4.4）', () {
    test('订阅即保有 numTransfers 个在飞、完成即续补', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final sub = inEp
          .stream(transferSize: 512, numTransfers: 2)
          .listen(chunks.add);
      expect(fake.submissions.length, 2, reason: 'onListen 同步补满在飞');

      fake.script([
        complete(1, data: [1, 2, 3]),
      ]);
      await fake.idle();
      expect(chunks, [
        [1, 2, 3],
      ]);
      expect(fake.submissions.length, 3, reason: '完成后续补（保有 2 个在飞）');
      await sub.cancel();
    });

    test('transferSize 缺省 = min(maxPacketSize × 16, 64 KiB)', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final sub = inEp.stream().listen((_) {});
      expect(fake.submissions.first.length, 512 * 16, reason: 'mps 512 → 8192');
      await sub.cancel();
    });

    test('参数域：numTransfers / transferSize 非法同步 ArgumentError', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());
      expect(() => inEp.stream(numTransfers: 0), throwsArgumentError);
      expect(
        () => inEp.stream(transferSize: 100), // 100 % 512 != 0
        throwsArgumentError,
      );
    });

    test('splitOnShortPacket=false：每传输一块（chunk 边界为实现自由）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final sub = inEp
          .stream(transferSize: 512, numTransfers: 2)
          .listen(chunks.add);
      fake.script([
        complete(1, data: _bytes(512, 1)),
        complete(2, data: [9, 9]), // short read
      ]);
      await fake.idle();
      expect(chunks.map((c) => c.length), [512, 2]);
      await sub.cancel();
    });

    test('splitOnShortPacket=true：满额传输累积、短包处切分', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final sub = inEp
          .stream(transferSize: 512, numTransfers: 2, splitOnShortPacket: true)
          .listen(chunks.add);
      fake.script([
        complete(
          1,
          data: _bytes(512, 1),
        ), // full-size: accumulated, not delivered
        complete(2, data: [5, 6]), // short packet: splits out the 512+2 message
      ]);
      await fake.idle();
      expect(chunks.length, 1);
      expect(chunks.single.length, 514);
      expect(chunks.single[511], 1);
      expect(chunks.single[512], 5);
      expect(chunks.single[513], 6);
      await sub.cancel();
    });

    test('splitOnShortPacket=true：单传输短包 = 单块快路径（消息边界恰在'
        '传输边界——测试审查批）', () async {
      // Fast path for carry.length == 1 (direct delivery of the single
      // carried chunk): pins independent per-message delivery when every
      // message is exactly one transfer.
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final sub = inEp
          .stream(transferSize: 512, numTransfers: 1, splitOnShortPacket: true)
          .listen(chunks.add);
      fake.script([
        complete(
          1,
          data: [1, 2, 3],
        ), // first message (short packet is the boundary)
      ]);
      await fake.idle();
      // Second message once the refill lands.
      fake.script([
        complete(2, data: [4]),
      ]);
      await fake.idle();
      expect(chunks, hasLength(2));
      expect(chunks[0], [1, 2, 3]);
      expect(chunks[1], [4]);
      await sub.cancel();
    });

    test('传输错误（STALL）→ 流以同款错误关闭', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
              done.complete();
            },
            onDone: done.complete,
          );
      fake.script([failWith(1, BackendTransferError.stall)]);
      await done.future;
      expect(errors.single, isA<UsbStallException>());
      await sub.cancel();
    });
  });

  group('订阅取消（§7.6）', () {
    test('cancel 订阅 = 库内取消在飞并等待终结；已交付 chunk 不撤回', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final sub = inEp
          .stream(transferSize: 512, numTransfers: 2)
          .listen(chunks.add);
      fake.script([
        complete(1, data: [8]),
      ]);
      await fake.idle();
      expect(chunks, [
        [8],
      ]);

      // In flight now are the two refills (ids 2 and 3); the cancel future
      // completes only after both settle (the await surface of onCancel).
      await sub.cancel();
      expect(inEp.pending, 0, reason: '订阅取消后该流在飞清零');
      expect(fake.submissions.where((s) => !s.resolved), isEmpty);
      expect(chunks, [
        [8],
      ], reason: '已交付 chunk 不撤回');
    });

    test('快照语义不受牵涉（§4.1.1）：取消后新 submit 照常交付', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final sub = inEp.stream(transferSize: 512).listen((_) {});
      await sub.cancel();

      final future = inEp.submit(512);
      // Submission ids are derived: submit registers synchronously, so
      // .last is this transfer — drift fails visibly instead of hanging.
      final newId = fake.submissions.last.transferId;
      fake.script([
        complete(newId, data: [3]),
      ]);
      expect((await future).data, [3]);
    });
  });

  group('慢消费者（§7.7）', () {
    test('pause 停止补充在飞（收齐不续发）、resume 续补', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      // Data received while paused stays buffered by the subscription; it is delivered only after resume.
      final chunks = <Uint8List>[];
      final sub = inEp
          .stream(transferSize: 512, numTransfers: 2)
          .listen(chunks.add);
      sub.pause();
      // The two in-flight transfers at pause time complete without
      // refills (a paused subscription still counts as a live pipeline;
      // see the interrupt group for that criterion).
      fake.script([
        complete(1, data: [1]),
        complete(2, data: [2]),
      ]);
      await fake.idle();
      expect(fake.submissions.length, 2, reason: '收齐后不再续发');
      expect(chunks, isEmpty, reason: 'paused 期间暂存不投递');

      // onResume is scheduled through the event loop (async controller) — wait a turn before asserting.
      sub.resume();
      await Future<void>.delayed(Duration.zero);
      expect(fake.submissions.length, 4, reason: 'resume 即续补');
      expect(chunks, [
        [1],
        [2],
      ], reason: '暂存数据在 resume 后投递');
      await sub.cancel();
    });

    test('sink add 无界排队无观测：pending 是在飞数不含内部队列', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(bufferSize: 1024);
      expect(outEp.pending, 0);
      sink.add(
        _bytes(600),
      ); // batch not full yet: internal buffer only, nothing submitted
      expect(outEp.pending, 0, reason: 'sink 内部队列不计入 pending（0078-C8）');
      expect(fake.submissions, isEmpty);
      sink.add(_bytes(600)); // flush-on-full (the remaining 176 stays buffered)
      expect(outEp.pending, 1);
      expect(fake.submissions.single.length, 1024);
      fake.script([
        complete(1, actualLength: 1024),
        complete(
          2,
          actualLength: 176,
        ), // close-flush batch (step waits for its submission)
      ]);
      await sink.close();
    });

    test(
      'add 空数据：同步 ArgumentError（ZLP 归 terminateWithZeroLengthPacket）',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();
        expect(() => sink.add(Uint8List(0)), throwsArgumentError);
        await sink.close();
      },
    );
  });

  group('cancelAll × 活跃管道（§7.6.1，0089）', () {
    test('活跃 stream 以 Cancelled 错误关闭；端点仍可用（新订阅照常）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      await inEp.cancelAll();
      await done.future;
      expect(errors.single, isA<UsbTransferCancelledException>());

      // The endpoint is unaffected: later submits work and a new
      // subscription can be established (its submissions start after the
      // pre-subscription count).
      final chunks = <Uint8List>[];
      // Refills submit during listen's synchronous section (onListen is
      // synchronous), so [priorCount] is the new pipeline's first transfer.
      final priorCount = fake.submissions.length;
      final sub2 = inEp.stream(transferSize: 512).listen(chunks.add);
      fake.script([
        complete(fake.submissions[priorCount].transferId, data: [4]),
      ]);
      await fake.idle();
      expect(chunks, [
        [4],
      ]);
      await sub.cancel();
      await sub2.cancel();
    });

    test('活跃 sink：done 以 Cancelled 失败、内部队列弃置', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(500)); // mid-batch (nothing in flight)
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await outEp.cancelAll();
      await closing;
      // The queue is dropped: a later close() returns the already-failed done and submits nothing new.
      await expectLater(
        sink.close(),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      expect(fake.submissions, isEmpty, reason: '攒批缓冲弃置、从未进系统');

      // The endpoint is unaffected: a fresh sink works.
      final fresh = outEp.sink();
      fresh.add(_bytes(4));
      fake.script([complete(1, actualLength: 4)]);
      await fresh.close();
    });
  });

  group('sink 组装（buffers §3.4.4/§3.4.2）', () {
    test('缺省不攒批：每次 add 立即一个传输', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(300));
      sink.add(_bytes(10));
      expect(fake.submissions.map((s) => s.length), [300, 10]);
      fake.script([
        complete(1, actualLength: 300),
        complete(2, actualLength: 10),
      ]);
      await sink.close();
    });

    test('攒满即发（发出长度 = 恰好一批）、溢出留缓冲续攒', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(600));
      expect(fake.submissions, isEmpty);
      sink.add(_bytes(600)); // 600+600 → submit 1024, keep 176 buffered
      expect(fake.submissions.single.length, 1024);
      fake.script([complete(1, actualLength: 1024)]);
      await fake.idle();
      final closing = sink.close(); // flush 176 (id 2)
      expect(fake.submissions[1].length, 176);
      fake.script([complete(2, actualLength: 176)]);
      await closing;
    });

    test('close 冲刷不足一批 + terminateWithZeroLengthPacket 补发零长写', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(terminateWithZeroLengthPacket: true);
      sink.add(_bytes(64));
      fake.script([complete(1, actualLength: 64)]);
      final closing = sink.close();
      await fake.idle();
      // The ZLP queues behind the submitted write (natural FIFO): after
      // the close() flush completes, a zero-length bulk OUT is submitted.
      expect(fake.submissions[1].length, 0, reason: 'ZLP = 零长 OUT 提交');
      fake.script([complete(2, actualLength: 0)]);
      await closing;
      await sink.done;
    });

    test('close() 幂等：二次调用等值完成、不再冲刷（测试审查批——原 '
        'identical 断言钉实现形态，返回等值新 Future 的合规实现会假红）', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();
      sink.add(_bytes(64)); // one in flight (id 1)

      final first = sink.close();
      final second = sink.close();
      // The flushed write must settle first: after delivery, both awaits
      // complete normally with zero new submissions (no second flush).
      fake.script([complete(1, actualLength: 64)]);
      await second;
      await first;
      expect(fake.submissions, hasLength(1), reason: '幂等：无二次冲刷提交');
      await sink.done;
    });
  });

  group('addStream（StreamSink 标准成员——测试审查批：整面此前零测试）', () {
    test('正常路径：源流逐项入队、冲刷、完成', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp
          .sink(); // no batching by default: one submission per add

      final controller = StreamController<Uint8List>();
      final done = sink.addStream(controller.stream);
      controller.add(_bytes(64, 1));
      controller.add(_bytes(64, 2));
      await controller.close();
      await Future<void>.delayed(
        Duration.zero,
      ); // let the source microtasks land
      expect(fake.submissions.map((s) => s.transferId), [
        1,
        2,
      ], reason: '源流两项各成一提交（无攒批）');
      fake.script([
        complete(1, actualLength: 64),
        complete(2, actualLength: 64),
      ]);
      await done;
      expect(fake.submissions, hasLength(2));
      // The sink stays open after addStream completes: direct add / close still work.
      sink.add(_bytes(64, 3));
      fake.script([complete(3, actualLength: 64)]);
      await sink.close();
      await sink.done;
    });

    test('守卫：addStream 进行中直接 add / 二次 addStream / close 均 StateError', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      final controller = StreamController<Uint8List>();
      final done = sink.addStream(controller.stream);
      // The three guards while addStream is in progress (StreamSink contract).
      expect(
        () => sink.add(_bytes(64)),
        throwsStateError,
        reason: 'addStream 进行中不得直接 add',
      );
      expect(
        () => sink.addStream(const Stream.empty()),
        throwsStateError,
        reason: 'addStream 不得重入',
      );
      expect(
        () => sink.close(),
        throwsStateError,
        reason: 'addStream 进行中不得 close',
      );

      await controller.close();
      await done;
      await sink.close();
    });

    test('守卫：已关闭（done 已定格）的 sink 上 addStream → StateError', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();
      await sink.close();
      expect(
        () => sink.addStream(const Stream.empty()),
        throwsStateError,
        reason: 'done 定格后不得再 addStream',
      );
    });

    test('源流错误：addStream 以同错完成、后续项不再入队（cancelOnError）', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      final controller = StreamController<Uint8List>();
      final done = sink.addStream(controller.stream);
      await Future<void>.delayed(Duration.zero); // let the subscription attach

      controller.addError(StateError('source failed'));
      await expectLater(done, throwsStateError);
      // The source closes after the error — enqueueing already stopped (the cancelOnError subscription is cancelled).
      await controller.close();
      expect(fake.submissions, isEmpty, reason: '错误先于任何数据：零入队');
      await sink.close();
    });

    test('源流错误（数据先行变体，0182）：已入队写照常落地、addStream 以源错'
        '终结、后续 close 成功', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      final controller = StreamController<Uint8List>();
      final done = sink.addStream(controller.stream);
      await Future<void>.delayed(Duration.zero); // let the subscription attach

      // Data lands first, the source errors later: already-enqueued writes still reach the system.
      controller.add(_bytes(64));
      await Future<void>.delayed(
        Duration.zero,
      ); // let the source delivery microtask land (enqueue submits immediately)
      // Submission id derived dynamically (drift fails visibly instead of hanging).
      fake.script([
        complete(fake.submissions.last.transferId, actualLength: 64),
      ]);
      await fake.idle();
      controller.addError(StateError('source failed'));
      await expectLater(done, throwsStateError);
      await controller.close();
      expect(fake.submissions, hasLength(1), reason: '错误前已入队的数据照常落地（源错不丢单）');
      expect(fake.submissions.single.length, 64);
      // The sink remains usable (a failed addStream settles only that call): a later close succeeds.
      await sink.close();
    });
  });

  group('sink 收尾分型（§3.1.9；§6.3/§8.2）', () {
    test('断连：活跃 stream 以 Disconnected 错误关闭（§6.3 前半）', () async {
      final device = _bulkDevice();
      final (fake, _, _, inEp, _) = await _open(device);

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      fake.unplug(device);
      await done.future;
      expect(errors.single, isA<UsbTransferDisconnectedException>());
      await sub.cancel();
    });

    test('handle close：活跃 stream 以 Cancelled 错误关闭（§8.2）', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      await handle.close();
      await done.future;
      expect(errors.single, isA<UsbTransferCancelledException>());
      await sub.cancel();
    });

    test('断连：在飞写以 Disconnected 终结 → done 报错', () async {
      final device = _bulkDevice();
      final (fake, _, _, _, outEp) = await _open(device);

      final sink = outEp.sink();
      sink.add(_bytes(64));
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferDisconnectedException>()),
      );
      fake.unplug(device);
      await closing;
    });

    test('断连：close() 冲刷以 Disconnected 报错（§6.3）', () async {
      final device = _bulkDevice();
      final (fake, _, _, _, outEp) = await _open(device);

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(64)); // mid-batch (not submitted)
      fake.unplug(device);
      await expectLater(
        sink.close(),
        throwsA(isA<UsbTransferDisconnectedException>()),
        reason: '冲刷提交经提交侧断连码归类为 Disconnected（§5.1.3 表注）',
      );
    });

    test('handle close：sink 冲刷以 Cancelled 失败（§8.2）', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(64)); // in flight, pending (no script step)
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
      await closing;
    });
  });

  group('release 对活跃管道（§3.1.13——08 挂账补全量）', () {
    test('活跃 stream 以 Cancelled 收尾（在飞窗口）', () async {
      final (fake, _, iface, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      await iface.release();
      await done.future;
      expect(errors.single, isA<UsbTransferCancelledException>());
      await sub.cancel();
    });

    test('零在飞窗口的 paused stream 同样收尾（击杀机理，0071-A 管道半边）', () async {
      final (fake, _, iface, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final finished = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512, numTransfers: 2)
          .listen((_) {}, onError: errors.add, onDone: finished.complete);
      sub.pause();
      fake.script([
        complete(1, data: [1]),
        complete(2, data: [2]),
      ]);
      await fake.idle();
      expect(inEp.pending, 0, reason: '收齐后零在飞（paused）');

      await iface.release();
      sub.resume(); // deliver the error/completion events buffered while paused
      await finished.future;
      expect(
        errors.single,
        isA<UsbTransferCancelledException>(),
        reason: '击杀先于在飞取消——零在飞窗口不依赖传输终结机理兜底',
      );
      await sub.cancel();
    });

    test('活跃 sink 冲刷以 Cancelled 失败', () async {
      final (_, _, iface, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(100)); // mid-batch (not submitted, nothing in flight)
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await iface.release();
      await closing;
    });

    test(
      'release 后端点死态：sink 创建同步 StateError、stream 订阅 Cancelled 错误流',
      () async {
        final (_, handle, iface, inEp, outEp) = await _open(_bulkDevice());

        await iface.release();
        expect(() => outEp.sink(), throwsStateError);

        final errors = <Object>[];
        final sub = inEp.stream().listen((_) {}, onError: errors.add);
        await Future<void>.delayed(Duration.zero);
        expect(errors.single, isA<UsbTransferCancelledException>());
        await sub.cancel();
        await handle.close();
      },
    );
  });

  group('reset / setConfiguration 对活跃管道（§6.6/§6.8）', () {
    test('setConfiguration 前置违反（已 claim）→ Busy：管道不受波击', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(64)); // in flight, pending (no script step)
      await expectLater(
        handle.setConfiguration(0),
        throwsA(isA<UsbBusyException>()),
      );
      expect(outEp.pending, 1, reason: '前置违反路径管道与在飞均不受影响');
      fake.script([complete(1, actualLength: 64)]);
      await sink.close();
    });

    test('reset：stream 以 Invalidated 错误关闭（类型分立，0072）', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      await handle.reset();
      await done.future;
      expect(
        errors.single,
        isA<UsbTransferInvalidatedException>().having(
          (e) => e is! UsbTransferDisconnectedException,
          '成因分立（0072）',
          isTrue,
        ),
      );
      await sub.cancel();
    });

    test('reset：sink done 以 Invalidated 失败', () async {
      final (_, handle, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(64)); // in flight, pending
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferInvalidatedException>()),
      );
      await handle.reset();
      await closing;
    });
  });

  group('interrupt 独占与 ZLP 端点边界（§3.1.15；buffers §3.4.8/§3.4.9）', () {
    test('timed 在飞期间创建的 sink 以 Exclusive 关闭、入队被拒', () async {
      final (fake, _, _, _, outEp) = await _open(
        _interruptDevice(),
        interruptTimedExclusive: true,
      );

      final timed = outEp.write(
        _bytes(64),
        timeout: const Duration(seconds: 5),
      ); // timed exclusive placeholder (no script step = pending;
      // multi-second headroom so script delivery never races the timer)
      // Synchronous placeholder assertion (write-side counterpart of the
      // read side's immediate pending==1 check in
      // interrupt_exclusive_test — no event-loop turn needed).
      expect(outEp.pending, 1, reason: 'timed write 判据检查 + 占位同步完成');
      await Future<void>.delayed(Duration.zero);

      final sink = outEp.sink();
      await expectLater(
        sink.done,
        throwsA(isA<UsbEndpointExclusiveException>()),
      );
      expect(() => sink.add(_bytes(64)), throwsStateError, reason: '入队被拒');

      fake.script([complete(1, actualLength: 64)]);
      await timed;
    });

    test('timed 在飞期间订阅的 stream 以 Exclusive 错误关闭', () async {
      final (fake, _, _, inEp, _) = await _open(
        _interruptDevice(),
        interruptTimedExclusive: true,
      );

      final timed = inEp.read(
        64,
        timeout: const Duration(seconds: 5),
      ); // multi-second headroom so script delivery never races the timer
      expect(inEp.pending, 1, reason: 'timed read 判据检查 + 占位同步完成（0103-C8）');
      await Future<void>.delayed(Duration.zero);

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp.stream().listen(
        (_) {},
        onError: (Object e) {
          errors.add(e);
        },
        onDone: done.complete,
      );
      await done.future;
      expect(errors.single, isA<UsbEndpointExclusiveException>());
      expect(fake.submissions.length, 1, reason: '被拒订阅零提交');

      fake.script([
        complete(1, data: [1]),
      ]);
      await timed;
      await sub.cancel();
    });

    test('方向一判据管道级（0071-A）：活跃 sink 在场即拒 timed 便捷调用', () async {
      final (fake, _, _, _, outEp) = await _open(
        _interruptDevice(),
        interruptTimedExclusive: true,
      );

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(
        _bytes(64),
      ); // mid-batch: nothing in flight, live pipeline present
      await expectLater(
        outEp.write(_bytes(64), timeout: const Duration(seconds: 5)),
        throwsA(isA<UsbEndpointExclusiveException>()),
        reason:
            '零在飞窗口不放行——防端点级取消误杀先在的无辜管道；'
            '同步拒绝不竞速，余量几秒级（0182）',
      );
      // Finish the pipeline: land the flush and observe done — a dangling
      // live pipeline risks unhandled async errors.
      final closing = sink.close();
      fake.script([
        complete(fake.submissions.last.transferId, actualLength: 64),
      ]);
      await closing;
      await sink.done;
    });

    test('方向一判据含 paused 订阅（0071-A 正向断言）', () async {
      final (fake, _, _, inEp, _) = await _open(
        _interruptDevice(),
        interruptTimedExclusive: true,
      );

      final sub = inEp.stream().listen((_) {});
      sub.pause();
      fake.script([
        complete(1, data: [1]),
        complete(2, data: [2]),
      ]);
      await fake.idle();
      expect(inEp.pending, 0, reason: 'paused 收齐：零在飞');

      await expectLater(
        inEp.read(64, timeout: const Duration(seconds: 5)),
        throwsA(isA<UsbEndpointExclusiveException>()),
        reason:
            '判据含 paused 订阅——不存在「暂停中的 stream 恢复即撞墙」'
            '窗口；同步拒绝不竞速，余量几秒级（0182）',
      );
      await sub.cancel();
    });

    test('冲刷中的 sink 同在判据内（边界 0077）', () async {
      final (fake, _, _, _, outEp) = await _open(
        _interruptDevice(),
        interruptTimedExclusive: true,
      );

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(64));
      final closing = sink.close(); // flush submission pending (no script step)
      await Future<void>.delayed(Duration.zero);
      await expectLater(
        outEp.write(_bytes(64), timeout: const Duration(seconds: 5)),
        throwsA(isA<UsbEndpointExclusiveException>()),
        reason:
            '已发起 close 冲刷而未完成者计入活跃管道；'
            '同步拒绝不竞速，余量几秒级（0182）',
      );
      // The timed write settles as a simulated Exclusive failure (never
      // reaches the system); the script completes the flush transfer
      // (pipeline alive until done settles).
      fake.script([complete(1, actualLength: 64)]);
      await closing;
    });

    test(
      'terminateWithZeroLengthPacket 在 interrupt 端点：done 以 InvalidTransfer 失败（§3.4.9）',
      () async {
        final (fake, _, _, _, outEp) = await _open(
          _interruptDevice(),
          interruptTimedExclusive: false,
        );

        final sink = outEp.sink(terminateWithZeroLengthPacket: true);
        sink.add(_bytes(64)); // id 1 pending
        final closing = sink.close();
        // Once the in-flight write settles, the ZLP stage fails via done
        // with an invalid-transfer error — ZLP is bulk-only semantics.
        fake.script([complete(1, actualLength: 64)]);
        await expectLater(closing, throwsA(isA<UsbInvalidTransferException>()));
      },
    );
  });

  group('混用提交面提示（§7.8，0092）', () {
    test('活跃 sink 在场：裸 write 触发一次性 Debug 提示', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(64));
      fake.script([complete(1, actualLength: 64)]);
      await sink.close();

      // After close the pipeline is deregistered — no further hint.
      final future = outEp.write(_bytes(64)); // id 2
      expect(debugHintLog, isNot(contains('mixed-submission-face')));

      // The hint fires only while a live sink exists (sink2's add is the bare write's counterpart).
      final sink2 = outEp.sink();
      sink2.add(_bytes(64)); // id 3
      final future2 = outEp.write(_bytes(64)); // id 4
      expect(debugHintLog, contains('mixed-submission-face'));
      fake.script([
        complete(2, actualLength: 64),
        complete(3, actualLength: 64),
        complete(4, actualLength: 64),
      ]);
      await future;
      await future2;
      await sink2.close();
    });

    test('submitZlp / submit 与活跃 sink 混用同款打点', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(bufferSize: 4096);
      sink.add(_bytes(64)); // mid-batch (live, nothing in flight)
      final zlp = outEp.submitZlp();
      expect(debugHintLog, contains('mixed-submission-face'));
      fake.script([complete(1, actualLength: 0)]);
      await zlp;
      final closing = sink.close(); // flush 64 (id 2)
      fake.script([complete(2, actualLength: 64)]);
      await closing;
    });
  });

  group('stream 运行时动态调深度（0169——nusb set_num_transfers 读侧对位）', () {
    test('返回型 additive：UsbStream is-a Stream（既有调用方零破坏）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final s = inEp.stream(transferSize: 512);
      expect(s, isA<Stream<Uint8List>>(), reason: '窄化返回型不破坏 Stream 赋值面');
      final sub = s.listen((_) {});
      await sub.cancel();
    });

    test('加深：立即补发到新深度', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final s = inEp.stream(transferSize: 512, numTransfers: 1);
      final sub = s.listen((_) {});
      expect(fake.submissions.length, 1);
      s.setNumTransfers(3);
      expect(fake.submissions.length, 3, reason: '加深立即补发到新深度');
      await sub.cancel();
    });

    test('减浅：只停续补、在飞自然收降零取消（数据照常交付）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final s = inEp.stream(transferSize: 512, numTransfers: 3);
      final sub = s.listen(chunks.add);
      expect(fake.submissions.length, 3);
      s.setNumTransfers(1);
      expect(fake.submissions.length, 3, reason: '减浅不取消在飞');
      fake.script([
        complete(1, data: [1]),
        complete(2, data: [2]),
        complete(3, data: [3]),
      ]);
      await fake.idle();
      expect(chunks, [
        [1],
        [2],
        [3],
      ], reason: '在飞数据照常交付（无丢弃面）');
      expect(fake.submissions.length, 4, reason: '收降至 0 后按新深度 1 续补恰一个');
      await sub.cancel();
    });

    test('pause 期间调深度：只改目标值不补发、resume 后按新深度续补（正交）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final s = inEp.stream(transferSize: 512, numTransfers: 2);
      final sub = s.listen(chunks.add);
      sub.pause();
      s.setNumTransfers(4);
      expect(fake.submissions.length, 2, reason: 'paused 期间不触发补发');
      fake.script([
        complete(1, data: [1]),
        complete(2, data: [2]),
      ]);
      await fake.idle();
      expect(fake.submissions.length, 2, reason: '收齐后仍不补（paused）');
      sub.resume();
      await Future<void>.delayed(Duration.zero);
      expect(fake.submissions.length, 6, reason: 'resume 按新深度 4 续补');
      expect(chunks, [
        [1],
        [2],
      ], reason: '暂存数据 resume 后投递');
      await sub.cancel();
    });

    test('未订阅时 setter 只改初值：订阅即按新深度补满', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final s = inEp.stream(transferSize: 512, numTransfers: 1);
      s.setNumTransfers(3);
      expect(fake.submissions, isEmpty, reason: '未订阅不得提交（先注册后提交）');
      final sub = s.listen((_) {});
      expect(fake.submissions.length, 3, reason: '订阅按调整后深度补满');
      await sub.cancel();
    });

    test('0 值与负值同步 ArgumentError（停流走 pause / cancelAll 两口）', () async {
      final (_, _, _, inEp, _) = await _open(_bulkDevice());

      final s = inEp.stream(transferSize: 512);
      expect(() => s.setNumTransfers(0), throwsArgumentError);
      expect(() => s.setNumTransfers(-1), throwsArgumentError);
    });

    test('死管道 setter 同步 StateError（cancelAll 击杀 / 订阅取消 / 错误关闭三形态）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      // Form 1: cancelAll kill (dead once the stream closes with a Cancelled error).
      final errors = <Object>[];
      final done = Completer<void>();
      final s1 = inEp.stream(transferSize: 512);
      final sub1 = s1.listen(
        (_) {},
        onError: errors.add,
        onDone: done.complete,
      );
      await inEp.cancelAll();
      await done.future;
      expect(() => s1.setNumTransfers(2), throwsStateError);
      await sub1.cancel();

      // Form 2: subscription cancelled (the pipeline is dead after onCancel).
      final s2 = inEp.stream(transferSize: 512);
      final sub2 = s2.listen((_) {});
      await sub2.cancel();
      expect(() => s2.setNumTransfers(2), throwsStateError);

      // Form 3: error-closed (dead once a STALL closes the stream with the same error).
      final errors3 = <Object>[];
      final done3 = Completer<void>();
      final s3 = inEp.stream(transferSize: 512);
      // The new pipeline's first id is anchored on live state, not a
      // literal per-form count — drift fails visibly here, not by hanging.
      final priorCount = fake.submissions.length;
      final sub3 = s3.listen(
        (_) {},
        onError: (Object e) {
          errors3.add(e);
          done3.complete();
        },
        onDone: done3.complete,
      );
      fake.script([
        failWith(
          fake.submissions[priorCount].transferId,
          BackendTransferError.stall,
        ),
      ]);
      await done3.future;
      expect(errors3.single, isA<UsbStallException>());
      expect(() => s3.setNumTransfers(2), throwsStateError);
      await sub3.cancel();
    });
  });

  group('sink 运行时深度上限（0169——nusb write 侧 set_num_transfers 对位）', () {
    test('返回型 additive：UsbStreamSink is-a StreamSink（既有调用方零破坏）', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      expect(sink, isA<StreamSink<Uint8List>>());
      await sink.close();
    });

    test('上限生效：达 cap 后新 add 入内部队列（pending 不含）、settle 后按 cap FIFO 放行', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.setNumTransfers(2);
      sink.add(_bytes(30, 1)); // id 1
      sink.add(_bytes(20, 2)); // id 2 (cap reached)
      sink.add(_bytes(10, 3)); // queued
      sink.add(_bytes(5, 4)); // queued
      expect(fake.submissions.map((s) => s.transferId), [1, 2]);
      expect(fake.submissions.map((s) => s.length), [30, 20]);
      expect(outEp.pending, 2, reason: '排队不计入 pending（§7.7 口径不变）');

      fake.script([complete(1, actualLength: 30)]);
      await fake.idle();
      expect(fake.submissions.map((s) => s.transferId), [
        1,
        2,
        3,
      ], reason: 'settle 后按 cap 放行队头');
      fake.script([
        complete(2, actualLength: 20),
        complete(3, actualLength: 10),
      ]);
      await fake.idle();
      // FIFO (lengths recorded at submission — slot reuse later does not
      // disturb assertions): queued data releases in add order (10 then 5).
      expect(fake.submissions.map((s) => s.transferId), [1, 2, 3, 4]);
      expect(fake.submissions.map((s) => s.length), [
        30,
        20,
        10,
        5,
      ], reason: '排队放行保序（FIFO）');
      fake.script([complete(4, actualLength: 5)]);
      await sink.close();
    });

    test('加深：立即放行排队数据到新上限', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.setNumTransfers(1);
      sink.add(_bytes(64, 1)); // id 1 submitted
      sink.add(_bytes(64, 2)); // queued
      expect(fake.submissions, hasLength(1));
      sink.setNumTransfers(3);
      expect(fake.submissions, hasLength(2), reason: '加深立即放行排队到新上限');
      fake.script([
        complete(1, actualLength: 64),
        complete(2, actualLength: 64),
      ]);
      await sink.close();
    });

    test('减浅：在飞自然收降不取消、排队数据不丢', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.setNumTransfers(2);
      sink.add(_bytes(64, 1)); // id 1
      sink.add(_bytes(64, 2)); // id 2
      sink.add(_bytes(64, 3)); // queued
      sink.add(_bytes(64, 4)); // queued
      sink.setNumTransfers(1);
      expect(fake.submissions, hasLength(2), reason: '减浅不动在飞不取消');

      fake.script([complete(1, actualLength: 64)]);
      await fake.idle();
      expect(fake.submissions, hasLength(2), reason: '在飞 1 ≥ 新上限 1：不放行');
      fake.script([complete(2, actualLength: 64)]);
      await fake.idle();
      expect(fake.submissions, hasLength(3), reason: '收降至 0 后按新上限放行恰一个');
      fake.script([complete(3, actualLength: 64)]);
      await fake.idle();
      expect(fake.submissions, hasLength(4), reason: '排队数据不丢（继续按上限放行）');
      fake.script([complete(4, actualLength: 64)]);
      await sink.close();
    });

    test('拷贝时点：入队同步段快照（其后修改 data 无影响）', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.setNumTransfers(1);
      sink.add(
        _bytes(64, 7),
      ); // id 1 (submitted directly — copied in the synchronous section)
      final queued = _bytes(64, 9);
      sink.add(queued); // queued — snapshotted at enqueue time
      queued[0] = 42; // mutated afterwards

      fake.script([complete(1, actualLength: 64)]);
      await fake.idle();
      final submitted = fake.submissions[1].buffer.asTypedList(64);
      expect(submitted[0], 9, reason: '入队同步段快照：其后修改无影响');
      fake.script([complete(2, actualLength: 64)]);
      await sink.close();
    });

    test('close 冲刷排队数据：done 于队列排空且在飞清零后完成', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.setNumTransfers(1);
      sink.add(_bytes(64, 1)); // id 1
      sink.add(_bytes(64, 2)); // queued
      sink.add(_bytes(64, 3)); // queued
      final closing = sink.close();
      await fake.idle();
      expect(fake.submissions, hasLength(1), reason: 'close 不越上限抢发');

      fake.script([complete(1, actualLength: 64)]);
      await fake.idle();
      expect(fake.submissions, hasLength(2));
      fake.script([complete(2, actualLength: 64)]);
      await fake.idle();
      expect(fake.submissions, hasLength(3));
      fake.script([complete(3, actualLength: 64)]);
      await closing;
      await sink.done;
    });

    test('terminateWithZeroLengthPacket：ZLP 于排队数据全部写出后提交', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(terminateWithZeroLengthPacket: true);
      sink.setNumTransfers(1);
      sink.add(_bytes(64)); // id 1
      sink.add(_bytes(64)); // queued
      final closing = sink.close();
      fake.script([complete(1, actualLength: 64)]);
      await fake.idle();
      fake.script([complete(2, actualLength: 64)]);
      await fake.idle();
      expect(fake.submissions, hasLength(3), reason: '排队写全部发出 + ZLP');
      expect(
        fake.submissions[2].length,
        0,
        reason: 'ZLP 在排队写之后（buffers §3.4.2——表达位之前全部写完成）',
      );
      fake.script([complete(3, actualLength: 0)]);
      await closing;
      await sink.done;
    });

    test('击杀弃置：cancelAll 后排队数据不再进系统', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.setNumTransfers(1);
      sink.add(_bytes(64)); // id 1
      sink.add(_bytes(64)); // queued
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await outEp.cancelAll();
      await closing;
      expect(fake.submissions, hasLength(1), reason: '排队数据弃置、从未进系统');
      expect(
        () => sink.setNumTransfers(2),
        throwsStateError,
        reason: '击杀死态（done 已报错定格）不得调深度',
      );
      await expectLater(
        sink.close(),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      expect(fake.submissions, hasLength(1), reason: '死 sink 不再提交');
    });

    test('0 值与负值 ArgumentError；冲刷中 / done 定格后 StateError', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      expect(() => sink.setNumTransfers(0), throwsArgumentError);
      expect(() => sink.setNumTransfers(-2), throwsArgumentError);

      sink.add(_bytes(64)); // id 1 in flight
      final closing = sink.close();
      expect(
        () => sink.setNumTransfers(2),
        throwsStateError,
        reason: 'close 已发起（冲刷中）不得调',
      );
      fake.script([complete(1, actualLength: 64)]);
      await closing;
      expect(
        () => sink.setNumTransfers(2),
        throwsStateError,
        reason: 'done 定格后不得调',
      );
    });

    test('击杀后 setter 同步 StateError（done 报错即死——死面形态补全）', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(64)); // id 1 in flight
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await outEp.cancelAll();
      await closing;
      expect(fake.submissions, hasLength(1), reason: '击杀后不再提交');
      expect(
        () => sink.setNumTransfers(2),
        throwsStateError,
        reason: '击杀（done 报错）后管道死',
      );
    });
  });

  group('sink 收尾竞态族（0179——外部深审四缺陷）', () {
    // Construction convention: always kill via outEp.cancelAll() — the
    // synchronous kill precedes in-flight cancellation, matching the
    // production disconnect ordering (deterministic kill-first). An unplug
    // without a watch session takes the transfer-error path where the
    // ZLP's async delivery settles done first — R1 does not reproduce.

    test('R1（#75）：ZLP 在飞窗口管道击杀——done 恰一次终结、零 unhandled', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        // The sink is created inside the zone (its done future belongs to
        // it) so every escaping surface lands in the bag below.
        final sink = outEp.sink(terminateWithZeroLengthPacket: true);
        // Close directly (nothing in flight or batched): _maybeFinishClose
        // submits the ZLP synchronously (id 1 pending, no script step);
        // the escape surface is the ZLP .then's second completion.
        final closingCheck = expectLater(
          sink.close(),
          throwsA(isA<UsbTransferCancelledException>()),
        );
        // Kill-first: pipelineShutdown settles done via _fail before the
        // in-flight cancellation ends the ZLP (its .then finds done set).
        await outEp.cancelAll();
        await closingCheck;
        // The discarded .then result future's unhandled report lands on
        // the microtask chain — pump two event-loop turns before asserting.
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
      }, (e, s) => zoneErrors.add(e));
      expect(
        zoneErrors,
        isEmpty,
        reason:
            '#75：ZLP 二次 complete 的 StateError 不得逃入 unhandled'
            '（现状红 = 袋中恰一个「Future already completed」）',
      );
      expect(fake.submissions, hasLength(1), reason: '仅 ZLP 一条提交');
    });

    test('R2（#76 主面）：sink 死亡中止在飞 addStream——stalled 源不挂死', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      var sourceCancelled = false;
      final controller = StreamController<Uint8List>(
        onCancel: () => sourceCancelled = true,
      );
      final adding = sink.addStream(
        controller.stream,
      ); // source never emits nor closes (stalled)
      // Listeners attach first (errors arrive right after the kill, keeping futures out of unhandled reports).
      final addingCheck = expectLater(
        adding,
        throwsA(isA<UsbTransferCancelledException>()),
        reason:
            'sink 死因传导到在飞 addStream（现状红 = completer 永不结算、'
            '测试超时）',
      );
      final doneCheck = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await Future<void>.delayed(Duration.zero); // let the subscription attach

      await outEp.cancelAll(); // pipeline kill (kill-first)
      await addingCheck;
      await doneCheck;
      expect(sourceCancelled, isTrue, reason: '源订阅已取消');
      // A later close() is not stuck behind "addStream in progress": it returns the already-settled done (same error).
      await expectLater(
        sink.close(),
        throwsA(isA<UsbTransferCancelledException>()),
      );
    });

    test('R3（#76 brick 面）：listen 同步抛复位进行中标记——close 不被永久卡', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      final controller = StreamController<Uint8List>();
      controller.stream.listen(
        (_) {},
      ); // the single-subscription source is already taken
      expect(
        () => sink.addStream(controller.stream),
        throwsStateError,
        reason: '「Stream has already been listened to」同步抛',
      );
      // The synchronous throw must reset the in-progress flag: close()
      // flushes normally (nothing in flight or batched → done completes).
      await sink.close();
      await sink.done;
    });

    test('R4（#49）：冲刷期 addError 同步 StateError、done 结局不受注入改写', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      sink.add(_bytes(64)); // in flight, pending (no script step)
      final closing = sink.close(); // flush window (_active > 0)
      expect(
        () => sink.addError(StateError('injected during flush')),
        throwsStateError,
        reason: '冲刷期注入与 add 同律（现状红 = 无抛、done 结局被注入改写）',
      );

      fake.script([complete(1, actualLength: 64)]);
      await closing; // completes normally after the script step — the injection must not rewrite done's outcome
      await sink.done;
    });

    test('R5（#11）：addError 栈透传——非传输族包装路径 completeError 带注入栈', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      final testStack = StackTrace.current;
      late final Object caught;
      late final StackTrace caughtStack;
      sink.done.then(
        (_) {},
        onError: (Object e, StackTrace s) {
          caught = e;
          caughtStack = s;
        },
      );
      sink.addError(StateError('custom with stack'), testStack);
      await Future<void>.delayed(Duration.zero);

      expect(
        caught,
        isA<UsbOtherException>().having(
          (e) => e.message,
          'message',
          contains('custom with stack'),
        ),
        reason: '非传输族经错误插值重包为 UsbOtherException（既有行为）',
      );
      expect(
        identical(caughtStack, testStack),
        isTrue,
        reason: '注入栈必须透传到 done 错误（现状红 = StackTrace.empty）',
      );
    });

    test('R6（双轴审查加固）：源 onCancel 同步重入 _fail——先定格 done 不二次 complete', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      // onCancel kills the sink synchronously (a reentrancy window into
      // _fail): done must settle exactly once — the reentrant attempt
      // exits through the idempotent early-return (first setter wins, so
      // the kill wins) instead of throwing into the cancelAll chain.
      var reentered = false;
      final controller = StreamController<Uint8List>(
        onCancel: () {
          reentered = true;
          sink.addError(StateError('reentrant kill from onCancel'));
        },
      );
      final addingCheck = expectLater(
        sink.addStream(controller.stream),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      final doneCheck = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await Future<void>.delayed(Duration.zero);

      await outEp
          .cancelAll(); // kill → _fail → source subscription cancelled → onCancel reentry
      await addingCheck;
      await doneCheck;
      expect(reentered, isTrue, reason: '重入路径确经 onCancel 触发');
      await expectLater(
        sink.close(),
        throwsA(isA<UsbTransferCancelledException>()),
      );
    });
  });

  group('端点级原语与管道互操作', () {
    test('stream 与裸 submit 并存：互不干扰完成（混用仅 OUT 侧提示）', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final chunks = <Uint8List>[];
      final sub = inEp.stream(transferSize: 512).listen(chunks.add);
      final bare = inEp.submit(
        512,
      ); // bare submission (subscription refills submitted first — onListen is synchronous)
      // Pinning the derived id order: depth-2 refills first, bare submit
      // last — drift fails visibly instead of hanging on a script step.
      expect(fake.submissions.map((s) => s.transferId), [1, 2, 3]);
      fake.script([
        complete(1, data: [1]),
        complete(2, data: [2]),
        complete(fake.submissions.last.transferId, data: [9]),
      ]);
      await fake.idle();
      expect(chunks, [
        [1],
        [2],
      ]);
      expect((await bare).data, [9]);
      await sub.cancel();
    });
  });
}
