// macOS control-transfer buffer ownership regressions: release at all
// three exits, the "record alive <=> buffer alive" invariant, and the
// keyed attach/detach of the best-effort finalizer. Pure Dart layer (no
// dylib touched — macos_backend.dart top-level bindings are lazily
// evaluated, and the finalizer attach point lives in the real submit
// section, which a direct registerControl call never reaches), so this
// runs in CI on all platforms.
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:dusb/src/backend/macos/iokit_c.dart'
    show kIOReturnSuccess, kIOReturnUnderrun, kIOUSBPipeStalled;
import 'package:dusb/src/backend/macos/macos_backend.dart';
import 'package:dusb/src/backend/macos/macos_device_handle.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  late MacOsBackend backend;
  late MacOsDeviceHandle handle;

  setUp(() {
    backend = MacOsBackend();
    // Fake vector: the FFI wrapper only wraps a dummy address pointer and
    // the test surface never touches the vtable (no system calls at all —
    // this test only exercises the registerControl / dispatch surface and
    // issues no control-plane requests).
    handle = MacOsDeviceHandle.create(
      backend: backend,
      registryId: 0x9001,
      deviceRawAddress: 1,
      props: const {},
      openedExclusive: false,
    );
  });
  tearDown(() => backend.dispose());

  group('三出口释放（记录销灭 ⇔ 缓冲释放——0114 单点不变式）', () {
    test('出口 1 真完成：拷出先于释放、销灭即释放（bytes < length）', () {
      final data = calloc<Uint8>(8);
      data.asTypedList(8).setAll(0, [1, 2, 3, 4, 5, 6, 7, 8]);
      int? gotKr;
      int? gotLen;
      Uint8List? gotData;
      Object? gotError;
      final key = backend.registerControl(handle, data, 8, true, (
        kr,
        lenDone,
        d,
        error,
      ) {
        gotKr = kr;
        gotLen = lenDone;
        gotData = d;
        gotError = error;
      });
      final rec = backend.pendingControlForTesting[key]!;
      expect(rec.released, isFalse, reason: '在飞：记录与缓冲同活');

      backend.dispatchCompletionForTesting(
        kControlRefconBase + key,
        kIOReturnSuccess,
        4,
      );
      expect(
        backend.pendingControlForTesting.containsKey(key),
        isFalse,
        reason: '记录销灭（出对账表）——记录不可达',
      );
      expect(rec.released, isTrue, reason: '缓冲随销灭释放——缓冲不可达');
      expect(gotKr, kIOReturnSuccess);
      expect(gotLen, 4);
      // Copied-out data is correct. The "copy before release" ordering is
      // guaranteed structurally by the dispatch section (inside
      // _dispatchCompletion: copy -> release -> deliver), not verifiable
      // by an assertion — this pins both end states (data correct +
      // released); a dangling read would mean structural breakage.
      expect(gotData, [1, 2, 3, 4]);
      expect(gotError, isNull);
    });

    test('出口 1 真完成方向 / clamp 面：bytes > length 截到边界、OUT 不拷', () {
      // IN over-read clamp: when lenDone exceeds wLength the copy-out is
      // clamped to length (the clamp is the only line of defense keeping
      // asTypedList(n) from reading past the 8-byte allocation).
      final inBuf = calloc<Uint8>(8);
      inBuf.asTypedList(8).setAll(0, [1, 2, 3, 4, 5, 6, 7, 8]);
      Uint8List? inData;
      final inKey = backend.registerControl(
        handle,
        inBuf,
        8,
        true,
        (_, _, d, _) => inData = d,
      );
      final inRec = backend.pendingControlForTesting[inKey]!;
      backend.dispatchCompletionForTesting(
        kControlRefconBase + inKey,
        kIOReturnUnderrun,
        12,
      );
      expect(backend.pendingControlForTesting.containsKey(inKey), isFalse);
      expect(inRec.released, isTrue, reason: 'Underrun 出口：销灭即释放');
      expect(inData, isNotNull, reason: 'Underrun 计成功面（短读非失败）');
      expect(inData!.length, 8, reason: 'IN 超读 clamp：拷出截到 wLength 边界');
      expect(inData, [1, 2, 3, 4, 5, 6, 7, 8], reason: 'clamp 拷出内容正确');

      // OUT: no copy-out surface (onResult's data is always null);
      // destruction still releases.
      final outBuf = calloc<Uint8>(4);
      Uint8List? outData;
      final outKey = backend.registerControl(
        handle,
        outBuf,
        4,
        false,
        (_, _, d, _) => outData = d,
      );
      final outRec = backend.pendingControlForTesting[outKey]!;
      backend.dispatchCompletionForTesting(
        kControlRefconBase + outKey,
        kIOReturnSuccess,
        4,
      );
      expect(outData, isNull);
      expect(backend.pendingControlForTesting.containsKey(outKey), isFalse);
      expect(outRec.released, isTrue, reason: 'OUT 出口：销灭即释放');
    });

    test('出口 2 合成终结：销灭即同步释放、error 异步投递、迟到真回调丢弃', () async {
      // Bystander record (another handle): the false branch of
      // finalizeControl's handle predicate — the batch synthesized
      // completion only sweeps matching records; non-matching ones (and
      // their buffers) must stay alive. Cleaned up at the end.
      final otherHandle = MacOsDeviceHandle.create(
        backend: backend,
        registryId: 0x9002,
        deviceRawAddress: 2,
        props: const {},
        openedExclusive: false,
      );
      final bystanderBuf = calloc<Uint8>(4);
      final bystanderKey = backend.registerControl(
        otherHandle,
        bystanderBuf,
        4,
        false,
        (_, _, _, _) {},
      );
      final bystanderRec = backend.pendingControlForTesting[bystanderKey]!;

      final data = calloc<Uint8>(4);
      var called = false;
      int? gotKr;
      int? gotLen;
      Object? gotError;
      Uint8List? gotData;
      final key = backend.registerControl(handle, data, 4, true, (
        kr,
        lenDone,
        d,
        error,
      ) {
        called = true;
        gotKr = kr;
        gotLen = lenDone;
        gotError = error;
        gotData = d;
      });
      final rec = backend.pendingControlForTesting[key]!;

      backend.finalizeControl(
        (h) => identical(h, handle),
        UsbTransferCancelledException('dusb：测试合成终结'),
      );
      expect(
        backend.pendingControlForTesting.containsKey(key),
        isFalse,
        reason: '记录销灭',
      );
      expect(rec.released, isTrue, reason: '缓冲随销灭同步释放（不等投递）');
      expect(called, isFalse, reason: '契约：不得在原语同步段内回调');
      expect(
        backend.pendingControlForTesting.containsKey(bystanderKey),
        isTrue,
        reason: '判据假分支：非匹配记录存活（选择性扫除不误伤他句柄）',
      );
      expect(bystanderRec.released, isFalse, reason: '记录存活 ⇒ 缓冲存活');

      await pumpEventQueue();
      expect(called, isTrue);
      expect(gotKr, isNull, reason: '合成终结载荷 = (null, 0, null, error)');
      expect(gotLen, 0, reason: '合成终结载荷 lenDone 分量 = 0');
      expect(gotError, isA<UsbTransferCancelledException>());
      expect(gotData, isNull, reason: '合成终结无数据面');

      // A late real callback (the record was already reaped by the
      // synthesized completion) is silently dropped — it must not
      // dereference the freed buffer nor deliver a second time (a real
      // completion payload must not overwrite the settled outcome).
      backend.dispatchCompletionForTesting(
        kControlRefconBase + key,
        kIOReturnSuccess,
        2,
      );
      expect(gotKr, isNull, reason: '迟到真回调被丢弃，真完成载荷未投递');
      expect(gotLen, 0, reason: '迟到真回调未翻面 lenDone（未投递即未改写）');

      // Bystander record cleanup (removeControl destroys and releases).
      backend.removeControl(bystanderKey);
      expect(bystanderRec.released, isTrue);
    });

    test('出口 3 提交失败 removeControl：销灭即释放、迟到真回调丢弃', () {
      final data = calloc<Uint8>(2);
      var called = false;
      final key = backend.registerControl(
        handle,
        data,
        2,
        false,
        (_, _, _, _) => called = true,
      );
      final rec = backend.pendingControlForTesting[key]!;

      backend.removeControl(key);
      expect(
        backend.pendingControlForTesting.containsKey(key),
        isFalse,
        reason: '记录销灭（Future 由提交方 throw 终结，记录不得滞留）',
      );
      expect(rec.released, isTrue, reason: '内核未受理——销灭释放无条件安全');

      backend.dispatchCompletionForTesting(
        kControlRefconBase + key,
        kIOUSBPipeStalled,
        0,
      );
      expect(called, isFalse, reason: '迟到真回调静默丢弃');
    });
  });

  group('弱兜底键控挂载（0119 复装——detach 分离键必须随挂载给出）', () {
    test('挂载置位 → 销灭解除；未挂载记录不置位', () {
      // Did not go through the real submit section (direct
      // registerControl) — no attach.
      final raw = calloc<Uint8>(4);
      final k1 = backend.registerControl(handle, raw, 4, true, (_, _, _, _) {});
      final rec1 = backend.pendingControlForTesting[k1]!;
      expect(rec1.finalizerAttached, isFalse, reason: '挂载点在真提交段');
      backend.removeControl(k1); // destroy + release (no detach surface)
      expect(rec1.released, isTrue);

      // Attached in the real submit section (keyed) -> detached at
      // destruction.
      final buf = calloc<Uint8>(4);
      final k2 = backend.registerControl(handle, buf, 4, true, (_, _, _, _) {});
      backend.attachControlBufferFinalizer(k2);
      final rec2 = backend.pendingControlForTesting[k2]!;
      expect(rec2.finalizerAttached, isTrue, reason: '键控挂载置位');
      // Idempotent: re-attaching is a no-op.
      backend.attachControlBufferFinalizer(k2);

      backend.dispatchCompletionForTesting(
        kControlRefconBase + k2,
        kIOReturnSuccess,
        0,
      );
      expect(rec2.released, isTrue);
      expect(
        rec2.finalizerAttached,
        isFalse,
        reason: '销灭时按分离键解除（防双释放——0114 误用面闭合）',
      );
    });
  });
}
