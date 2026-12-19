// Buffer pool + lease-channel public-surface regression: the UsbBuffer
// state machine (ready/inFlight/dead, bytes stability), pool allocation
// (best-fit reuse, capacity == requested length, cross-endpoint use),
// lease IN (zero-copy delivery view, short-read view resize, streaming
// resubmit, aliasing rules), lease OUT (identical detection, explicit
// length capped at capacity, copy-in path), buffer-misuse completion-side
// simulation, zero-length in both directions, partialData always copied,
// bufferStats, the debug hint family, and the close leak report.
//
// Driven through the public API with the fake backend injected; the fake
// holds a real pool, so view/alias/resize behavior is real. Hint logs are
// asserted through the @visibleForTesting surface (no stderr capture).
import 'dart:ffi';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/buffer_pool.dart';
import 'package:dusb/src/debug_hints.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (USB flash vector: interface 0, bulk IN 0x81 + bulk OUT
/// 0x02, mps 512).
FakeDevice _bulkDevice({int nativeKey = 1}) => fakeDeviceFromVector(
  _vector('golden-usb-flash-datatraveler-3.0'),
  nativeKey: nativeKey,
);

/// Boilerplate: open + claim + endpoint lookup; returns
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

/// Boilerplate: submit + a single-step script (transferId follows
/// submission order under the fake).
Future<UsbTransferInResult> _submitIn(
  FakeUsbBackend fake,
  UsbInEndpoint ep,
  int length,
  UsbBuffer buf,
  FakeStep step,
) {
  final future = ep.submit(length, buffer: buf);
  fake.script([step]);
  return future;
}

/// Forged buffer: a non-pool implementation must be rejected on the
/// completion side, same as a cross-handle buffer.
final class _ForgedBuffer extends UsbBuffer {
  @override
  Uint8List get bytes => throw UnimplementedError();
  @override
  int get capacity => 4096;
  @override
  void resetLength(int length) {}
  @override
  bool get isZeroCopy => false;
  @override
  void release() {}
}

/// The submission that reached the backend (by transferId) — the
/// assertion source for sent content/length.
FakeSubmission _sub(FakeUsbBackend fake, int id) =>
    fake.submissions.singleWhere((s) => s.transferId == id);

/// Grabs the three stats fields as strings (UsbBufferStats has no ==).
(String, String, String) _stats(UsbDeviceHandle h) => (
  '${h.bufferStats.leasedCount}',
  '${h.bufferStats.poolBytes}',
  '${h.bufferStats.freeSlots}',
);

void main() {
  setUp(() {
    resetBackend();
    resetDebugLogs();
  });
  tearDown(resetBackend);

  group('池与状态机（buffers §2/§4）', () {
    test(
      'allocateBuffer 双入口：capacity ≡ 请求长度、bytes 稳定性（0090）、视图初始 = 容量',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());

        final viaHandle = handle.allocateBuffer(1024);
        final viaEndpoint = inEp.allocateBuffer(512);
        expect(viaHandle.capacity, 1024);
        expect(viaHandle.bytes.length, 1024, reason: '初始视图长度 = 容量（§3.3.3）');
        expect(
          identical(viaHandle.bytes, viaHandle.bytes),
          isTrue,
          reason: '同一 ready 态内 bytes 返回同一对象（§2.2，0090）',
        );
        expect(viaEndpoint.capacity, 512);
        expect(
          viaHandle.isZeroCopy,
          isFalse,
          reason: 'fake 能力位缺省 false（testing §2.3.1）',
        );
        await handle.close();
      },
    );

    test('isZeroCopy 取自后端能力位（旋钮 open 前生效——池随 open 装配）', () async {
      final fake = FakeUsbBackend(devices: [_bulkDevice(nativeKey: 3)])
        ..bufferDmaDirect = true;
      debugBackend = fake;
      final handle = await (await listDevices()).single.open();
      expect(handle.allocateBuffer(64).isZeroCopy, isTrue);
      await handle.close();
    });

    test('bufferStats 三字段（§5.2.5）：租出/归还/池字节不回落 + best-fit 复用', () async {
      final (_, handle, _, _, _) = await _open(_bulkDevice());

      expect(_stats(handle), ('0', '0', '0'));

      final a = handle.allocateBuffer(1024);
      expect(_stats(handle), ('1', '1024', '0'));

      a.release();
      expect(_stats(handle), (
        '0',
        '1024',
        '1',
      ), reason: 'release 不释放内存——poolBytes 不回落（§4.3/§5.2，freeSlots 计归还槽位）');

      // Best-fit carve-out: reuses the 1024 slot with capacity == the new
      // requested length (physical slot size difference is unobservable).
      final b = handle.allocateBuffer(256);
      expect(b.capacity, 256);
      expect(_stats(handle), ('1', '1024', '0'), reason: '复用不增池字节');

      // No satisfying slot -> fresh allocation.
      final c = handle.allocateBuffer(2048);
      expect(_stats(handle), ('2', '3072', '0'));
      b.release();
      c.release();
      expect(handle.bufferStats.freeSlots, 2);
      await handle.close();
    });

    test('allocateBuffer 参数域：非正长度同步拒绝；close 后同步 StateError（§8.2）', () async {
      final (_, handle, _, _, _) = await _open(_bulkDevice());
      expect(() => handle.allocateBuffer(0), throwsRangeError);
      expect(() => handle.allocateBuffer(-8), throwsRangeError);
      await handle.close();
      expect(() => handle.allocateBuffer(64), throwsStateError);
      expect(() => handle.bufferStats, throwsStateError);
    });

    test(
      'inFlight 期间 bytes / release / resetLength 同步 StateError；capacity 不抛（§2.3）',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        final future = inEp.submit(1024, buffer: buf);
        expect(() => buf.bytes, throwsStateError);
        expect(() => buf.release(), throwsStateError);
        expect(() => buf.resetLength(512), throwsStateError);
        expect(buf.capacity, 1024, reason: '稳定事实查询不抛（§2.3 只点名 bytes/release）');

        fake.script([
          complete(1, data: [1, 2, 3]),
        ]);
        await future;
        expect(buf.bytes.length, 3, reason: '完成后回 ready，bytes 可访问');
        await handle.close();
      },
    );

    test('dead 态一切成员访问 StateError（§2.4）；池内存至 close 前有效（§1.3）', () async {
      final (_, handle, _, _, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);
      buf.bytes.setAll(0, [9, 9, 9]);
      final staleView = buf.bytes; // stale view alias taken before release
      buf.release();
      expect(() => buf.bytes, throwsStateError);
      expect(() => buf.capacity, throwsStateError);
      expect(() => buf.isZeroCopy, throwsStateError);
      expect(() => buf.resetLength(1), throwsStateError);
      expect(
        () => buf.release(),
        throwsStateError,
        reason: '二次 release 同抛（§2.4 一切成员）',
      );

      // Memory not freed yet: the stale view stays readable and does not
      // crash (it reads old data).
      expect(staleView.sublist(0, 3), [9, 9, 9]);
      await handle.close();
    });

    test('resetLength：仅 ready 合法、越 capacity 拒绝、恢复视图（§2.2/§3.3.4）', () async {
      final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);

      final r = await _submitIn(fake, inEp, 1024, buf, complete(1, data: [1]));
      expect(r.data.length, 1, reason: 'IN 短读重排');

      buf.resetLength(1024);
      expect(buf.bytes.length, 1024);
      expect(
        () => buf.resetLength(1025),
        throwsStateError,
        reason: '越 capacity（§2.2：n ≤ capacity）',
      );
      expect(() => buf.resetLength(-1), throwsStateError);

      // Mixed-direction reuse: restore the view, write a frame, then send
      // a prefix with an explicit length.
      final frame = Uint8List.fromList(List.filled(300, 7));
      buf.bytes.setAll(0, frame);
      final sent = outEp.submit(buf.bytes, buffer: buf, length: 300);
      fake.script([complete(2, actualLength: 300)]);
      expect(await sent, 300);
      final sub = _sub(fake, 2);
      expect(sub.length, 300);
      expect(sub.buffer.asTypedList(300), frame);
      expect(debugHintLog, isEmpty, reason: 'length ≤ 视图长度——无陈旧尾提示');
      await handle.close();
    });

    test('缓冲跨端点（§4.2）：句柄正主入口分配、任一端点可用', () async {
      final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      buf.bytes.setAll(0, List.filled(512, 3));

      final sent = outEp.submit(buf.bytes, buffer: buf);
      fake.script([complete(1, actualLength: 512)]);
      await sent;

      final r = await _submitIn(
        fake,
        inEp,
        512,
        buf,
        complete(2, data: [5, 5, 5, 5]),
      );
      expect(r.data, [5, 5, 5, 5]);
      await handle.close();
    });
  });

  group('租约 IN（buffers §3.2）', () {
    test('零拷贝交付：r.data 即 buf.bytes（identical）、短读重排、流式重提交零分配', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);

      final r1 = await _submitIn(
        fake,
        inEp,
        1024,
        buf,
        complete(1, data: [1, 2, 3, 4]),
      );
      expect(r1.actualLength, 4);
      expect(
        identical(r1.data, buf.bytes),
        isTrue,
        reason: '租约通道 IN 零拷贝——视图即交付物（§3.2）',
      );
      expect(r1.data, [1, 2, 3, 4]);

      // Streaming: resubmit with capacity, not the resized view length
      // (a short-packet view length is not an mps multiple and would be
      // rejected).
      final r2 = await _submitIn(fake, inEp, 1024, buf, complete(2, data: [9]));
      expect(r2.actualLength, 1);
      expect(identical(r2.data, buf.bytes), isTrue);
      expect(
        fake.submissions.where((s) => s.isIn).length,
        2,
        reason: '同一缓冲循环使用（零分配零拷贝）',
      );
      await handle.close();
    });

    test('别名规则（§3.2.2/§5.3 风险 1）：旧视图越过重提交读到新数据、不崩溃；保存仪式 fromList', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);

      final r1 = await _submitIn(
        fake,
        inEp,
        512,
        buf,
        complete(1, data: [1, 2, 3]),
      );
      final snapshot = Uint8List.fromList(r1.data); // the keep-ritual copy
      final staleAlias = r1.data;

      final r2 = await _submitIn(
        fake,
        inEp,
        512,
        buf,
        complete(2, data: [7, 7, 7, 7, 7, 7, 7]),
      );
      // Same backing memory: the stale alias (still length 3) reads the
      // new data within its length; the memory stays valid, no crash.
      expect(staleAlias, [7, 7, 7]);
      expect(r2.data, [7, 7, 7, 7, 7, 7, 7]);
      // The snapshot is unaffected by later submissions.
      expect(snapshot, [1, 2, 3]);
      await handle.close();
    });

    test('release 后槽位复用：旧视图读到新租户数据（§4.3/§5.3 风险 1）', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
      final bufA = handle.allocateBuffer(512);
      final aliasA = bufA.bytes;
      final r1 = await _submitIn(fake, inEp, 512, bufA, complete(1, data: [1]));
      expect(r1.data, [1]);
      bufA.release();

      final bufB = handle.allocateBuffer(512); // best-fit reuses the slot
      final r2 = await _submitIn(
        fake,
        inEp,
        512,
        bufB,
        complete(2, data: [8, 8]),
      );
      expect(aliasA.sublist(0, 2), [8, 8], reason: '旧视图读到新租户数据（不崩溃）');
      expect(r2.data, [8, 8]);
      bufB.release();
      await handle.close();
    });

    test('IN 完成零字节：视图重排为 0、缓冲回 ready', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      final r = await _submitIn(
        fake,
        inEp,
        512,
        buf,
        complete(1),
      ); // zero-length success
      expect(r.actualLength, 0);
      expect(buf.bytes.length, 0);
      await handle.close();
    });

    test('容量不足：length > capacity 以 InvalidTransfer 终结、缓冲状态不变（§2.6）', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      await expectLater(
        inEp.submit(1024, buffer: buf),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      expect(inEp.pending, 0, reason: '模拟完成不占位（§7.4）');
      expect(buf.bytes.length, 512, reason: '缓冲仍 ready、状态不变');
      await handle.close();
    });

    test('失败路径：partialData 恒拷贝（§1.2）、视图不重排、缓冲回 ready', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);

      final future = inEp.submit(1024, buffer: buf);
      fake.script([
        failWith(1, BackendTransferError.stall, partialData: [4, 5, 6]),
      ]);
      late final UsbStallException err;
      try {
        await future;
        fail('expected stall failure');
      } on UsbStallException catch (e) {
        err = e;
      }
      final partial = err.partialData!;
      expect(partial, [4, 5, 6]);
      expect(buf.bytes.length, 1024, reason: '失败不重排视图');

      // Always copied: the exception carries an owned copy, so
      // partialData is unchanged after a resubmit overwrites pool memory.
      final r2 = await _submitIn(
        fake,
        inEp,
        1024,
        buf,
        complete(2, data: [9, 9, 9, 9]),
      );
      expect(partial, [4, 5, 6]);
      expect(r2.data, [9, 9, 9, 9]);
      await handle.close();
    });
  });

  group('租约 OUT（buffers §3.3）', () {
    test('identical 缺省：零拷贝、发出整个视图（帧 + 未写满的陈旧尾——§3.3.1 防线即显式 length）', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      final frame = Uint8List.fromList(List.filled(200, 0xAB));
      buf.bytes.setAll(
        0,
        frame,
      ); // only the first 200 written; view is still full-capacity 512

      final sent = outEp.submit(buf.bytes, buffer: buf);
      fake.script([complete(1, actualLength: 512)]);
      expect(await sent, 512);
      final sub = _sub(fake, 1);
      expect(sub.length, 512, reason: '缺省发出长度 = 当前视图长度（§3.3.1——勿按写入量猜）');
      expect(sub.buffer.asTypedList(200), frame, reason: '前缀即写入帧');
      expect(debugHintLog, isEmpty, reason: 'identical 路径不打拷入提示');
      await handle.close();
    });

    test('identical + 显式 length：发出前缀；上限 = capacity（0083）', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);
      buf.bytes.setAll(0, List.filled(1024, 0xCD));

      final sent = outEp.submit(buf.bytes, buffer: buf, length: 300);
      fake.script([complete(1, actualLength: 300)]);
      expect(await sent, 300);
      final sub = _sub(fake, 1);
      expect(sub.length, 300);
      expect(
        sub.buffer.asTypedList(300),
        Uint8List.fromList(List.filled(300, 0xCD)),
      );

      // Over the limit: the cap is capacity, not the view length.
      await expectLater(
        outEp.submit(buf.bytes, buffer: buf, length: 1025),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await handle.close();
    });

    test('identical + 显式 length == capacity 恰边界（测试审查批）', () async {
      // The == point between 300 (< capacity) and 1025 (> capacity,
      // rejected): exactly this value flips when a boundary comparison
      // slips between < and <=. The IN side already covers == capacity
      // (the streaming resubmit); this pins the OUT side.
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);
      buf.bytes.setAll(0, List.filled(1024, 0xEE));

      final sent = outEp.submit(buf.bytes, buffer: buf, length: 1024);
      fake.script([complete(1, actualLength: 1024)]);
      expect(await sent, 1024);
      expect(_sub(fake, 1).length, 1024);
      await handle.close();
    });

    test('ABANDONED 收尸：不 await 传输 Future、剧本完成后缓冲必回 ready'
        '（buffers §2.5/§5.4.1——测试审查批）', () async {
      // Mechanism clause: with no listener attached after submit (the
      // ABANDONED shape), the completion callback alone must advance the
      // buffer state — preventing pool slots from being stuck inFlight.
      // Every earlier lease case awaited the Future before checking state.
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);

      // ABANDONED shape: no await, no then/catch — the completion
      // callback is the sole driver of the buffer state transition.
      // ignore: unawaited_futures
      inEp.submit(512, buffer: buf);
      fake.script([
        complete(1, data: [1, 2, 3]),
      ]);
      await fake.idle();
      // After the callback: the buffer is back to ready (readable,
      // releasable) and not stuck inFlight.
      expect(buf.bytes, isNotNull, reason: 'ready 态 bytes 可读');
      expect(() => buf.release(), returnsNormally, reason: 'ready 态可归还');
      expect(handle.bufferStats.leasedCount, 0, reason: '收尸完成——不滞留在飞');
      await handle.close();
    });

    test(
      'identical 显式 length 越当前视图长度（≤ capacity）：发出 + 陈旧尾一次性提示（0083）',
      () async {
        final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        // The IN short read resizes the view down to 3.
        final r = await _submitIn(
          fake,
          inEp,
          1024,
          buf,
          complete(1, data: [1, 2, 3]),
        );
        expect(r.data.length, 3);

        final sent = outEp.submit(buf.bytes, buffer: buf, length: 512);
        fake.script([complete(2, actualLength: 512)]);
        expect(await sent, 512, reason: '≤ capacity 即合法（0083）——视图外字节为陈旧数据');
        expect(debugHintLog, ['stale-tail'], reason: '一次性提示已触发');

        // A second submission of the same shape does not hint again
        // (one-shot).
        final again = outEp.submit(buf.bytes, buffer: buf, length: 512);
        fake.script([complete(3, actualLength: 512)]);
        await again;
        expect(debugHintLog, ['stale-tail']);
        await handle.close();
      },
    );

    test('非 identical：拷入路径（发出长度 = data.length）+ 一次性降级提示', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      final data = Uint8List.fromList(List.filled(100, 0x5A));

      final sent = outEp.submit(data, buffer: buf);
      fake.script([complete(1, actualLength: 100)]);
      expect(await sent, 100);
      final sub = _sub(fake, 1);
      expect(sub.length, 100);
      expect(sub.buffer.asTypedList(100), data, reason: 'data 已拷入池内存');
      expect(debugHintLog, ['non-identical-copy']);

      final data2 = Uint8List.fromList(List.filled(50, 1));
      final sent2 = outEp.submit(data2, buffer: buf);
      fake.script([complete(2, actualLength: 50)]);
      await sent2;
      expect(debugHintLog, ['non-identical-copy'], reason: '一次性——不重复提示');
      await handle.close();
    });

    test('非 identical + 显式 length：发 data 前缀；越 data.length 拒绝', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      final data = Uint8List.fromList(List.filled(400, 0x77));

      final sent = outEp.submit(data, buffer: buf, length: 250);
      fake.script([complete(1, actualLength: 250)]);
      expect(await sent, 250);
      final sub = _sub(fake, 1);
      expect(sub.length, 250);
      expect(sub.buffer.asTypedList(250), data.sublist(0, 250));

      await expectLater(
        outEp.submit(data, buffer: buf, length: 401),
        throwsA(isA<UsbInvalidTransferException>()),
        reason: '拷入路径上限 = data.length（§3.3.1）',
      );
      await handle.close();
    });

    test('非 identical 容量不足：data.length > capacity 拒绝（§2.6）', () async {
      final (_, handle, _, _, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(256);
      await expectLater(
        outEp.submit(Uint8List(300), buffer: buf),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      expect(buf.bytes.length, 256, reason: '缓冲状态不变');
      await handle.close();
    });

    test('拷贝时点（§3.1.4）：提交返回后修改 data 不影响本传输（默认 + 拷入两路同规）', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

      // Default channel.
      final data1 = Uint8List.fromList(List.filled(64, 1));
      final f1 = outEp.submit(data1);
      data1.fillRange(0, 64, 9); // mutated after submit
      // Copy-in path.
      final buf = handle.allocateBuffer(128);
      final data2 = Uint8List.fromList(List.filled(64, 2));
      final f2 = outEp.submit(data2, buffer: buf);
      data2.fillRange(0, 64, 9);

      expect(
        _sub(fake, 1).buffer.asTypedList(64),
        Uint8List.fromList(List.filled(64, 1)),
      );
      expect(
        _sub(fake, 2).buffer.asTypedList(64),
        Uint8List.fromList(List.filled(64, 2)),
      );
      fake.script([
        complete(1, actualLength: 64),
        complete(2, actualLength: 64),
      ]);
      await f1;
      await f2;
      await handle.close();
    });

    test('零长两方向（§3.3.2）：length: 0 / 空视图 identical 均拒绝', () async {
      final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);

      await expectLater(
        outEp.submit(Uint8List(1), buffer: buf, length: 0),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      // IN completes with zero bytes -> view length 0 -> an identical
      // default submission would be a zero-length send.
      final r = await _submitIn(fake, inEp, 512, buf, complete(1));
      expect(r.actualLength, 0);
      await expectLater(
        outEp.submit(buf.bytes, buffer: buf),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await handle.close();
    });
  });

  group('缓冲误用完成侧模拟（buffers §2.6）', () {
    test('在飞缓冲重提交：InvalidTransfer、原传输不受波及', () async {
      final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);

      final future = inEp.submit(1024, buffer: buf);
      await expectLater(
        // While in flight, buf.bytes belongs to the library, not the
        // user — so trigger the misuse check via the copy-in path with
        // independent data (the isReady check runs before the copy and
        // never touches the slot).
        outEp.submit(Uint8List.fromList([1]), buffer: buf),
        throwsA(isA<UsbInvalidTransferException>()),
        reason: '同缓冲跨端点的在飞重提交同拒（§2.6 在飞型）',
      );
      fake.script([
        complete(1, data: [6]),
      ]);
      expect((await future).data, [6], reason: '原传输照常交付');
      await handle.close();
    });

    test('死缓冲提交：InvalidTransfer（§2.6 死型）', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      buf.release();
      await expectLater(
        inEp.submit(512, buffer: buf),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await handle.close();
    });

    test('跨句柄缓冲：InvalidTransfer（§2.6 跨句柄型 / §4.2）', () async {
      final fake = FakeUsbBackend(
        devices: [_bulkDevice(nativeKey: 1), _bulkDevice(nativeKey: 2)],
      );
      debugBackend = fake;
      final devices = await listDevices();
      final handleA = await devices[0].open();
      final handleB = await devices[1].open();
      final ifaceB = await handleB.claimInterface(0);
      final inEpB = ifaceB.endpoint(0x81) as UsbInEndpoint;

      final foreign = handleA.allocateBuffer(512);
      await expectLater(
        inEpB.submit(512, buffer: foreign),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      expect(foreign.bytes.length, 512, reason: 'A 句柄的缓冲状态不变');
      await handleA.close();
      await handleB.close();
    });

    test('伪造缓冲对象（非池内实现）：按跨句柄同款拒绝', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());
      await expectLater(
        inEp.submit(512, buffer: _ForgedBuffer()),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await handle.close();
    });

    test('参数误用型模拟完成的同步一次性提示（0068 C6）', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);

      await expectLater(
        inEp.submit(1024, buffer: buf),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      expect(debugHintLog, ['invalid-transfer-param']);
      // One-shot: a later misuse (zero-length IN) adds no further hint.
      await expectLater(
        inEp.submit(0),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      expect(debugHintLog, ['invalid-transfer-param']);
      await handle.close();
    });
  });

  group('close / release 收尾（§8.1/§8.2 处置顺序 / §5.2）', () {
    test('在飞租约传输先终结（Cancelled）、随后池回收——缓冲冻结', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);

      final future = inEp.submit(512, buffer: buf);
      final settled = <String>[];
      future.then((_) => settled.add('ok'), onError: (_) => settled.add('err'));
      await handle.close();
      expect(settled, [
        'err',
      ], reason: 'close Future 完成时在飞已先行终结（第 1 步先于第 2 步池回收）');
      await expectLater(future, throwsA(isA<UsbTransferCancelledException>()));
      // The pool was reclaimed by close: buffer member access now throws
      // a synchronous StateError.
      expect(() => buf.bytes, throwsStateError);
    });

    test('Debug 泄漏报告：未归还数量 + 总容量（§5.2.4/0016）', () async {
      final (_, handle, _, _, _) = await _open(_bulkDevice());
      handle.allocateBuffer(512); // never released
      handle.allocateBuffer(256).release(); // released ones are not counted

      expect(debugCloseLeakReports, isEmpty);
      await handle.close();
      expect(debugCloseLeakReports, [
        'close-leak:1:512',
      ], reason: '1 个未归还、总容量 512 字节');
    });

    test('全部归还的 close：无泄漏报告', () async {
      final (_, handle, _, _, _) = await _open(_bulkDevice());
      handle.allocateBuffer(512).release();
      await handle.close();
      expect(debugCloseLeakReports, isEmpty);
    });

    test('接口 release：在飞租约以 Cancelled 终结、缓冲回 ready、池不回收（§4.1）', () async {
      final (_, handle, iface, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);

      final future = inEp.submit(512, buffer: buf);
      // Attach the assertion first (an error completing before the
      // listener is an unhandled async error — inherent to Dart).
      final check = expectLater(
        future,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await iface.release();
      await check;
      expect(buf.bytes.length, 512, reason: '收尸完成——缓冲回 ready（§2.5）');
      // The pool lives with the handle: allocation via the handle still
      // works after the interface is gone.
      expect(handle.allocateBuffer(64).capacity, 64);
      await handle.close();
    });
  });

  group('池槽位分配器注入（24 号票——Linux mmap DMA 区的库核心半边）', () {
    // Directly constructed pool (the backend injection side goes through
    // LinuxDeviceHandle and is covered by hardware runs; here we pin the
    // BufferPool contract: factory consumption, dispose lifecycle,
    // best-fit reuse applying to factory slots, and an unchanged default
    // calloc path).
    test('注入工厂：首租走工厂、reclaim 逐槽 dispose、best-fit 复用不再走工厂', () {
      var allocated = <int>[];
      var disposed = <int>[];
      final pool = BufferPool(
        zeroCopy: true,
        slotFactory: (length) {
          allocated.add(length);
          final p = calloc<Uint8>(length);
          return PoolSlot(
            p,
            length,
            dispose: () {
              disposed.add(length);
              calloc.free(p);
            },
          );
        },
      );
      final a = pool.allocate(100);
      final b = pool.allocate(50);
      expect(allocated, [100, 50], reason: '首租各走一次工厂（§4.5）');
      a.release();
      final c = pool.allocate(80);
      expect(allocated, [100, 50], reason: 'best-fit 复用 100 槽截短出租，不再分配（§4.6）');
      expect(c.capacity, 80);
      expect(pool.stats.poolBytes, 150, reason: '复用不增殖池字节（§5.2.5 口径 = 请求长度合计）');
      b.release();
      c.release();
      pool.reclaim();
      expect(
        disposed,
        [100, 50],
        reason: 'reclaim 对全部物理槽位逐个 dispose（§5.2.2）——次序 = 首租分配序（_slots），与归还序无关',
      );
    });

    test('注入工厂抛异常：allocate 同步外抛、池不留半开槽位', () {
      final pool = BufferPool(
        zeroCopy: true,
        slotFactory: (length) => throw UsbUnknownException('mmap ENOMEM'),
      );
      expect(
        () => pool.allocate(64),
        throwsA(isA<UsbUnknownException>()),
        reason: '后端 mmap 失败照实外抛——不静默降级 malloc（buffers §6.2 语义诚实）',
      );
      expect(pool.stats.poolBytes, 0, reason: '失败不留半开槽位');
      expect(pool.stats.freeSlots, 0);
    });

    test('缺省路径（null 工厂）= calloc 槽位，行为与 14 号票面不变', () {
      final pool = BufferPool(zeroCopy: false);
      final a = pool.allocate(64);
      expect(a.capacity, 64);
      a.release();
      final b = pool.allocate(64);
      b.release();
      pool.reclaim(); // passes as long as the calloc.free path does not throw
      expect(pool.closed, isTrue);
    });
  });

  group('默认通道 staging 池化（0168——内部借槽）', () {
    // Guard surface: slot return on all three completion paths (freeSlots
    // recovering), convenience read/write results being owned copies
    // rather than pool aliases, and ENOMEM fallback injection. The fake's
    // pool uses calloc slots; behavioral equivalence is carried by the
    // existing suite staying green (pooling must not change default-channel
    // transfer semantics) — this group pins the pooling-specific
    // lifecycle and stats semantics.
    test('便捷 read：完成路径归还 + owned 副本非池别名 + stats 口径', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.read(512);
      // In flight: the internal slot is borrowed (freeSlots 0) but not
      // counted in leasedCount — stats count only user leases, so
      // internal slots never pollute leak accounting.
      expect(handle.bufferStats.leasedCount, 0, reason: '内部借槽不进 _leased');
      expect(handle.bufferStats.freeSlots, 0);
      expect(handle.bufferStats.poolBytes, 512, reason: '内部槽照常计入池字节');

      fake.script([
        complete(1, data: [1, 2, 3, 4]),
      ]);
      final data = await future;
      expect(data, [1, 2, 3, 4]);
      // Returned on completion (after settle and the copy-out): the slot
      // goes back to the free-list; poolBytes not dropping is the pool's
      // standing semantics.
      expect(handle.bufferStats.freeSlots, 1, reason: '完成路径归还');
      expect(handle.bufferStats.poolBytes, 512);

      // Owned copy, not a pool alias: rewriting the staging memory the
      // backend received (= pool slot memory) leaves the delivered data
      // unchanged — the "owned copy, exactly once" deliverable is a copy,
      // not a view.
      final sub = _sub(fake, 1);
      sub.buffer.asTypedList(4).setAll(0, [9, 9, 9, 9]);
      expect(data, [1, 2, 3, 4]);
      await handle.close();
    });

    test('便捷 write：内部借槽 + 拷入时点 = 提交同步段（§3.1.4 不变）', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
      final payload = Uint8List.fromList(List.filled(512, 0xAB));

      final future = outEp.write(payload);
      // Copy-timing contract: mutating the source after submit returns
      // must not affect the staging the backend received.
      payload.setAll(0, List.filled(512, 0xFF));
      final sub = _sub(fake, 1);
      expect(sub.buffer.asTypedList(sub.length), List.filled(512, 0xAB));

      fake.script([complete(1, actualLength: 512)]);
      expect(await future, 512);
      expect(handle.bufferStats.freeSlots, 1, reason: '完成路径归还（OUT 同 IN）');
      await handle.close();
    });

    test('超时路径：槽随 settle 归还（不提前——内核完成前缓冲仍被持有）', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.read(512, timeout: const Duration(milliseconds: 30));
      expect(handle.bufferStats.freeSlots, 0, reason: '在飞不归还');
      await expectLater(future, throwsA(isA<UsbTimeoutException>()));
      expect(
        handle.bufferStats.freeSlots,
        1,
        reason: '超时终结（cancelled 完成）与完成同经 settle——归还单点',
      );
      await handle.close();
    });

    test('cancelAll 路径：槽随 settle 归还', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.read(512); // no scripted step -> waits for cancel
      final cancelling = inEp.cancelAll();
      await expectLater(future, throwsA(isA<UsbTransferCancelledException>()));
      await cancelling;
      expect(handle.bufferStats.freeSlots, 1, reason: '取消路径同经 settle');
      await handle.close();
    });

    test('ZLP：1 字节哑缓冲维持裸 calloc（零长不入池——0168 落码裁量）', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

      final future = outEp.submitZlp();
      fake.script([complete(1, actualLength: 0)]);
      await future;
      expect(handle.bufferStats.poolBytes, 0, reason: 'ZLP 不借槽、不增殖池');
      await handle.close();
    });

    test('内部槽与用户租约共享 free-list：best-fit 复用（§4.6）', () async {
      final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.read(512);
      fake.script([
        complete(1, data: [1, 2, 3, 4]),
      ]);
      await future;
      expect(handle.bufferStats.freeSlots, 1);

      // A returned internal slot can be reused by a user lease (physical
      // slot difference is unobservable) — no fresh allocation
      // (poolBytes unchanged).
      final lease = handle.allocateBuffer(256);
      expect(lease.capacity, 256);
      expect(handle.bufferStats.poolBytes, 512, reason: '复用内部槽归还的槽位');
      expect(handle.bufferStats.freeSlots, 0);
      lease.release();
      await handle.close();
    });

    test('ENOMEM 回退注入：槽工厂抛 → 便捷层照常工作、用户租约照实外抛', () async {
      final fake = FakeUsbBackend(devices: [_bulkDevice(nativeKey: 7)])
        ..slotFactoryOverride = (length) =>
            throw UsbUnknownException('mmap ENOMEM');
      debugBackend = fake;
      final handle = await (await listDevices()).single.open();

      // User-lease semantics unchanged: a first-rent factory failure
      // propagates verbatim — no silent fallback.
      expect(
        () => handle.allocateBuffer(64),
        throwsA(isA<UsbUnknownException>()),
      );

      // Internal borrowing falls back to calloc: the convenience layer
      // keeps completing transfers — a performance feature must not add
      // new failure paths (nusb's Endpoint::allocate swallowing mmap Err
      // is the same shape).
      final iface = await handle.claimInterface(0);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;
      final future = inEp.read(512);
      fake.script([
        complete(1, data: [5, 6, 7, 8]),
      ]);
      expect(await future, [5, 6, 7, 8]);
      expect(handle.bufferStats.poolBytes, 512, reason: '回退槽照常进池');
      expect(handle.bufferStats.freeSlots, 1);
      await handle.close();
    });

    test('borrowStaging 单元：ENOMEM 回退不外抛、回退槽 reclaim 统一 dispose', () {
      final pool = BufferPool(
        zeroCopy: true,
        slotFactory: (length) => throw UsbUnknownException('mmap ENOMEM'),
      );
      final slot = pool.borrowStaging(64);
      expect(slot.pointer, isNotNull, reason: 'calloc 回退——分配成功');
      expect(pool.stats.poolBytes, 64);
      expect(pool.stats.leasedCount, 0, reason: '内部槽不计数（口径同上）');
      slot.returnToPool();
      expect(pool.stats.freeSlots, 1);
      // The fallback slot is reused once, returned, and disposed by
      // reclaim (passes as long as calloc.free does not throw).
      final again = pool.borrowStaging(32);
      again.returnToPool();
      pool.reclaim();
      expect(pool.closed, isTrue);
    });
  });
}
