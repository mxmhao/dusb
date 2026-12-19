// Public-API regression for reset / setConfiguration: distinct completion
// types (in-flight and new submits end as UsbTransferInvalidated,
// device-level operations as UsbHandleInvalidated — isomorphic to
// disconnection but never surfacing Disconnected), the Busy precondition
// on setConfiguration (system-level), the effect killing handle IO while
// scoping only to the handle and derived objects (cached getters keep
// working; snapshot sources carry no dead flag), the close obligation
// surviving, activeConfigurationNumber (one GET_CONFIGURATION at open,
// tolerated like nusb's guess_active_config), and multi-configuration
// claim unlocking.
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

/// Plain device (control transfers auto-succeed on the next turn).
FakeDevice _plainDevice({int nativeKey = 1}) =>
    fakeDeviceFromVector(_vector, nativeKey: nativeKey);

/// Held device (holdControlTransfers — the vehicle for scripting how
/// reset/setConfiguration settle in-flight control transfers).
FakeDevice _heldDevice({int nativeKey = 9}) => FakeDevice(
  info: demoAnchor(nativeKey: nativeKey).info,
  descriptors: {
    (1, 0): _vector.deviceDescriptor,
    for (final (i, cfg) in _vector.configurations.indexed) (2, i): cfg.$2,
  },
  strings: _vector.strings,
  holdControlTransfers: true,
);

Future<UsbDeviceHandle> _openSingle(FakeUsbBackend fake) async =>
    (await listDevices()).single.open();

// ----- Multi-configuration vector (device descriptor with bNumConfigurations = 2 plus two config blobs) -----

/// Clone of the device descriptor with bNumConfigurations (byte 17) set to [n].
Uint8List _deviceDescriptorWithConfigs(int n) {
  final out = Uint8List.fromList(_vector.deviceDescriptor);
  out[17] = n;
  return out;
}

/// Configuration 1 (cfgValue 1): interface 0 only (vendor-specific, no endpoints).
final Uint8List _configOne = Uint8List.fromList([
  9, 2, 18, 0, 1, 1, 0, 0x80, 50, // CONFIGURATION: wTotalLength 18, 1 interface
  9,
  4,
  0,
  0,
  0,
  0xff,
  0,
  0,
  0, //   interface 0 alt 0: vendor-specific, no endpoints
]);

/// Configuration 2 (cfgValue 2): interface 0 (CDC-data class, distinct from config 1) + interface 1.
final Uint8List _configTwo = Uint8List.fromList([
  9,
  2,
  27,
  0,
  2,
  2,
  0,
  0x80,
  50, // CONFIGURATION: wTotalLength 27, 2 interfaces
  9, 4, 0, 0, 0, 0x0a, 0, 0, 0, //   interface 0 alt 0: CDC-data, no endpoints
  9,
  4,
  1,
  0,
  0,
  0xff,
  0,
  0,
  0, //   interface 1 alt 0: vendor-specific, no endpoints
]);

/// Multi-configuration fake device (the current configuration is staged via
/// [activeConfiguration] — the GET_CONFIGURATION system answer source;
/// [hold] enables in-flight control completion scripting).
FakeDevice _multiConfigDevice({
  required int activeConfiguration,
  bool hold = false,
}) => FakeDevice(
  info: demoAnchor(nativeKey: 7).info,
  interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
  descriptors: {
    (1, 0): _deviceDescriptorWithConfigs(2),
    (2, 0): _configOne,
    (2, 1): _configTwo,
  },
  strings: _vector.strings,
  activeConfiguration: activeConfiguration,
  holdControlTransfers: hold,
);

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('activeConfigurationNumber（open 时 GET_CONFIGURATION）', () {
    test('单配置设备 = fake 系统应答（缺省 1）', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      expect(handle.activeConfigurationNumber, 1);
      await handle.close();
    });

    test('多配置设备按系统应答取值（= 2）', () async {
      final fake = FakeUsbBackend(
        devices: [_multiConfigDevice(activeConfiguration: 2)],
      );
      debugBackend = fake;
      final handle = await _openSingle(fake);
      expect(handle.activeConfigurationNumber, 2);
      await handle.close();
    });

    test('held 单配置：GET_CONFIGURATION 挂起 200ms 超时 → 回落描述符值'
        '（open 链兜底路径首次可测，0163）', () async {
      // The system state is deliberately 2: the direct answer (the fake's
      // pre-narrowing distortion) would give 2, while the timeout fallback
      // takes the descriptor's bConfigurationValue = 1 — the value split is
      // the behavior-level tell for which path ran, not a timing argument.
      final held = _heldDevice()..activeConfiguration = 2;
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final sw = Stopwatch()..start();
      final handle = await _openSingle(fake);
      sw.stop();
      expect(
        handle.activeConfigurationNumber,
        1,
        reason: '超时兜底 = 单配置 guess（nusb guess_active_config 容错等价物）',
      );
      expect(
        sw.elapsedMilliseconds,
        greaterThanOrEqualTo(190),
        reason:
            '兜底路径由 200ms 有界超时触发（handle.dart open 链硬限——'
            '「病态设备 open 慢 200ms」的代价上界活证）',
      );
      // The claim chain stays intact (the fallback value lands on config 1's interface face).
      final iface = await handle.claimInterface(0);
      await iface.release();
      await handle.close();
    });

    test('held 多配置：超时兜底 0 出场（无据可猜）+ 未配置无接口面 claim NotFound', () async {
      final held = _multiConfigDevice(activeConfiguration: 2, hold: true);
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      expect(
        handle.activeConfigurationNumber,
        0,
        reason:
            '多配置失败面 0 出场（unwrap_or(0) 同款——设备异常态 0 与'
            '真未配置不可分，文档如实）',
      );
      await expectLater(
        handle.claimInterface(0),
        throwsA(isA<UsbNotFoundException>()),
        reason: '未配置（0）无接口面——系统侧无接口服务（research §3.6-5）',
      );
      await handle.close();
    });
  });

  group('多配置 claim 解锁（当前配置判定）', () {
    test('active = 2：claim 接口 1 命中配置 2 的接口面', () async {
      final fake = FakeUsbBackend(
        devices: [_multiConfigDevice(activeConfiguration: 2)],
      );
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(1);
      expect(iface.interfaceNumber, 1);
      expect(iface.descriptor.interfaceClass, 0xff);
      // Interface 0's descriptor comes from config 2 (CDC-data), distinguishable from config 1's 0xff.
      final iface0 = await handle.claimInterface(0);
      expect(iface0.descriptor.interfaceClass, 0x0a);
      await iface.release();
      await iface0.release();
      await handle.close();
    });

    test('GET_CONFIGURATION 查询失败（STALL）：单配置回落描述符值、claim 链不断', () async {
      final device = _plainDevice()..configurationQueryFails = true;
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      // The fallback is the single configuration's bConfigurationValue
      // (the tolerated equivalent of nusb's guess_active_config: always
      // send the query, fall back on failure, keep the claim chain alive).
      expect(handle.activeConfigurationNumber, 1);
      final iface = await handle.claimInterface(0);
      expect(iface.interfaceNumber, 0);
      await iface.release();
      await handle.close();
    });

    test('active = 1：接口 1 不在当前配置 → NotFound', () async {
      final fake = FakeUsbBackend(
        devices: [_multiConfigDevice(activeConfiguration: 1)],
      );
      debugBackend = fake;
      final handle = await _openSingle(fake);
      await expectLater(
        handle.claimInterface(1),
        throwsA(isA<UsbNotFoundException>()),
      );
      await handle.close();
    });

    test('active = 0（未配置）：无接口面 → NotFound', () async {
      final fake = FakeUsbBackend(
        devices: [_multiConfigDevice(activeConfiguration: 0)],
      );
      debugBackend = fake;
      final handle = await _openSingle(fake);
      await expectLater(
        handle.claimInterface(0),
        throwsA(isA<UsbNotFoundException>()),
      );
      await handle.close();
    });
  });

  group('reset 收尾（§3.1.8）：类型分立、绝不挂死', () {
    test('生效即句柄废 IO：设备级操作以 HandleInvalidated（非 Disconnected）终结', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      await handle.reset();

      final invalid = isA<UsbHandleInvalidatedException>();
      await expectLater(
        handle.controlTransferIn(_statusRequest, 2, timeout: null),
        throwsA(invalid),
      );
      await expectLater(handle.claimInterface(0), throwsA(invalid));
      await expectLater(
        handle.getDescriptor(descriptorType: 1, descriptorIndex: 0),
        throwsA(invalid),
      );
      await expectLater(handle.getStringDescriptor(1), throwsA(invalid));
      await expectLater(handle.reset(), throwsA(invalid));
      await expectLater(handle.setConfiguration(1), throwsA(invalid));

      // Type-separation assertion face: no Disconnected anywhere in the
      // family — reset is self-induced and the device is physically present.
      await expectLater(
        handle.controlTransferIn(_statusRequest, 2, timeout: null),
        throwsA(
          isA<UsbHandleInvalidatedException>().having(
            (e) => e,
            '类型',
            isNot(isA<UsbDisconnectedException>()),
          ),
        ),
      );
      await handle.close(); // The close obligation still applies.
    });

    test('在飞控制传输以 TransferInvalidated（非 Disconnected）终结', () async {
      final fake = FakeUsbBackend(devices: [_heldDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
      final resetting = handle.reset();
      await expectLater(
        ctrl,
        throwsA(
          isA<UsbTransferInvalidatedException>().having(
            (e) => e,
            '类型分立（0072）',
            isNot(isA<UsbTransferDisconnectedException>()),
          ),
        ),
      );
      await resetting;
      await handle.close();
    });

    test('接口随句柄死：submit 家族 Invalidated、接口级操作 HandleInvalidated、'
        'release 幂等、缓存 getter 照常', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);
      // Golden vector: interface 0 bulk IN 0x81 (the endpoint view is taken
      // before reset — endpoint() does no IO; it is only the submit entry).
      final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
      await handle.reset();

      // The submit family (no transfer plane yet — the frozen path is the
      // completion face): settled as Invalidated from the completion side,
      // with the same type separation.
      await expectLater(
        endpoint.read(64),
        throwsA(isA<UsbTransferInvalidatedException>()),
      );
      // Interface-level control and the alt-setting family are device-level operations (ep0 route).
      await expectLater(
        iface.controlTransferIn(_statusRequest, 2, timeout: null),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
      await expectLater(
        iface.queryAltSetting(),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
      // The release path is unobstructed: release succeeds idempotently.
      await iface.release();
      // Cached getters keep working (what dies is IO, not the snapshot
      // data). Value assertions: the former isNotNull/>=0/isA trio was
      // always true — zero discriminating power; a reset that wrongly
      // dead-flagged the snapshot layer would not have gone red.
      expect(iface.interfaceNumber, 0);
      expect(handle.deviceDescriptor.vendorId, 0x1234);
      expect(handle.activeConfigurationNumber, 1);
      // claimed snapshot status quo: an interface killed by reset takes the
      // idempotent short-circuit on release (the system-side interface is
      // already gone with re-enumeration, nothing to return), the _claims
      // ledger is not rolled back, and the dead interface object stays in
      // the snapshot. Pin that status quo (identical object, always one).
      expect(handle.claimedInterfaces, hasLength(1));
      expect(identical(handle.claimedInterfaces.single, iface), isTrue);
      await handle.close();
    });

    test('invalidated 门全成员扫（测试审查批——13 门此前仅钉 5）', () async {
      // Every _invalidatedError site in handle.dart: earlier tests covered
      // only queryAltSetting / controlTransferIn / getStringDescriptor /
      // claim / reset / setConfiguration; this test adds the remaining
      // members (all called after reset has taken effect — every one must
      // be a UsbHandleInvalidated Future error).
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);
      final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
      await handle.reset();

      // Four handle-level members.
      await expectLater(
        handle.detachKernelDriver(0),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: 'detachKernelDriver invalidated 门',
      );
      await expectLater(
        handle.attachKernelDriver(0),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: 'attachKernelDriver invalidated 门',
      );
      await expectLater(
        handle.getStringDescriptorSupportedLanguages(timeout: null),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: 'getStringDescriptorSupportedLanguages invalidated 门',
      );
      await expectLater(
        handle.controlTransferOut(_statusRequest, timeout: null),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: '句柄级 controlTransferOut invalidated 门',
      );
      await expectLater(
        handle.detachAndClaimInterface(0),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: 'detachAndClaimInterface invalidated 门',
      );
      // Two interface-level members + endpoint clearHalt.
      await expectLater(
        iface.setAltSetting(0),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: '接口级 setAltSetting invalidated 门',
      );
      await expectLater(
        iface.controlTransferOut(_statusRequest, timeout: null),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: '接口级 controlTransferOut invalidated 门',
      );
      await expectLater(
        endpoint.clearHalt(),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: 'clearHalt invalidated 门',
      );
      await handle.close();
    });

    test('close 仍可调且必须调（§8.3 回收义务不废）；close 后终态优先'
        '（同步 StateError）', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      await handle.reset();
      await handle.close();
      // The close end-state wins over invalidated (synchronous StateError for non-transfer use).
      expect(() => handle.reset(), throwsStateError);
      expect(() => handle.setConfiguration(1), throwsStateError);
      expect(() => handle.activeConfigurationNumber, throwsStateError);
    });

    group('死态格矩阵缺格（0173——冲突组合格 invalidated+closed 接口面首钉）', () {
      // Matrix inventory: the pure states (released / closed / invalidated)
      // are covered by the handle_chain_test groups and the reset group
      // above; the combination cell (reset then close) was pinned on the
      // handle face only (the three assertions in the test above) — the
      // interface face (release / submit / cached getters / control family
      // / stream subscription) was fully missing. This group fills it and
      // pins the behavior baseline for the two ranking disagreements.
      test('冲突组合：release 抛 StateError（owner 死第一）、submit 以 '
          'Invalidated（文案面 invalidated 第一）——两排名分歧的活证', () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
        await handle.reset();
        await handle.close();

        // release: dead-owner-first (synchronous StateError) — the same
        // object that succeeds idempotently in the pure-invalidated state
        // flips face when the death causes combine; no single total
        // ordering satisfies both sides, and the behavior is pinned here.
        expect(() => iface.release(), throwsStateError);
        // The submit family: Invalidated type with the invalidated wording
        // (not close's Cancelled / "handle closed" message) — the other
        // side of the ranking.
        await expectLater(
          endpoint.read(64),
          throwsA(
            isA<UsbTransferInvalidatedException>().having(
              (e) => e.message,
              'message',
              contains('reset/setConfiguration'),
            ),
          ),
        );
      });

      test('冲突组合：缓存 getter 与接口级 control 族同步 StateError'
          '（guard 先拦 owner 死——非 HandleInvalidated 异步通道）', () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        await handle.reset();
        await handle.close();

        // Cached getters: dead with the owner in the combination (contrast
        // the pure-invalidated case where they keep working).
        expect(() => iface.interfaceNumber, throwsStateError);
        expect(() => iface.descriptor, throwsStateError);
        // control / alt family: the guard intercepts dead-owner before the
        // invalidated channel — synchronous StateError, not the
        // HandleInvalidated Future error of the pure-invalidated state.
        expect(
          () => iface.controlTransferIn(_statusRequest, 2, timeout: null),
          throwsStateError,
        );
        expect(() => iface.queryAltSetting(), throwsStateError);
      });

      test('冲突组合 mid-close 窗口（reset 后 close 不 await）：活读 _closed '
          '同判据（0173——派生视图必须活读、不得 kill 时点落字段）', () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
        await handle.reset();

        final closing = handle.close(); // Not awaited — _closed is set in the
        // synchronous section while _killByOwnerClose runs only after close's
        // first await (the mid-close window). Calls arriving inside the window
        // see the same verdict as the end state: live-read _closed timing.
        expect(() => iface.release(), throwsStateError);
        await expectLater(
          endpoint.read(64),
          throwsA(isA<UsbTransferInvalidatedException>()),
        );
        expect(() => iface.interfaceNumber, throwsStateError);
        await closing;
      });

      test('invalidated 纯态 stream 新订阅：Invalidated 错误流 + '
          'setNumTransfers StateError（0169 冻结流 × invalidated 死因格）', () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
        await handle.reset();

        final errors = <Object>[];
        final s = endpoint.stream();
        final sub = s.listen((_) {}, onError: errors.add);
        await Future<void>.delayed(Duration.zero);
        expect(errors.single, isA<UsbTransferInvalidatedException>());
        expect(
          () => s.setNumTransfers(2),
          throwsStateError,
          reason: '冻结流恒 StateError（0169）——invalidated 死因同规',
        );
        await sub.cancel();
        await handle.close();
      });

      test(
        'closed 态 stream 新订阅：Cancelled 错误流 + setNumTransfers '
        'StateError（released 形态对称格——stream_sink_test 仅钉 release 死因）',
        () async {
          final fake = FakeUsbBackend(devices: [_plainDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);
          final iface = await handle.claimInterface(0);
          final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
          await handle.close();

          final errors = <Object>[];
          final s = endpoint.stream();
          final sub = s.listen((_) {}, onError: errors.add);
          await Future<void>.delayed(Duration.zero);
          expect(errors.single, isA<UsbTransferCancelledException>());
          expect(() => s.setNumTransfers(2), throwsStateError);
          await sub.cancel();
        },
      );
    });
  });

  group('setConfiguration（§3.1.16）', () {
    test('前置违反：已 claim → Busy（系统级，0073-C1）', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      final iface = await handle.claimInterface(0);
      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbBusyException>()),
      );
      // The precondition violation does not take effect: the handle is not killed (iface still usable).
      expect(iface.interfaceNumber, 0);
      await iface.release();
      await handle.close();
    });

    test('前置违反：非独占（同设备其他句柄在场）→ Busy；独占恢复后放行', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final devices = await listDevices();
      final handle = await devices.single.open();
      final other = await devices.single
          .open(); // Second handle on the same device (the non-exclusive face).
      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbBusyException>()),
      );
      expect(handle.activeConfigurationNumber, 1); // Not in effect.
      await other.close(); // The other handle exits → exclusivity restored.
      await handle.setConfiguration(1); // Allowed through.
      await handle.close();
    });

    test('配置号不存在 → NotFound（fake 系统侧存在性按描述符表）', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      await expectLater(
        handle.setConfiguration(0x7f),
        throwsA(isA<UsbNotFoundException>()),
      );
      expect(handle.activeConfigurationNumber, 1); // Not in effect.
      await handle.close();
    });

    test('参数域：configurationValue 0–0xff 之外同步 ArgumentError', () async {
      final fake = FakeUsbBackend(devices: [_plainDevice()]);
      debugBackend = fake;
      final handle = await _openSingle(fake);
      expect(() => handle.setConfiguration(-1), throwsArgumentError);
      expect(() => handle.setConfiguration(0x100), throwsArgumentError);
      // 0 and 0xff are legal domain values (0 = unconfigured — the
      // semantics are the system's); actually applying one would kill the
      // handle, which is out of scope for this argument-domain case.
      await handle.close();
    });

    test('生效：activeConfigurationNumber 回写 + 句柄废 IO（HandleInvalidated）'
        ' + 在飞控制传输 TransferInvalidated', () async {
      final fake = FakeUsbBackend(
        devices: [_multiConfigDevice(activeConfiguration: 1, hold: true)],
      );
      debugBackend = fake;
      final handle = await _openSingle(fake);
      // Held multi-config: the open chain's GET_CONFIGURATION hangs into
      // the 200ms timeout → fallback 0. The focus here is the effect's
      // write-back; the initial fallback value does not affect the
      // assertions.
      expect(handle.activeConfigurationNumber, 0);
      final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
      final reconfiguring = handle.setConfiguration(2);
      await expectLater(ctrl, throwsA(isA<UsbTransferInvalidatedException>()));
      await reconfiguring;
      expect(
        handle.activeConfigurationNumber,
        2,
      ); // Effect writes the cache back.
      await expectLater(
        handle.controlTransferIn(_statusRequest, 2, timeout: null),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
      await handle.close(); // The close obligation survives.
    });
  });
}
