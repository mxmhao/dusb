// Fake backend self-test: behavioral regression at the contract layer
// (lib/src/backend.dart).
//
// This file covers the fake's own readiness; semantic regressions of the
// library core (registry, FIFO reorder, exclusivity, stream/sink teardown)
// live in their own suites.
//
// Timing assertion convention: a completion callback must never arrive in
// submit's synchronous section; equal-delay deliveries arrive in script
// order (FIFO); errors surface from the completion side. Waits use
// Completers precisely — no sleeps.
import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:dusb/src/transfer.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

/// Shared helper: IN submission + completion-order recording (for the
/// FIFO / out-of-order / delay cases).
void submitTracked(FakeInterfaceHandle iface, List<int> order, int id) {
  iface.submitIn(
    transferId: id,
    endpointAddress: 0x81,
    endpointType: UsbEndpointType.bulk,
    buffer: calloc<Uint8>(64),
    length: 64,
    onCompleted: (c) => order.add(c.transferId),
  );
}

/// Shared helper: IN submission + a completion Completer (for
/// teardown-shape cases).
Completer<BackendTransferCompletion> submitInto(
  FakeInterfaceHandle iface,
  int id, {
  int length = 64,
}) {
  final got = Completer<BackendTransferCompletion>();
  iface.submitIn(
    transferId: id,
    endpointAddress: 0x81,
    endpointType: UsbEndpointType.bulk,
    buffer: calloc<Uint8>(length),
    length: length,
    onCompleted: got.complete,
  );
  return got;
}

void main() {
  group('剧本 DSL：投递时序（testing §2.2.3 / §3.2）', () {
    late FakeUsbBackend fake;
    late FakeInterfaceHandle iface;

    setUp(() async {
      fake = FakeUsbBackend(devices: [demoAnchor()]);
      final handle = await fake.openDevice(fake.devices.single.info.id);
      iface = await handle.claimInterface(0) as FakeInterfaceHandle;
    });

    tearDown(() {
      // Leftover script steps mean an orchestration error (the target was
      // never submitted or a cancel swallowed the step) — surfaced here.
      fake.checkDrained();
    });

    Pointer<Uint8> alloc(int n) => calloc<Uint8>(n);

    test('完成异步到达：submit 同步段内无投递，事件循环轮次后到达', () async {
      final buf = alloc(64);
      final got = Completer<BackendTransferCompletion>();
      iface.submitIn(
        transferId: 1,
        endpointAddress: 0x81,
        endpointType: UsbEndpointType.bulk,
        buffer: buf,
        length: 64,
        onCompleted: got.complete,
      );
      // Synchronous section: nothing delivered yet (contract: the backend
      // must not call back inside submit).
      expect(got.isCompleted, isFalse);
      fake.script([
        complete(1, data: [0xaa, 0xbb]),
      ]);
      final done = await got.future;
      expect(done, isA<BackendTransferSucceeded>());
      done as BackendTransferSucceeded;
      expect(done.actualLength, 2);
      expect(buf.asTypedList(64).take(2), [0xaa, 0xbb]);
    });

    test('FIFO：等时延按剧本序（= 提交序）投递', () async {
      final order = <int>[];
      submitTracked(iface, order, 1);
      submitTracked(iface, order, 2);
      submitTracked(iface, order, 3);
      fake.script([complete(1), complete(2), complete(3)]);
      await fake.idle();
      expect(order, [1, 2, 3]);
    });

    test('乱序完成：剧本序异于提交序，按剧本序投递（§3.3 保序重排回归的注入面）', () async {
      final order = <int>[];
      submitTracked(iface, order, 1);
      submitTracked(iface, order, 2);
      submitTracked(iface, order, 3);
      fake.script([complete(3), complete(1), complete(2)]);
      await fake.idle();
      expect(order, [3, 1, 2]);
    });

    test('每步延迟：时延定序，与剧本序无关', () async {
      final order = <int>[];
      submitTracked(iface, order, 1);
      submitTracked(iface, order, 2);
      fake.script([
        complete(1, delay: const Duration(milliseconds: 40)),
        complete(2, delay: const Duration(milliseconds: 1)),
      ]);
      await fake.idle();
      expect(order, [2, 1]);
    });

    test('failWith：错误类别与平台码从完成侧出（§3.1.3 载体）', () async {
      final got = Completer<BackendTransferCompletion>();
      iface.submitIn(
        transferId: 7,
        endpointAddress: 0x81,
        endpointType: UsbEndpointType.bulk,
        buffer: alloc(64),
        length: 64,
        onCompleted: got.complete,
      );
      fake.script([
        failWith(7, BackendTransferError.stall, platformCode: 0x20),
      ]);
      final done = await got.future;
      expect(done, isA<BackendTransferFailed>());
      done as BackendTransferFailed;
      expect(done.error, BackendTransferError.stall);
      expect(done.platformCode, 0x20);
    });

    test('partialData：失败步写部分字节并携带 partialLength（§3.3 剧本步语义）', () async {
      final buf = alloc(64);
      final got = Completer<BackendTransferCompletion>();
      iface.submitIn(
        transferId: 9,
        endpointAddress: 0x81,
        endpointType: UsbEndpointType.bulk,
        buffer: buf,
        length: 64,
        onCompleted: got.complete,
      );
      fake.script([
        failWith(
          9,
          BackendTransferError.disconnected,
          partialData: [1, 2, 3, 4, 5],
        ),
      ]);
      final done = await got.future;
      done as BackendTransferFailed;
      expect(done.partialLength, 5);
      expect(buf.asTypedList(64).take(5), [1, 2, 3, 4, 5]);
    });

    test('提交失败路径（§3.1.5）：ENOMEM 以 other 异步终结，submit 不同步抛', () async {
      final got = Completer<BackendTransferCompletion>();
      expect(() {
        iface.submitIn(
          transferId: 11,
          endpointAddress: 0x81,
          endpointType: UsbEndpointType.bulk,
          buffer: calloc<Uint8>(64),
          length: 64,
          onCompleted: got.complete,
        );
      }, returnsNormally);
      fake.script([failWith(11, BackendTransferError.other)]);
      final done = await got.future;
      expect((done as BackendTransferFailed).error, BackendTransferError.other);
    });

    test('OUT 传输：actualLength 可编排；length = 0 即 ZLP 正常终结', () async {
      final out = Completer<BackendTransferCompletion>();
      iface.submitOut(
        transferId: 21,
        endpointAddress: 0x02,
        endpointType: UsbEndpointType.bulk,
        buffer: calloc<Uint8>(4),
        length: 4,
        onCompleted: out.complete,
      );
      final zlp = Completer<BackendTransferCompletion>();
      iface.submitOut(
        transferId: 22,
        endpointAddress: 0x02,
        endpointType: UsbEndpointType.bulk,
        buffer: calloc<Uint8>(0),
        length: 0,
        onCompleted: zlp.complete,
      );
      fake.script([complete(21, actualLength: 4), complete(22)]);
      final outDone = await out.future as BackendTransferSucceeded;
      final zlpDone = await zlp.future as BackendTransferSucceeded;
      expect(outDone.actualLength, 4);
      expect(zlpDone.actualLength, 0);
    });

    test('短读：actualLength = 字节数 < 请求长度', () async {
      final got = Completer<BackendTransferCompletion>();
      iface.submitIn(
        transferId: 31,
        endpointAddress: 0x81,
        endpointType: UsbEndpointType.bulk,
        buffer: calloc<Uint8>(64),
        length: 64,
        onCompleted: got.complete,
      );
      fake.script([
        complete(31, data: [9, 9, 9]),
      ]);
      expect((await got.future as BackendTransferSucceeded).actualLength, 3);
    });

    test('checkDrained：剧本步未被提交消耗时报编排错误', () {
      fake.script([complete(999)]);
      expect(fake.checkDrained, throwsStateError);
      fake.cancelScript(); // clears the queue so tearDown can pass
    });

    test('autoComplete：无剧本步指向的提交自动成功', () async {
      final auto = FakeUsbBackend(
        devices: [demoAnchor()],
        autoComplete: true,
        autoCompleteData: (n) => Uint8List.fromList(List.filled(n, 0x7e)),
      );
      final iface2 =
          await (await auto.openDevice(
                auto.devices.single.info.id,
              )).claimInterface(0)
              as FakeInterfaceHandle;
      final buf = calloc<Uint8>(16);
      final got = Completer<BackendTransferCompletion>();
      iface2.submitIn(
        transferId: 1,
        endpointAddress: 0x81,
        endpointType: UsbEndpointType.bulk,
        buffer: buf,
        length: 16,
        onCompleted: got.complete,
      );
      expect(got.isCompleted, isFalse, reason: 'autoComplete 亦不得同步投递');
      final done = await got.future as BackendTransferSucceeded;
      expect(done.actualLength, 16);
      expect(buf.asTypedList(16), List.filled(16, 0x7e));
    });
  });

  group('枚举与 hotplug 注入（§3.1.1 / §3.1.2）', () {
    test('listDevices 快照随 plug/unplug 变化；权限拒绝路径抛 PermissionDenied', () async {
      final fake = FakeUsbBackend();
      expect(await fake.listDevices(), isEmpty);
      final a = demoAnchor();
      fake.plug(a);
      expect((await fake.listDevices()).single.vendorId, 0x0951);
      fake.unplug(a);
      expect(await fake.listDevices(), isEmpty);

      final denied = FakeUsbBackend(enumerationDenied: true);
      expect(denied.listDevices, throwsA(isA<UsbPermissionDeniedException>()));
    });

    test('watch：plug/unplug 原始事件异步到达', () async {
      final fake = FakeUsbBackend();
      final events = <BackendHotplugEvent>[];
      fake.watchDevices(onEvent: events.add);
      final a = demoAnchor();
      fake.plug(a);
      expect(events, isEmpty, reason: '事件必须异步投递（契约时序总约）');
      fake.unplug(a);
      await fake.idle();
      expect(events, hasLength(2));
      expect(events[0], isA<BackendDeviceArrived>());
      expect(events[1], isA<BackendDeviceLeft>());
      expect((events[0] as BackendDeviceArrived).info.vendorId, 0x0951);
      expect(
        (events[1] as BackendDeviceLeft).id,
        a.info.id,
        reason: '离开事件只携带 id（hotplug §5.2）',
      );
    });

    test('stop() 后到达的事件丢弃；stop 只影响本注册（测试审查批勘名：'
        '原标题第二半「注销前在途事件照常到达」与所测内容相抵——plug 在'
        'stop 之后才触发，事件从未在途）', () async {
      final fake = FakeUsbBackend();
      final events = <BackendHotplugEvent>[];
      final h = fake.watchDevices(onEvent: events.add);
      fake.plug(demoAnchor());
      h.stop();
      await fake.idle();
      expect(events, isEmpty, reason: 'cancel 后到达的事件丢弃（契约）');

      final events2 = <BackendHotplugEvent>[];
      fake.watchDevices(onEvent: events2.add);
      fake.plug(demoAnchor());
      await fake.idle();
      expect(events2, hasLength(1), reason: 'stop 只影响本注册');
    });

    test('同态事件不过滤：连续两次到达各发各的 Arrived（hotplug §4.1 归核心）', () async {
      final fake = FakeUsbBackend();
      final events = <BackendHotplugEvent>[];
      fake.watchDevices(onEvent: events.add);
      fake.plug(demoAnchor());
      fake.plug(demoAnchor());
      await fake.idle();
      expect(events.whereType<BackendDeviceArrived>(), hasLength(2));
    });

    test('invalidateWatch：ENOBUFS 复位信号送达，其后事件照常投递（§8.1）', () async {
      final fake = FakeUsbBackend();
      final events = <BackendHotplugEvent>[];
      fake.watchDevices(onEvent: events.add);
      fake.invalidateWatch();
      fake.plug(demoAnchor());
      await fake.idle();
      expect(events[0], isA<BackendWatchInvalidated>());
      expect(events[1], isA<BackendDeviceArrived>());
    });

    test('拔出后 open / getDescriptorFor 以 Disconnected 兜底', () {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      final a = fake.devices.single;
      fake.unplug(a);
      expect(
        fake.openDevice(a.info.id),
        throwsA(isA<UsbDisconnectedException>()),
      );
      expect(
        () => fake.getDescriptorFor(
          a.info.id,
          descriptorType: 1,
          descriptorIndex: 0,
        ),
        throwsA(isA<UsbDisconnectedException>()),
      );
    });
  });

  group('句柄链与收尾（§3.1.3 / §3.1.5–§3.1.8 / §3.1.12 / §3.1.16 载体）', () {
    late FakeUsbBackend fake;
    late FakeDevice device;
    late FakeDeviceHandle handle;

    setUp(() async {
      device = FakeDevice(info: demoAnchor().info);
      fake = FakeUsbBackend(devices: [device]);
      handle = await fake.openDevice(device.info.id) as FakeDeviceHandle;
    });

    tearDown(() => fake.checkDrained());

    test('open 权限拒绝（§3.1.1 open 侧）', () {
      final deniedDevice = FakeDevice(
        info: demoAnchor(nativeKey: 6).info,
        openDenied: true,
      );
      fake.plug(deniedDevice);
      expect(
        fake.openDevice(deniedDevice.info.id),
        throwsA(isA<UsbPermissionDeniedException>()),
      );
    });

    test('claim 错误路径：busy / 不存在接口（§3.1.6）', () async {
      final busy = FakeDevice(
        info: demoAnchor(nativeKey: 7).info,
        interfaces: {0: FakeInterfaceSpec(claim: FakeClaimBehavior.busy)},
      );
      fake.plug(busy);
      final h = await fake.openDevice(busy.info.id);
      expect(h.claimInterface(0), throwsA(isA<UsbBusyException>()));
      expect(h.claimInterface(5), throwsA(isA<UsbNotFoundException>()));
    });

    test('claim 错误路径：Windows 驱动不对（§3.1.6——CLI 不触发，唯一回归落点）', () async {
      final winLike = FakeDevice(
        info: demoAnchor(nativeKey: 8).info,
        interfaces: {
          0: FakeInterfaceSpec(
            claim: FakeClaimBehavior.incompatibleDriver,
            incompatibleDriverName: 'USBSTOR',
            incompatibleHints: const [UsbDriverRemediation.useZadig],
          ),
        },
      );
      fake.plug(winLike);
      final h = await fake.openDevice(winLike.info.id);
      Object? caught;
      try {
        await h.claimInterface(0);
      } on UsbIncompatibleDriverException catch (e) {
        caught = e;
      }
      expect(caught, isA<UsbIncompatibleDriverException>());
      final e = caught as UsbIncompatibleDriverException;
      expect(e.driverName, 'USBSTOR');
      expect(e.hints, [UsbDriverRemediation.useZadig]);
      // Distinct type: not an Unsupported subclass — programs discriminate
      // via fields, never by parsing message text.
      expect(e, isNot(isA<UsbUnsupportedException>()));
      expect(e.message, contains('windows-drivers'));
    });

    test('claim 错误路径：驱动查询失败（分支 2——driverName=null 恒定 hints）', () async {
      final winLike = FakeDevice(
        info: demoAnchor(nativeKey: 12).info,
        interfaces: {
          0: FakeInterfaceSpec(claim: FakeClaimBehavior.incompatibleDriver),
        },
      );
      fake.plug(winLike);
      final h = await fake.openDevice(winLike.info.id);
      Object? caught;
      try {
        await h.claimInterface(0);
      } on UsbIncompatibleDriverException catch (e) {
        caught = e;
      }
      final e = caught as UsbIncompatibleDriverException;
      // Delegated to the constructors: query failure gives driverName=null,
      // a constant [useVendorInf, useZadig] hint order, and a message that
      // steers toward retrying first.
      expect(e.driverName, isNull);
      expect(e.hints, [
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useZadig,
      ]);
      expect(e.message, contains('retry before any repair action'));
      // No destructive warning here (branch 2 has no rebinding
      // recommendation context).
      expect(e.message, isNot(contains('Rebinding')));
    });

    test('断连批量终结：在飞 disconnected、新 submit 提交侧归类（§3.1.3/§3.1.12）', () async {
      final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
      final inFlight = submitInto(iface, 1);
      fake.unplug(device);
      final done1 = await inFlight.future as BackendTransferFailed;
      expect(done1.error, BackendTransferError.disconnected);

      final after = submitInto(iface, 2);
      expect(
        (await after.future as BackendTransferFailed).error,
        BackendTransferError.disconnected,
        reason: '断连后新 submit 不得同步抛，完成侧以 Disconnected 归类终结',
      );
    });

    test('断连收尾在飞控制传输：设备级 Disconnected Future 错误', () async {
      final heldDevice = FakeDevice(
        info: demoAnchor(nativeKey: 9).info,
        holdControlTransfers: true,
      );
      fake.plug(heldDevice);
      final h = await fake.openDevice(heldDevice.info.id);
      final ctrl = h.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 0,
        ),
        2,
      );
      fake.unplug(heldDevice);
      await expectLater(ctrl, throwsA(isA<UsbDisconnectedException>()));
    });

    test('cancelEndpoint 快照语义（§4.1.1）：取消在飞集合，其后新提交照常', () async {
      final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
      final a = submitInto(iface, 1);
      final b = submitInto(iface, 2);
      iface.cancelEndpoint(0x81);
      final doneA = await a.future as BackendTransferFailed;
      final doneB = await b.future as BackendTransferFailed;
      expect(doneA.error, BackendTransferError.cancelled);
      expect(doneB.error, BackendTransferError.cancelled);

      final fresh = submitInto(iface, 3);
      fake.script([
        complete(3, data: [1]),
      ]);
      expect(
        (await fresh.future as BackendTransferSucceeded).actualLength,
        1,
        reason: '快照语义：取消不追杀其后新提交',
      );
    });

    test('cancelTransfer 单传输取消；未指向的不受影响', () async {
      final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
      final a = submitInto(iface, 1);
      final b = submitInto(iface, 2);
      iface.cancelTransfer(1);
      fake.script([
        complete(2, data: [5, 6]),
      ]);
      expect(
        (await a.future as BackendTransferFailed).error,
        BackendTransferError.cancelled,
      );
      expect((await b.future as BackendTransferSucceeded).actualLength, 2);
    });

    test('取消与剧本步竞态：先成立的取消不被后续剧本步改写（§4.2）', () async {
      final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
      fake.script([
        complete(1, data: [9]),
      ]); // scheduled, but its delivery time has not arrived yet
      final a = submitInto(iface, 1);
      iface.cancelEndpoint(0x81); // lands before the delivery
      expect(
        (await a.future as BackendTransferFailed).error,
        BackendTransferError.cancelled,
      );
    });

    test('reset 收尾（§3.1.8）：在飞 invalidated、控制传输 TransferInvalidated、'
        '新 submit invalidated、设备级 HandleInvalidated——类型分立', () async {
      final heldDevice = FakeDevice(
        info: demoAnchor(nativeKey: 9).info,
        holdControlTransfers: true,
      );
      fake.plug(heldDevice);
      final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
      final iface = await h.claimInterface(0) as FakeInterfaceHandle;
      final inFlight = submitInto(iface, 1);
      final ctrl = h.controlTransferOut(
        UsbControlRequest(
          type: UsbRequestType.vendor,
          recipient: UsbRecipient.device,
          request: 0x55,
        ),
      );
      final resetting = h.reset();
      // ctrl errors via completeError within reset()'s synchronous
      // section — the listener must be attached before the first await.
      final ctrlExpect = expectLater(
        ctrl,
        throwsA(isA<UsbTransferInvalidatedException>()),
      );
      final done = await inFlight.future as BackendTransferFailed;
      expect(done.error, BackendTransferError.invalidated);
      expect(
        done.error,
        isNot(BackendTransferError.disconnected),
        reason: '与断连同构、类型分立（0072）——类别层面不得 Disconnected 出场',
      );
      await ctrlExpect;
      await resetting;
      // After reset takes effect: the teardown shape of new submissions
      // and device-level operations.
      final after = submitInto(iface, 2);
      expect(
        (await after.future as BackendTransferFailed).error,
        BackendTransferError.invalidated,
      );
      await expectLater(
        h.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0,
          ),
          2,
        ),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
    });

    test('setConfiguration 前置违反：已 claim → Busy（§3.1.16，0073-C1）', () async {
      await handle.claimInterface(0);
      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbBusyException>()),
      );
    });

    test('setConfiguration 生效收尾：在飞控制传输 TransferInvalidated、'
        '其后设备级 HandleInvalidated（§3.1.16）', () async {
      final heldDevice = FakeDevice(
        info: demoAnchor(nativeKey: 9).info,
        holdControlTransfers: true,
      );
      fake.plug(heldDevice);
      final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
      final iface = await h.claimInterface(0) as FakeInterfaceHandle;
      iface
          .release(); // precondition: not held (claim -> Busy is the previous case)
      // Note: bulk in-flight + setConfiguration is unreachable through the
      // Busy precondition (a claim must exist, and release reaps in-flight
      // transfers as Cancelled first), so this case asserts only the
      // reachable surface.
      final ctrl = h.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 6,
        ),
        8,
      );
      final reconfiguring = h.setConfiguration(1);
      final ctrlExpect = expectLater(
        ctrl,
        throwsA(isA<UsbTransferInvalidatedException>()),
      );
      await ctrlExpect;
      await reconfiguring;
      await expectLater(
        h.getDescriptor(descriptorType: 1, descriptorIndex: 0),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
    });

    test('close 收尾（§3.1.7）：在飞 Cancelled、在飞控制传输 Cancelled', () async {
      final heldDevice = FakeDevice(
        info: demoAnchor(nativeKey: 9).info,
        holdControlTransfers: true,
      );
      fake.plug(heldDevice);
      final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
      final iface = await h.claimInterface(0) as FakeInterfaceHandle;
      final inFlight = submitInto(iface, 1);
      final ctrl = h.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 0,
        ),
        2,
      );
      h.cancelPendingControlTransfers(); // step 1 of the core's close orchestration
      final ctrlExpect = expectLater(
        ctrl,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      h.dispose(); // step 3
      expect(
        (await inFlight.future as BackendTransferFailed).error,
        BackendTransferError.cancelled,
      );
      await ctrlExpect;
    });

    test('release 防御收口：release 后残留提交以 Cancelled 终结（§3.1.13）', () async {
      final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
      final inFlight = submitInto(iface, 1);
      iface.release();
      expect(
        (await inFlight.future as BackendTransferFailed).error,
        BackendTransferError.cancelled,
      );
    });

    test('0127：release 定向取消接口来源在飞控制——他接口/设备级不殃及', () async {
      // Dual-interface held device: the contract-layer counterpart of
      // origin bookkeeping — release cancels only that interface's
      // in-flight control transfers; the fake models the canonical shape.
      final heldDevice = FakeDevice(
        info: demoAnchor(nativeKey: 11).info,
        interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
        holdControlTransfers: true,
      );
      fake.plug(heldDevice);
      final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
      final ifaceA = await h.claimInterface(0) as FakeInterfaceHandle;
      final ifaceB = await h.claimInterface(1) as FakeInterfaceHandle;

      final req = UsbControlRequest(
        type: UsbRequestType.standard,
        recipient: UsbRecipient.device,
        request: 0,
      );
      final ctrlA = ifaceA.controlTransferIn(req, 2);
      final ctrlB = ifaceB.controlTransferIn(req, 2);
      final ctrlDev = h.controlTransferIn(req, 2);
      final aExpect = expectLater(
        ctrlA,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      // Cross-fire probes (flags attached first — they flip if wrongly
      // reaped, so both outcomes are distinguishable).
      var bSettled = false;
      var devSettled = false;
      unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
      unawaited(ctrlDev.then((_) {}, onError: (_) => devSettled = true));

      ifaceA.release(); // reaps only A-originated transfers
      await aExpect;
      await pumpEventQueue();
      expect(bSettled, isFalse, reason: '他接口来源在飞控制不殃及');
      expect(devSettled, isFalse, reason: '设备级在飞控制不殃及');

      // Close teardown (cancelPendingControlTransfers, full sweep)
      // settles the remainder.
      h.cancelPendingControlTransfers();
      await expectLater(ctrlB, throwsA(isA<UsbTransferCancelledException>()));
      await expectLater(ctrlDev, throwsA(isA<UsbTransferCancelledException>()));
      h.dispose();
    });
  });

  group('描述符与字符串三态（§3.1.4）', () {
    test('getDescriptorFor：命中给字节、缺失 STALL、字符串按表编码', () async {
      final deviceDesc = Uint8List.fromList([
        0x12,
        0x01,
        0x00,
        0x02,
        0x00,
        0x00,
        0x00,
        0x40,
        0x34,
        0x12,
        0x78,
        0x56,
        0x00,
        0x01,
        0x01,
        0x02,
        0x03,
        0x01,
      ]);
      final device = FakeDevice(
        info: demoAnchor().info,
        descriptors: {(1, 0): deviceDesc},
        strings: const {1: 'Kingston'},
      );
      final fake = FakeUsbBackend(devices: [device]);
      final got = await fake.getDescriptorFor(
        device.info.id,
        descriptorType: 1,
        descriptorIndex: 0,
      );
      expect(got, deviceDesc);

      await expectLater(
        fake.getDescriptorFor(
          device.info.id,
          descriptorType: 2,
          descriptorIndex: 0,
        ),
        throwsA(isA<UsbControlStallException>()),
        reason: '缺失描述符以 STALL 终结（读取失败态；0154 控制子型）',
      );

      final str = await fake.getDescriptorFor(
        device.info.id,
        descriptorType: 3,
        descriptorIndex: 1,
      );
      final units = 'Kingston'.length;
      expect(str.length, 2 + units * 2);
      expect(str[0], 2 + units * 2);
      expect(str[1], 0x03);
      // Decode UTF-16LE back to the original text.
      final decoded = String.fromCharCodes(
        List.generate(units, (i) => str[2 + i * 2] | (str[3 + i * 2] << 8)),
      );
      expect(decoded, 'Kingston');

      final langid = await fake.getDescriptorFor(
        device.info.id,
        descriptorType: 3,
        descriptorIndex: 0,
      );
      expect(langid, [0x04, 0x03, 0x09, 0x04]);
    });

    test('字符串三态之读取失败：未提供索引 STALL', () async {
      final device = FakeDevice(
        info: demoAnchor().info,
        strings: const {1: 'A'},
      );
      final fake = FakeUsbBackend(devices: [device]);
      expect(
        fake.getDescriptorFor(
          device.info.id,
          descriptorType: 3,
          descriptorIndex: 2,
        ),
        throwsA(isA<UsbControlStallException>()),
      );
    });

    test('控制传输自动成功路径：IN 零填充、OUT 全量 ACK', () async {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      final h = await fake.openDevice(fake.devices.single.info.id);
      final inData = await h.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 0,
        ),
        4,
      );
      expect(inData, Uint8List(4));
      final acked = await h.controlTransferOut(
        UsbControlRequest(
          type: UsbRequestType.vendor,
          recipient: UsbRecipient.device,
          request: 1,
        ),
        data: Uint8List.fromList([1, 2, 3]),
      );
      expect(acked, 3);
    });
  });

  group('0129：release 端点终结接口级谓词 + released 守卫（三平台对位）', () {
    late FakeUsbBackend fake;
    late BackendDeviceHandle handle;
    late FakeInterfaceHandle ifaceA;
    late FakeInterfaceHandle ifaceB;

    setUp(() async {
      fake = FakeUsbBackend(
        devices: [
          FakeDevice(
            info: demoAnchor().info,
            interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
          ),
        ],
      );
      handle = await fake.openDevice(fake.devices.single.info.id);
      // dispose hoisted into teardown (reverse order, before the group's
      // checkDrained — same ordering as the existing hand-written trailing
      // dispose); test bodies no longer write it by hand.
      addTearDown(handle.dispose);
      ifaceA = await handle.claimInterface(0) as FakeInterfaceHandle;
      ifaceB = await handle.claimInterface(1) as FakeInterfaceHandle;
    });

    tearDown(() => fake.checkDrained());

    test('A release 只终结 A 的在飞端点传输——同句柄 B 不殃及、剧本仍可完成', () async {
      final gotA = submitInto(ifaceA, 1);
      final gotB = submitInto(ifaceB, 2);

      ifaceA.release();

      final doneA = await gotA.future;
      expect(
        doneA,
        isA<BackendTransferFailed>(),
        reason: 'A 的在飞以 Cancelled 终结',
      );
      doneA as BackendTransferFailed;
      expect(doneA.error, BackendTransferError.cancelled);

      // Reverse anchor: if the predicate were handle-scoped (the old
      // shape), B's submission would already be resolved — the complete(2)
      // script step would be silently swallowed and B would end Cancelled,
      // turning this assertion red. Matches the real backends'
      // release-scoped endpoint finalization granularity
      // (finalizeIo(identical(owner, this)) on macOS/Linux; the Windows
      // group does not split to zero here).
      fake.script([
        complete(2, data: [0x42]),
      ]);
      final doneB = await gotB.future;
      expect(
        doneB,
        isA<BackendTransferSucceeded>(),
        reason: 'B 的在飞不受 A release 殃及',
      );
    });

    test(
      'released 守卫：控制传输同步抛（三平台 _guardReleased 谱——公开层由核心 _guardAlive 先拦，此为后端缝防呆）',
      () async {
        ifaceA.release();
        expect(
          () => ifaceA.controlTransferIn(
            UsbControlRequest(
              type: UsbRequestType.standard,
              recipient: UsbRecipient.interface,
              request: 0,
            ),
            2,
          ),
          throwsStateError,
        );
        expect(
          () => ifaceA.controlTransferOut(
            UsbControlRequest(
              type: UsbRequestType.vendor,
              recipient: UsbRecipient.interface,
              request: 1,
            ),
          ),
          throwsStateError,
        );
      },
    );

    test(
      'released 守卫：async 成员经 Future 拒绝（queryAltSetting / setAltSetting / clearHalt）',
      () async {
        ifaceA.release();
        await expectLater(ifaceA.queryAltSetting(), throwsStateError);
        await expectLater(ifaceA.setAltSetting(1), throwsStateError);
        await expectLater(ifaceA.clearHalt(0x81), throwsStateError);
      },
    );
  });

  group('旋钮契约自测（测试审查批——投递机械类旋钮的 fake 归属面）', () {
    // Ownership note: the two capability knobs (interruptTimedExclusive,
    // bufferDmaDirect) have their contract surface in their consuming
    // suites (interrupt_exclusive_test, buffer_pool_test's isZeroCopy
    // assertions) and are not repeated here; this group covers the three
    // delivery-mechanics knobs plus the failNextSubmissions family's
    // class parameter.
    late FakeUsbBackend fake;
    late FakeInterfaceHandle iface;

    setUp(() async {
      fake = FakeUsbBackend(devices: [demoAnchor()]);
      final handle = await fake.openDevice(fake.devices.single.info.id);
      iface = await handle.claimInterface(0) as FakeInterfaceHandle;
    });

    test('failNextSubmissions：受理失败不进簿记、旋钮恰消耗一次（缺省 other）', () async {
      fake.failNextSubmissions = 1;
      submitInto(iface, 1); // completion-side delivery needs no consumption

      // submitIn is void (acceptance signal is not on the contract
      // surface) — acceptance failure is asserted via bookkeeping: absent
      // from submissions, and the knob consumed exactly once; the
      // completion-side class is the next test's subject.
      expect(fake.submissions, isEmpty);
      expect(fake.failNextSubmissions, 0);
    });

    test(
      'failNextSubmissionsError = disconnected：提交侧断连归类（§5.1.3 表注）',
      () async {
        fake.failNextSubmissions = 1;
        fake.failNextSubmissionsError = BackendTransferError.disconnected;
        final got = Completer<BackendTransferCompletion>();
        iface.submitIn(
          transferId: 7,
          endpointAddress: 0x81,
          endpointType: UsbEndpointType.bulk,
          buffer: calloc<Uint8>(64),
          length: 64,
          onCompleted: got.complete,
        );
        final c = await got.future;
        expect(
          (c as BackendTransferFailed).error,
          BackendTransferError.disconnected,
          reason:
              '提交失败完成侧按旋钮类别交付（公开面 → UsbTransferDisconnected'
              'Exception 的归类源）',
        );
      },
    );

    test('singleCancelDeliveryDelay：单传输取消完成经延迟到达（端点级取消'
        '不受此旋钮——快照语义即时生效）', () async {
      fake.singleCancelDeliveryDelay = const Duration(milliseconds: 200);
      final got = submitInto(iface, 1);
      final sw = Stopwatch()..start();
      iface.cancelTransfer(
        1,
      ); // the knob's scope is the single-transfer cancel path (not cancelEndpoint)
      final c = await got.future;
      sw.stop();
      expect(
        (c as BackendTransferFailed).error,
        BackendTransferError.cancelled,
      );
      expect(
        sw.elapsedMilliseconds,
        greaterThanOrEqualTo(150),
        reason: '延迟窗生效（宽放下界防调度毛刺）',
      );

      // Contrast half: endpoint-level cancel is delivered immediately
      // (the knob does not apply).
      fake.singleCancelDeliveryDelay = const Duration(milliseconds: 5000);
      final got2 = submitInto(iface, 2);
      final sw2 = Stopwatch()..start();
      iface.cancelEndpoint(0x81);
      final c2 = await got2.future;
      sw2.stop();
      expect(
        (c2 as BackendTransferFailed).error,
        BackendTransferError.cancelled,
      );
      expect(
        sw2.elapsedMilliseconds,
        lessThan(4000),
        reason: '端点级取消不受旋钮影响（否则本测将等 5s）',
      );
    });

    test('endpointCancelPartialData：取消携带部分字节（仅写 IN 提交）', () async {
      fake.endpointCancelPartialData = [1, 2, 3];
      final got = submitInto(iface, 1);
      iface.cancelEndpoint(0x81);
      final c = await got.future;
      expect(c.partialLength, 3, reason: '取消完成携带部分长');
      expect(
        (c as BackendTransferFailed).error,
        BackendTransferError.cancelled,
      );
    });
  });
}
