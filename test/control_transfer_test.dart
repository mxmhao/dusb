// Public-API regression for control transfers: device-level and
// interface-level controlIn/Out, the timeout extremes (null = no timeout,
// Duration.zero = immediate timeout), argument validation, cross-family
// error attribution (Cancelled on close is a transfer-family outcome;
// device-level failures like disconnection are device-family), close-time
// Cancelled, string descriptor three-state reads, and the alt-setting
// family.
//
// Everything goes through the public API with a fake backend injected;
// contract-layer behavior is covered by fake_backend_test — this file is
// the core-orchestration regression. Each case resets the backend on
// setup and teardown.
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector get _vector => loadDescriptorVectors().singleWhere(
  (v) => v.name == 'golden-winusb-demo-device',
);

/// Standard request template (GET_STATUS shape).
UsbControlRequest get _statusRequest => UsbControlRequest(
  type: UsbRequestType.standard,
  recipient: UsbRecipient.device,
  request: 0,
);

/// GET_CONFIGURATION standard shape (shared by the groups below to narrow the assertion surface).
UsbControlRequest get _getConfigurationRequest => UsbControlRequest(
  type: UsbRequestType.standard,
  recipient: UsbRecipient.device,
  request: 0x08,
);

/// Plain device (control transfers auto-succeed on the next turn).
FakeDevice _plainDevice({int nativeKey = 1}) =>
    fakeDeviceFromVector(_vector, nativeKey: nativeKey);

/// Held device (holdControlTransfers — the vehicle for scripting in-flight control-transfer completions).
FakeDevice _heldDevice({int nativeKey = 9}) => FakeDevice(
  info: demoAnchor(nativeKey: nativeKey).info,
  descriptors: {
    (1, 0): _vector.deviceDescriptor,
    for (final (i, cfg) in _vector.configurations.indexed) (2, i): cfg.$2,
  },
  strings: _vector.strings,
  holdControlTransfers: true,
);

/// Two-interface held device (UVC vector tree; interfaces 0/1 claimable via
/// the public API, and interface 0 owns an 0x87 interrupt IN endpoint for
/// endpoint-face assertions).
FakeDevice _heldTwoIfaceDevice() {
  final uvc = loadDescriptorVectors().singleWhere(
    (v) => v.name == 'golden-linux-bison-uvc-camera',
  );
  return FakeDevice(
    info: demoAnchor(nativeKey: 10).info,
    descriptors: {
      (1, 0): uvc.deviceDescriptor,
      for (final (i, cfg) in uvc.configurations.indexed) (2, i): cfg.$2,
    },
    interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
    holdControlTransfers: true,
  );
}

Future<UsbDeviceHandle> _openSingle(FakeUsbBackend fake) async =>
    (await listDevices()).single.open();

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('控制传输正常路径（设备级 + 接口级）', () {
    test('设备级 IN 零填充 / OUT 全量 ACK / OUT 无数据阶段', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      final status = await handle.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      expect(status, Uint8List(2), reason: 'fake 自动成功 = 请求长度零填充');

      final acked = await handle.controlTransferOut(
        UsbControlRequest(
          type: UsbRequestType.vendor,
          recipient: UsbRecipient.device,
          request: 0x55,
        ),
        data: Uint8List.fromList([1, 2, 3]),
        timeout: null,
      );
      expect(acked, 3);

      // Zero data phase (wLength 0): ACK 0. The macOS backend must not pass
      // a null pData — zero-length requests still use a 1-byte dummy buffer.
      final zlp = await handle.controlTransferOut(
        UsbControlRequest(
          type: UsbRequestType.vendor,
          recipient: UsbRecipient.device,
          request: 0x56,
        ),
        timeout: null,
      );
      expect(zlp, 0);

      await handle.close();
    });

    test('接口级 controlIn·Out：同款语义（macOS/Linux 经设备级 ep0）', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);

      final report = await iface.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.klass,
          recipient: UsbRecipient.interface,
          request: 0x01,
          index: 0,
        ),
        4,
        timeout: null,
      );
      expect(report, Uint8List(4));

      final acked = await iface.controlTransferOut(
        UsbControlRequest(
          type: UsbRequestType.klass,
          recipient: UsbRecipient.interface,
          request: 0x09,
          index: 0,
        ),
        data: Uint8List.fromList([9, 9]),
        timeout: null,
      );
      expect(acked, 2);

      await iface.release();
      await handle.close();
    });
  });

  group('超时两极（null = 不限时 / Duration.zero = 立即超时，0086-C3）', () {
    test('Duration.zero：设备级与接口级一律 UsbControlTimeoutException，'
        '不进系统（0ms 定时器先于一切触发）', () async {
      // Held device: if Duration.zero were not intercepted in the core, the
      // transfer would hang (a test-timeout failure); correct interception
      // settles it immediately, independent of fake behavior.
      final held = _heldDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);

      await expectLater(
        handle.controlTransferIn(_statusRequest, 2, timeout: Duration.zero),
        throwsA(isA<UsbControlTimeoutException>()),
      );
      await expectLater(
        handle.controlTransferOut(_statusRequest, timeout: Duration.zero),
        throwsA(isA<UsbControlTimeoutException>()),
      );
      await expectLater(
        iface.controlTransferIn(_statusRequest, 2, timeout: Duration.zero),
        throwsA(isA<UsbControlTimeoutException>()),
      );

      await handle.close();
    });

    test(
      'Duration.zero：控制类描述符读同规（getDescriptor / getStringDescriptor）',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);

        await expectLater(
          handle.getDescriptor(
            descriptorType: 1,
            descriptorIndex: 0,
            timeout: Duration.zero,
          ),
          throwsA(isA<UsbControlTimeoutException>()),
        );
        await expectLater(
          handle.getStringDescriptor(1, timeout: Duration.zero),
          throwsA(isA<UsbControlTimeoutException>()),
        );

        await handle.close();
      },
    );

    test('timeout: null = 不限时：无超时器干扰（挂起直至断连收尾）', () async {
      final held = _heldDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      // Explicit null = no timeout (no default since the parameter became
      // required — the choice is explicit).
      final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
      var settled = false;
      unawaited(
        ctrl.then((_) => settled = true, onError: (_) => settled = true),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(settled, isFalse, reason: '不限时不挂超时器——30ms 后仍在飞');

      fake.unplug(
        held,
      ); // The way out besides cancellation: disconnect completion.
      await expectLater(ctrl, throwsA(isA<UsbDisconnectedException>()));
      await handle.close();
    });
  });

  group('参数校验（同步 ArgumentError——参数错误非传输结局）', () {
    test('length / data 域（wLength ≤ 65535）与请求字段域', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      expect(
        () => handle.controlTransferIn(_statusRequest, 65536, timeout: null),
        throwsArgumentError,
      );
      expect(
        () => handle.controlTransferIn(_statusRequest, -1, timeout: null),
        throwsArgumentError,
      );
      expect(
        () => handle.controlTransferOut(
          _statusRequest,
          data: Uint8List(65536),
          timeout: null,
        ),
        throwsArgumentError,
      );
      expect(
        () => handle.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 256,
          ),
          timeout: null,
        ),
        throwsArgumentError,
      );
      expect(
        () => handle.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0,
            value: 65536,
          ),
          timeout: null,
        ),
        throwsArgumentError,
      );
      expect(
        () => handle.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0,
            index: 65536,
          ),
          timeout: null,
        ),
        throwsArgumentError,
      );
      expect(
        () => handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: const Duration(milliseconds: -1),
        ),
        throwsArgumentError,
        reason: '负时长不是合法超时',
      );

      await handle.close();
    });

    test('接口级同款校验（含 alt setting 域 0–255）', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);

      expect(
        () => iface.controlTransferIn(_statusRequest, 65536, timeout: null),
        throwsArgumentError,
      );
      expect(() => iface.setAltSetting(256), throwsArgumentError);
      expect(() => iface.setAltSetting(-1), throwsArgumentError);

      await iface.release();
      await handle.close();
    });
  });

  group('错误族跨族归属（§5.1.8/§5.2.2——AC：类型跟机制走，0099 维持）', () {
    test('断连：在飞与后续调用均 UsbDisconnectedException（设备级族）', () async {
      final held = _heldDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      final inFlight = handle.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      fake.unplug(held);
      await expectLater(inFlight, throwsA(isA<UsbDisconnectedException>()));
      // New calls after disconnect: a device-level failure, not the transfer family (cross-family gap).
      await expectLater(
        handle.controlTransferIn(_statusRequest, 2, timeout: null),
        throwsA(
          allOf(
            isA<UsbDisconnectedException>(),
            isNot(isA<UsbTransferException>()),
          ),
        ),
      );
      await handle.close();
    });

    test('close 收尾：在飞控制传输 UsbTransferCancelledException（传输族）'
        '——与设备级失败类型分立、全兜 catch UsbException 一网打尽', () async {
      final fake = FakeUsbBackend(devices: [_heldDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      final inFlight = handle.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      final closing = handle.close();
      await expectLater(
        inFlight,
        throwsA(
          allOf(
            isA<UsbTransferCancelledException>(),
            isA<UsbTransferException>(),
          ),
        ),
        reason: '控制传输的 Cancelled 收尾属传输族（§5.2.2——跨两族）',
      );
      await closing;
    });
  });

  group('0138/0154：UsbControlException 标记接口——控制传输失败完整 catch 面', () {
    test('挂靠恰十型（设备级六型 + 传输级两型 + 控制子型两型）；共用型不挂靠', () {
      // The attached set, member by member: attaching the marker interface is
      // purely additive (implements only, inheritance unchanged); Stall and
      // Fault gained control-path-specific subtypes whose endpoint paths still
      // throw the parent type.
      const attached = <UsbException>[
        UsbDisconnectedException('x'),
        UsbControlTimeoutException('x'),
        UsbIncompatibleDriverException('x'),
        UsbUnsupportedException('x'),
        UsbHandleInvalidatedException('x'),
        UsbUnknownException('x'),
        UsbTransferCancelledException('x'),
        UsbTransferInvalidatedException('x'),
        UsbControlStallException('x'),
        UsbControlFaultException('x'),
      ];
      for (final e in attached) {
        expect(e, isA<UsbControlException>(), reason: '$e 应挂靠标记接口');
      }
      // The control subtypes attach on both axes (marker + parent), so the
      // existing `catch (UsbStallException)` / `catch (UsbFaultException)`
      // faces are unchanged.
      expect(
        const UsbControlStallException('x'),
        isA<UsbStallException>(),
        reason: '控制 Stall 子型仍入父型 catch 面',
      );
      expect(
        const UsbControlFaultException('x'),
        isA<UsbFaultException>(),
        reason: '控制 Fault 子型仍入父型 catch 面',
      );
      // The not-attached set: the Stall/Fault parents surface via endpoint
      // paths and stay off the list (the behavior-level reverse assertions
      // are in the endpoint-path case below); AmbiguousStall is
      // endpoint-only (the control path maps GEN_FAILURE to Stall semantics
      // and never throws it); Busy has no control-transfer surface; the rest
      // are not control outcomes (a control-path disconnection is the
      // device-level Disconnected, not the transfer family).
      const notAttached = <UsbException>[
        UsbBusyException('x'),
        UsbAmbiguousStallException('x'),
        UsbTimeoutException('x'),
        UsbOtherException('x'),
        UsbInvalidTransferException('x'),
        UsbEndpointExclusiveException('x'),
        UsbUnknownTransferException('x'),
        UsbTransferDisconnectedException('x'),
      ];
      for (final e in notAttached) {
        expect(e, isNot(isA<UsbControlException>()), reason: '$e 不应挂靠');
      }
    });

    test('超时：on UsbControlException 接住（Duration.zero 核心拦截路径）', () async {
      final fake = FakeUsbBackend(devices: [_heldDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      try {
        await handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: Duration.zero,
        );
        fail('Duration.zero 未以异常终结');
      } on UsbControlException catch (e) {
        // Pin the exact type: a bare marker catch is too wide (any of the ten
        // attached types would pass, hiding a wrongly thrown
        // Stall/Disconnected on the Duration.zero path).
        expect(e, isA<UsbControlTimeoutException>());
      }

      await handle.close();
    });

    test('断连：在飞控制以 on UsbControlException 接住（设备级族）', () async {
      final held = _heldDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
      fake.unplug(held);
      try {
        await ctrl;
        fail('断连未以异常终结');
      } on UsbControlException catch (e) {
        expect(e, isA<UsbDisconnectedException>());
        expect(
          e,
          isNot(isA<UsbTransferException>()),
          reason: '族归属零变动（additive 不回归）',
        );
      }
      await handle.close();
    });

    test('取消：close 收尾以 on UsbControlException 接住（传输级——双挂靠）', () async {
      final fake = FakeUsbBackend(devices: [_heldDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
      final closing = handle.close();
      try {
        await ctrl;
        fail('close 收尾未以异常终结');
      } on UsbControlException catch (e) {
        expect(e, isA<UsbTransferCancelledException>());
        expect(
          e,
          isA<UsbTransferException>(),
          reason: '传输族成员关系不因标记接口变动（现有族 catch 面零变化）',
        );
      }
      await closing;
    });

    test('失效：在飞 TransferInvalidated 与其后到达的 HandleInvalidated 均接住', () async {
      final fake = FakeUsbBackend(devices: [_heldDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
      final resetting = handle.reset();
      try {
        await ctrl;
        fail('reset 收尾未以异常终结');
      } on UsbControlException catch (e) {
        expect(e, isA<UsbTransferInvalidatedException>());
      }
      await resetting;
      try {
        await handle.controlTransferIn(_statusRequest, 2, timeout: null);
        fail('废句柄上的控制传输未以异常终结');
      } on UsbControlException catch (e) {
        expect(e, isA<UsbHandleInvalidatedException>());
      }
      await handle.close(); // The close obligation still applies.
    });

    test('控制路径 STALL（0154）：UsbControlStallException——标记接口与父型双接住', () async {
      // The ep0 GET_CONFIGURATION failure knob: the open flow tolerates this
      // query failing without breaking the claim chain; a direct
      // controlTransferIn through the same knob takes the failure path.
      final device = _plainDevice()..configurationQueryFails = true;
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      try {
        await handle.controlTransferIn(
          _getConfigurationRequest,
          1,
          timeout: null,
        );
        fail('GET_CONFIGURATION 旋钮未以异常终结');
      } on UsbControlException catch (e) {
        // Caught on both axes: the marker interface (catch-face completeness)
        // and the parent type (additive — existing catch faces unchanged).
        expect(e, isA<UsbControlStallException>());
        expect(e, isA<UsbStallException>(), reason: '父型 catch 面不变');
        expect(e, isA<UsbTransferException>(), reason: 'Stall 族归属零变动');
      }
      await handle.close();
    });

    test('端点路径 STALL / Fault（0154）：照抛父型、不被 on UsbControlException '
        '接住（零过捕）', () async {
      // Bulk device (flash-drive vector: interface 0, bulk IN 0x81) —
      // endpoint-scripted Stall/Fault assemble the parent types; the fake's
      // control-path knobs are not involved in the endpoint path.
      final bulk = fakeDeviceFromVector(
        loadDescriptorVectors().singleWhere(
          (v) => v.name == 'golden-usb-flash-datatraveler-3.0',
        ),
      );
      final fake = FakeUsbBackend(devices: [bulk]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;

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
        isNot(isA<UsbControlStallException>()),
        reason: '端点 STALL 恒以父型出场（控制子型零触点）',
      );
      expect(
        stall,
        isNot(isA<UsbControlException>()),
        reason: '零过捕：端点 STALL 不入控制 catch 面',
      );

      final fault = await run(failWith(2, BackendTransferError.fault));
      expect(fault, isA<UsbFaultException>());
      expect(
        fault,
        isNot(isA<UsbControlException>()),
        reason: '零过捕：端点 Fault 不入控制 catch 面',
      );

      await handle.close();
    });
  });

  // GET_CONFIGURATION special-casing sits behind the hold gate, so explicit
  // requests are scriptable again. STALL typing for the knob is carried by
  // the marker-interface group above (the knob still applies to the
  // direct-answer path).
  group('0163：GET_CONFIGURATION 特判收窄（显式请求恢复剧本化）', () {
    test('held 设备上可挂起：直答不再先于 hold——reset 收尾以 TransferInvalidated 终结', () async {
      final held = _heldDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      // The open chain itself passes through one hold first (200ms fallback).
      final handle = await _openSingle(fake);

      final ctrl = handle.controlTransferIn(
        _getConfigurationRequest,
        1,
        timeout: null,
      );
      var settled = false;
      unawaited(
        ctrl.then((_) => settled = true, onError: (_) => settled = true),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(
        settled,
        isFalse,
        reason:
            '收窄后 held 设备上 GET_CONFIGURATION 照常挂起'
            '（收窄前直答秒回——「在飞 × 收尾」剧本不可构造的失真面）',
      );

      final resetting = handle.reset();
      await expectLater(ctrl, throwsA(isA<UsbTransferInvalidatedException>()));
      await resetting;
      await handle.close();
    });

    test('非 held 设备直答内容等价：显式 GET_CONFIGURATION = 系统态应答一字节', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      final config = await handle.controlTransferIn(
        _getConfigurationRequest,
        1,
        timeout: null,
      );
      expect(
        config,
        Uint8List.fromList([1]),
        reason:
            '特判移位后仍在（hold 判定之后）——直答内容 = '
            'activeConfiguration 系统态；若移位时误删特判则走通用零填充 [0] 必红',
      );
      await handle.close();
    });

    test('挂起控制传输带界 timeout：时限到期以 UsbControlTimeoutException 终结'
        '（IN / OUT 两方向）', () async {
      // controlIn/controlOut forward the timeout to the held face — the
      // fake counterpart of the real backends' timeout carriers (macOS
      // kIOUSBTransactionTimeout / Linux URB timeout / WinUSB SEM_TIMEOUT);
      // the open chain's 200ms fallback path is pinned separately in
      // reset_setconfig_test.
      final fake = FakeUsbBackend(devices: [_heldDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      await expectLater(
        handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<UsbControlTimeoutException>()),
        reason: 'IN：挂起 50ms 后超时终结',
      );
      await expectLater(
        handle.controlTransferOut(
          _statusRequest,
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<UsbControlTimeoutException>()),
        reason: 'OUT：超时通路对称（零覆盖面补钉）',
      );
      await handle.close();
    });
  });

  group('0127：release 定向取消接口来源在飞控制（§8.1/§5.1.6）', () {
    test('接口来源在飞控制 × release → Cancelled；设备级在飞不殃及', () async {
      final held = _heldDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);

      final ifaceCtrl = iface.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      final deviceCtrl = handle.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      // Listeners first (microtask-order defense: settle fires synchronously inside the release orchestration).
      final ifaceExpect = expectLater(
        ifaceCtrl,
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '§8.1：release 取消接口来源在飞控制',
      );
      var deviceSettled = false;
      unawaited(deviceCtrl.then((_) {}, onError: (_) => deviceSettled = true));
      await iface.release();
      await ifaceExpect;

      // Device-level in-flight is untouched (targeted cancel; collateral cancellation is macOS-only).
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(deviceSettled, isFalse, reason: '设备级在飞控制不受接口 release 殃及');

      // close finishes the remainder (the other entry into cancellation).
      final deviceExpect = expectLater(
        deviceCtrl,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
      await deviceExpect;
    });

    test('他接口来源在飞控制不殃及（双接口——A release 只收 A 的）', () async {
      final held = _heldTwoIfaceDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final ifaceA = await handle.claimInterface(0);
      final ifaceB = await handle.claimInterface(1);

      final ctrlA = ifaceA.controlTransferIn(_statusRequest, 2, timeout: null);
      final ctrlB = ifaceB.controlTransferIn(_statusRequest, 2, timeout: null);
      final aExpect = expectLater(
        ctrlA,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      var bSettled = false;
      unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
      await ifaceA.release();
      await aExpect;

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(bSettled, isFalse, reason: '他接口在飞控制不殃及');

      final bExpect = expectLater(
        ctrlB,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
      await bExpect;
    });
  });

  // -------------------------------------------------------------------------
  // The macOS collateral-shape release knob (releaseCancelsAllControls):
  // the public-API view of the three-part promise. The backend-layer
  // collateral chain is covered in macos_control_backend_test; this group
  // pins what a user sees after calling release() — in-flight control
  // Futures settle as UsbTransferCancelledException. The promise: (1)
  // collateral happens only when this interface has in-flight controls;
  // (2) the collateral face is every other in-flight control on the same
  // handle (other interfaces + device-level), all Cancelled; (3) zero
  // collateral when nothing is in flight.
  // -------------------------------------------------------------------------
  group('0159：release 殃及形态（releaseCancelsAllControls 平台旋钮）', () {
    test('殃及面（承诺②）：本接口有在飞 → 同句柄全部在飞控制一并 Cancelled', () async {
      final held = _heldTwoIfaceDevice();
      final fake = FakeUsbBackend(devices: [held])
        ..releaseCancelsAllControls = true;
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final ifaceA = await handle.claimInterface(0);
      final ifaceB = await handle.claimInterface(1);

      final ctrlA = ifaceA.controlTransferIn(_statusRequest, 2, timeout: null);
      final ctrlB = ifaceB.controlTransferIn(_statusRequest, 2, timeout: null);
      final ctrlDev = handle.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      // Listeners first (microtask-order defense: settle fires inside the release orchestration).
      final aExpect = expectLater(
        ctrlA,
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '整管取消含本接口来源（AbortPipeZero 对位）',
      );
      final bExpect = expectLater(
        ctrlB,
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '殃及面：他接口来源在飞控制一并 Cancelled（§5.1.6）',
      );
      final devExpect = expectLater(
        ctrlDev,
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '殃及面：设备级来源在飞控制一并 Cancelled（§5.1.6）',
      );

      await ifaceA.release();
      await aExpect;
      await bExpect;
      await devExpect;

      await handle.close();
    });

    test('无在飞零殃及（承诺①③）：本接口无在飞 → 他接口/设备级不受牵连', () async {
      final held = _heldTwoIfaceDevice();
      final fake = FakeUsbBackend(devices: [held])
        ..releaseCancelsAllControls = true;
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final ifaceA = await handle.claimInterface(0);
      final ifaceB = await handle.claimInterface(1);

      // A has nothing in flight; the collateral candidates (B + device-level) are present.
      final ctrlB = ifaceB.controlTransferIn(_statusRequest, 2, timeout: null);
      final ctrlDev = handle.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      var bSettled = false;
      var devSettled = false;
      unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
      unawaited(ctrlDev.then((_) {}, onError: (_) => devSettled = true));

      await ifaceA.release();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(bSettled, isFalse, reason: '本接口无在飞——他接口在飞不被殃及（承诺①③）');
      expect(devSettled, isFalse, reason: '本接口无在飞——设备级在飞不被殃及（承诺①③）');

      // close finishes the remainder (proof the untouched ones were still pending).
      final bExpect = expectLater(
        ctrlB,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      final devExpect = expectLater(
        ctrlDev,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
      await bExpect;
      await devExpect;
    });

    test('对照：缺省旋钮（Windows/Linux 定向形态）——有在飞也不殃及', () async {
      final held = _heldTwoIfaceDevice();
      final fake = FakeUsbBackend(
        devices: [held],
      ); // Default false = targeted shape.
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final ifaceA = await handle.claimInterface(0);
      final ifaceB = await handle.claimInterface(1);

      final ctrlA = ifaceA.controlTransferIn(_statusRequest, 2, timeout: null);
      final ctrlB = ifaceB.controlTransferIn(_statusRequest, 2, timeout: null);
      final ctrlDev = handle.controlTransferIn(
        _statusRequest,
        2,
        timeout: null,
      );
      final aExpect = expectLater(
        ctrlA,
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '定向形态照常取消本接口来源（0127 面）',
      );
      var bSettled = false;
      var devSettled = false;
      unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
      unawaited(ctrlDev.then((_) {}, onError: (_) => devSettled = true));

      await ifaceA.release();
      await aExpect;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(bSettled, isFalse, reason: '定向形态（缺省旋钮）他接口不殃及');
      expect(devSettled, isFalse, reason: '定向形态（缺省旋钮）设备级不殃及');

      final bExpect = expectLater(
        ctrlB,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      final devExpect = expectLater(
        ctrlDev,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
      await bExpect;
      await devExpect;
    });

    test('端点面恒定向：旋钮开也不殃及他接口端点在飞（0129 不变式）', () async {
      // The knob changes only the control-plane collateral shape — endpoint
      // transfers are always terminated by the interface-level predicate on
      // release (the endpoint face has no platform divergence). This pins
      // that the endpoint face stays out of the blast radius in the
      // whole-pipe shape.
      final held = _heldTwoIfaceDevice();
      final fake = FakeUsbBackend(devices: [held])
        ..releaseCancelsAllControls = true;
      debugBackend = fake;
      final handle = await _openSingle(fake);
      // Role assignment: A = interface 1 (holds the in-flight control that
      // triggers the whole-pipe shape); B = interface 0 (hosts the UVC
      // vector's only endpoint, 0x87 interrupt IN — the endpoint in flight
      // lives on the other interface).
      final ifaceA = await handle.claimInterface(1);
      final ifaceB = await handle.claimInterface(0);

      final ctrlA = ifaceA.controlTransferIn(_statusRequest, 2, timeout: null);
      final aExpect = expectLater(
        ctrlA,
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '控制面整管形态照常生效（A 来源 Cancelled）',
      );
      final ep = ifaceB.endpoint(0x87) as UsbInEndpoint;
      final bulk = ep.submit(
        512,
      ); // No scripted step → stays pending (the script is the whole truth).
      var epSettled = false;
      unawaited(bulk.then((_) {}, onError: (_) => epSettled = true));

      await ifaceA.release();
      await aExpect;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(epSettled, isFalse, reason: '端点终结恒接口级定向——他接口端点在飞不受整管殃及（0129）');

      // close finishes the remainder (proof the untouched ones were still pending).
      final epExpect = expectLater(
        bulk,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
      await epExpect;
    });
  });

  group('字符串三态复验（§3.1.4——控制传输实装后的读取路径）', () {
    test('命中 / 索引 0 ArgumentError / 未提供 STALL 透传', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      expect(await handle.getStringDescriptor(1), 'demo.example');
      expect(() => handle.getStringDescriptor(0), throwsArgumentError);
      await expectLater(
        handle.getStringDescriptor(9),
        throwsA(isA<UsbStallException>()),
        reason: '未提供的字符串索引以 STALL 终结（读取失败态）',
      );

      await handle.close();
    });

    test('getDescriptor 通用直读：BOS / 厂商自定义类型命中即字节（09 号票）', () async {
      // The fake's descriptor table matches generically on (type, index) —
      // BOS (type 15) and vendor-specific descriptors take the same ep0
      // GET_DESCRIPTOR path.
      final device = FakeDevice(
        info: demoAnchor().info,
        descriptors: {
          (1, 0): _vector.deviceDescriptor,
          for (final (i, cfg) in _vector.configurations.indexed) (2, i): cfg.$2,
          (15, 0): Uint8List.fromList([5, 15, 0x0c, 0, 1]),
        },
        strings: _vector.strings,
      );
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;
      final handle = await _openSingle(fake);

      expect(
        await handle.getDescriptor(descriptorType: 15, descriptorIndex: 0),
        [5, 15, 0x0c, 0, 1],
      );

      await handle.close();
    });
  });

  group('alt setting 族（09 号票：queryAltSetting / setAltSetting）', () {
    test('queryAltSetting 反映设备侧值；setAltSetting 回写 descriptor 视图', () async {
      final device = _plainDevice();
      device.interfaces[0] = FakeInterfaceSpec(altSetting: 0);
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);

      expect(await iface.queryAltSetting(), 0);
      expect(iface.descriptor.alternateSetting, 0);

      await iface.setAltSetting(
        0,
      ); // The vector has only alt 0: idempotent write-back.
      expect(iface.descriptor.alternateSetting, 0);

      await iface.release();
      await handle.close();
    });

    test('setAltSetting 到描述符外之值：设备侧真值先行、descriptor 防御 StateError', () async {
      // The core does not pre-check against the descriptor tree (the
      // device-side result comes out first); after the write-back, the
      // descriptor getter throws StateError for a missing alt (a malformed
      // state — the fake writes back without validating).
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);

      await iface.setAltSetting(3);
      expect(() => iface.descriptor, throwsStateError);

      await iface.release();
      await handle.close();
    });

    test('release 后 alt setting 族与接口级 control 同步 StateError（§8.1）', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);
      await iface.release();

      expect(() => iface.queryAltSetting(), throwsStateError);
      expect(() => iface.setAltSetting(0), throwsStateError);
      expect(
        () => iface.controlTransferIn(_statusRequest, 2, timeout: null),
        throwsStateError,
      );

      await handle.close();
    });
  });

  group('setAltSetting 端点在用判定（0121：fail-fast 提前）', () {
    // The UVC vector's interface 1 has 12 alt settings: alt 0 has zero
    // endpoints, alt 1–11 each hold isoc endpoint 0x81 (isoc has no transfer
    // API, but endpoint() hands out a light view for any endpoint in the
    // descriptor — the predicate only cares that it was fetched).
    //
    // Why fail fast: after an alt switch, a stale endpoint object goes one
    // of two ways — same-number fork (alt 1 → 2: 0x81 still exists in the
    // new alt, so a later submit silently targets the new alt's 0x81, with
    // no error and already-wrong semantics — worse than a vague failure);
    // or missing-number fork (alt 1 → 0: the endpoint number disappears, so
    // a later submit fails late with a vague EINVAL/other).
    FakeDevice uvcDevice() => fakeDeviceFromVector(
      loadDescriptorVectors().singleWhere(
        (v) => v.name == 'golden-linux-bison-uvc-camera',
      ),
    );

    test('端点在手（无在飞）→ Busy：两分岔目标值一律拦', () async {
      final device = uvcDevice();
      device.interfaces[1] = FakeInterfaceSpec(altSetting: 1);
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(1);
      expect(await iface.queryAltSetting(), 1);

      final ep = iface.endpoint(0x81) as UsbInEndpoint;
      expect(ep.pending, 0, reason: '零在飞——Busy 唯一来源 = 端点在手');
      await expectLater(
        iface.setAltSetting(2),
        throwsA(isA<UsbBusyException>()),
        reason: '同号分岔（0x81 在 alt 2 仍在）——静默错路面，必拦',
      );
      await expectLater(
        iface.setAltSetting(0),
        throwsA(isA<UsbBusyException>()),
        reason: '异号分岔（alt 0 零端点）——推迟报错面，必拦',
      );
      await expectLater(
        iface.setAltSetting(1),
        throwsA(isA<UsbBusyException>()),
        reason: '同值幂等切换同样拒绝——判据不看目标值（nusb 位图同款）',
      );

      await iface.release();
      await handle.close();
    });

    test('端点不在手 → 放行（多次切换）；获取过即 sticky', () async {
      final device = uvcDevice();
      device.interfaces[1] = FakeInterfaceSpec(altSetting: 0);
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(1);

      // endpoint() never called: repeated switching is allowed, and the descriptor view follows the write-back.
      await iface.setAltSetting(11);
      expect(iface.descriptor.alternateSetting, 11);
      await iface.setAltSetting(0);
      expect(iface.descriptor.endpoints, isEmpty, reason: 'alt 0 零端点');
      await iface.setAltSetting(1);
      expect(iface.descriptor.alternateSetting, 1);

      // Fetched once = sticky for the interface's lifetime: Busy even with
      // zero in flight, with no clearing face (release + re-claim is the
      // way out, see the next case).
      final ep = iface.endpoint(0x81);
      expect(ep.endpointType, UsbEndpointType.isochronous);
      await expectLater(
        iface.setAltSetting(2),
        throwsA(isA<UsbBusyException>()),
      );
      await expectLater(
        iface.setAltSetting(0),
        throwsA(isA<UsbBusyException>()),
      );

      await iface.release();
      await handle.close();
    });

    test('release + 重新 claim = 解除路径：登记随接口对象清零', () async {
      final device = uvcDevice();
      device.interfaces[1] = FakeInterfaceSpec(altSetting: 1);
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(1);
      expect(
        await iface.queryAltSetting(),
        1,
      ); // The core view tracks the device-side alt.
      iface.endpoint(0x81);
      await expectLater(
        iface.setAltSetting(0),
        throwsA(isA<UsbBusyException>()),
      );

      await iface.release();
      final fresh = await handle.claimInterface(1);
      await fresh.setAltSetting(
        0,
      ); // Fresh object — the endpoint-in-hand registry is empty, so it passes.
      expect(fresh.descriptor.alternateSetting, 0);

      await fresh.release();
      await handle.close();
    });
  });
}
