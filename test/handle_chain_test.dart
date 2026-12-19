// Public-API regression for the handle chain: the claim object chain, the
// release/close two-level explicit contract (frozen at initiation,
// idempotent), the close disposal order, the unopened-device
// query*String three states, and claim conflicts.
//
// Everything goes through the public API with a fake backend injected;
// contract-layer behavior is covered by fake_backend_test — this file is
// the core-orchestration regression. Each case resets the backend on
// setup and teardown.
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

/// Fetch a single vector by its in-file name (the stable anchor test names refer to).
DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Two-interface config blob (interface 0 with no endpoints, interface 1
/// with bulk IN 0x81 + bulk OUT 0x02 — for claim/release interactions on
/// a multi-interface device; the device descriptor keeps the vector bytes).
final Uint8List _twoInterfaceConfig = Uint8List.fromList([
  9,
  2,
  41,
  0,
  2,
  1,
  0,
  0x80,
  50, // CONFIGURATION: wTotalLength 41, 2 interfaces
  9,
  4,
  0,
  0,
  0,
  0xff,
  0,
  0,
  0, //   interface 0 alt 0: vendor-specific, no endpoints
  9, 4, 1, 0, 2, 0xff, 0, 0, 0, //   interface 1 alt 0: two endpoints
  7, 5, 0x81, 2, 0x00, 2, 0, //     bulk IN 0x81, mps 512
  7, 5, 0x02, 2, 0x00, 2, 0, //     bulk OUT 0x02, mps 512
]);

/// Two-interface fake device (descriptor tree and interface registry
/// aligned — the fake's contract: the interfaces table must mirror the
/// descriptor tree; interface existence is the backend's call).
FakeDevice _twoInterfaceDevice({int nativeKey = 5}) {
  final v = _vector('golden-winusb-demo-device');
  return FakeDevice(
    info: demoAnchor(nativeKey: nativeKey).info,
    interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
    descriptors: {(1, 0): v.deviceDescriptor, (2, 0): _twoInterfaceConfig},
    strings: v.strings,
  );
}

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('claim 对象链（正常路径 + 端点视图）', () {
    test('claim → UsbInterface → endpoint：字段逐项 + claimedInterfaces', () async {
      final v = _vector('golden-winusb-demo-device');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

      final d = (await listDevices()).single;
      final handle = await d.open();
      final iface = await handle.claimInterface(0);

      expect(iface.interfaceNumber, 0);
      expect(iface.descriptor.interfaceClass, 0xff);
      expect(iface.descriptor.endpoints, hasLength(2));
      expect(iface.altSettings, hasLength(1));
      expect(iface.altSettings.single.alternateSetting, 0);
      expect(handle.claimedInterfaces, [iface]);

      final inEp = iface.endpoint(0x81);
      expect(inEp, isA<UsbInEndpoint>());
      expect(inEp.endpointAddress, 0x81);
      expect(inEp.endpointType, UsbEndpointType.bulk);
      expect(inEp.maxPacketSize, 512);
      expect(inEp.pending, 0, reason: '登记簿空表恒 0（11 号票传输面已落）');

      final outEp = iface.endpoint(0x02);
      expect(outEp, isA<UsbOutEndpoint>());
      expect(outEp.endpointAddress, 0x02);
      expect(outEp.endpointType, UsbEndpointType.bulk);

      await iface.release();
      await handle.close();
    });

    test('endpoint()：无此地址 NotFound；同号仅他方向 = 方向冲突参数错误', () async {
      final v = _vector('golden-winusb-demo-device');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

      final iface = await (await (await listDevices()).single.open())
          .claimInterface(0);

      // Endpoint numbers 1/2 each have exactly one direction (0x81 IN / 0x02 OUT).
      expect(
        () => iface.endpoint(0x82),
        throwsA(isA<ArgumentError>()),
        reason: '端点 2 只有 OUT——0x82 方向与描述符冲突（参数错误）',
      );
      expect(
        () => iface.endpoint(0x01),
        throwsA(isA<ArgumentError>()),
        reason: '端点 1 只有 IN——0x01 方向与描述符冲突（参数错误）',
      );
      expect(
        () => iface.endpoint(0x03),
        throwsA(isA<UsbNotFoundException>()),
        reason: '端点号 3 任意方向均不存在',
      );
      expect(() => iface.endpoint(0x00), throwsArgumentError);
      expect(() => iface.endpoint(0x91), throwsArgumentError, reason: '保留位');
    });

    test(
      'detachAndClaimInterface：非 Linux 等同 claimInterface（no-op detach）',
      () async {
        debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

        final handle = await (await listDevices()).single.open();
        final iface = await handle.detachAndClaimInterface(1);
        expect(iface.interfaceNumber, 1);
        expect(handle.claimedInterfaces, [iface]);
        expect(iface.endpoint(0x81), isA<UsbInEndpoint>());

        await iface.release();
        await handle.close();
      },
    );

    test('重复 claim 同号 → UsbBusyException（0098 防泄漏——「自持」不分）', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      await handle.claimInterface(0);
      await expectLater(
        handle.claimInterface(0),
        throwsA(isA<UsbBusyException>()),
      );
      // Other numbers are unaffected.
      await handle.claimInterface(1);

      await handle.close();
    });

    test('claim 冲突与不存在（§3.1.6 公开面）：busy / 未注册接口号', () async {
      final v = _vector('golden-winusb-demo-device');
      final device = fakeDeviceFromVector(v);
      device.interfaces[0] = FakeInterfaceSpec(claim: FakeClaimBehavior.busy);
      debugBackend = FakeUsbBackend(devices: [device]);

      final handle = await (await listDevices()).single.open();
      await expectLater(
        handle.claimInterface(0),
        throwsA(isA<UsbBusyException>()),
      );
      await expectLater(
        handle.claimInterface(5),
        throwsA(isA<UsbNotFoundException>()),
      );
      await handle.close();
    });

    test('多接口设备：release 一口后他口照常、重新 claim 同号新对象', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface0a = await handle.claimInterface(0);
      final iface1 = await handle.claimInterface(1);
      await iface0a.release();

      expect(handle.claimedInterfaces, [iface1], reason: 'release 自移除');
      final iface0b = await handle.claimInterface(0);
      expect(
        identical(iface0b, iface0a),
        isFalse,
        reason: '重新 claim 返回新对象（§8.1）',
      );
      expect(handle.claimedInterfaces, containsAll([iface0b, iface1]));

      await handle.close();
    });

    test('设备拔出后 claim：Disconnected 兜底', () async {
      final device = _twoInterfaceDevice();
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;

      final handle = await (await listDevices()).single.open();
      fake.unplug(device);
      await expectLater(
        handle.claimInterface(0),
        throwsA(isA<UsbDisconnectedException>()),
      );
    });
  });

  group('release 生命周期（async-semantics §8.1 / 剧本 §3.1.13·§3.1.14）', () {
    test('release 发起即冻结：release() 未 await 时窗口内到达的调用同规'
        '（mid-release，§8.1 归还中与已归还同规——测试审查批）', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(1);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;

      final releasing = iface
          .release(); // Not awaited — _released is set in the synchronous section.
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
        reason: '归还中窗口内到达的 submit：Cancelled 模拟完成（§3.1.14）',
      );
      expect(
        () => iface.endpoint(0x81),
        throwsStateError,
        reason: '归还中窗口内非传输使用：同步 StateError（§3.1.14）',
      );
      expect(
        () => inEp.allocateBuffer(64),
        throwsStateError,
        reason: '端点随接口死：非传输成员同款（§8.1）',
      );
      await releasing;
      // Same rules after the return completes (contrast half).
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
    });

    test('open 链描述符树畸形：dispose 收尸 + Unknown 包装（0156 分侧对位的'
        ' open 链半边——测试审查批）', () async {
      // The open chain's FormatException wrapping had zero coverage before
      // — a malformed config blob is injected (wTotalLength aligned so the
      // rejection lands on the target branch); assert UsbUnknownException
      // (the library-side counterpart of the enumeration side's
      // Error(Other)).
      final v = _vector('golden-winusb-demo-device');
      final malformedConfig = Uint8List.fromList([
        9, 2, 10, 0, 1, 1, 0, 0x80, 0x19,
        9, // Trailing byte: incomplete sub-descriptor header.
      ]);
      final device = FakeDevice(
        info: demoAnchor(nativeKey: 7).info,
        descriptors: {(1, 0): v.deviceDescriptor, (2, 0): malformedConfig},
        strings: v.strings,
      );
      debugBackend = FakeUsbBackend(devices: [device]);

      final usbDevice = (await listDevices()).single;
      await expectLater(
        usbDevice.open(),
        throwsA(
          isA<UsbUnknownException>().having(
            (e) => e.message,
            'message',
            contains('畸形'),
          ),
        ),
      );
      // Cleanup face: open failure disposes immediately — no open-handle ledger residue in the fake.
      expect(
        device.openedHandles,
        isEmpty,
        reason: 'backendHandle.dispose 已收尸',
      );
    });

    test('release：归还 + claimedInterfaces 更新 + 二次 release 幂等不抛', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(0);
      await iface.release();

      expect(handle.claimedInterfaces, isEmpty);
      // Idempotent: a second release returns a completed Future without
      // throwing — it must not displace an in-flight original exception
      // from a finally block.
      await iface.release();
      await handle.close();
    });

    test(
      'release 后 dead 一切非传输访问同步 StateError（§8.1——含缓存 getter，0102）',
      () async {
        debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

        final handle = await (await listDevices()).single.open();
        final iface = await handle.claimInterface(1);
        final ep = iface.endpoint(0x81);
        await iface.release();

        expect(() => iface.descriptor, throwsStateError);
        expect(() => iface.altSettings, throwsStateError);
        expect(() => iface.interfaceNumber, throwsStateError);
        expect(() => iface.endpoint(0x81), throwsStateError);
        // The endpoint dies with the interface: same for non-transfer members.
        expect(() => ep.endpointAddress, throwsStateError);
        expect(() => ep.maxPacketSize, throwsStateError);
        expect(() => ep.allocateBuffer(64), throwsStateError);
      },
    );

    test('release 后 submit 家族不进系统、完成侧以 Cancelled 模拟终结（§3.1.14）', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(1);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;
      final outEp = iface.endpoint(0x02) as UsbOutEndpoint;
      await iface.release();

      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        inEp.read(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        outEp.write(Uint8List(512)),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        outEp.submitZlp(),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      // A newly subscribed stream joins the family: error-closed at subscription.
      final events = <Object>[];
      inEp.stream().listen(events.add, onError: events.add);
      await pumpEventQueue();
      expect(events.single, isA<UsbTransferCancelledException>());
    });

    test('release 后句柄仍活：close 可调且必须调（两级显式契约）', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(0);
      await iface.release();

      expect(handle.claimedInterfaces, isEmpty);
      await handle
          .close(); // release does not replace close (pool/system handle reclamation belongs to close).
    });
  });

  group('close 生命周期（async-semantics §8.2 / 剧本 §3.1.7·§3.1.14）', () {
    test('close：幂等（二次不抛）+ 已 claim 接口随之死', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(1);
      await handle.close();

      await handle.close(); // Idempotent.
      // The interface dies with the handle: non-transfer access StateError; release is a device-level operation — same.
      expect(() => iface.descriptor, throwsStateError);
      expect(() => iface.release(), throwsStateError);
    });

    test('close 后非传输使用同步 StateError（设备级操作族 + 同步成员）', () async {
      final v = _vector('golden-winusb-demo-device');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

      final handle = await (await listDevices()).single.open();
      await handle.claimInterface(0);
      await handle.close();

      expect(() => handle.claimInterface(0), throwsStateError);
      expect(() => handle.detachAndClaimInterface(0), throwsStateError);
      expect(() => handle.claimedInterfaces, throwsStateError);
      expect(
        () => handle.getDescriptor(descriptorType: 2, descriptorIndex: 0),
        throwsStateError,
      );
      expect(() => handle.getStringDescriptor(1), throwsStateError);
      expect(() => handle.detachKernelDriver(0), throwsStateError);
      expect(() => handle.attachKernelDriver(0), throwsStateError);
      // The frozen guard on the transfer-family members takes precedence
      // over any later placeholder (StateError here, not an
      // UnimplementedError).
      expect(() => handle.reset(), throwsStateError);
      expect(() => handle.setConfiguration(1), throwsStateError);
      expect(
        () => handle.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0,
          ),
          2,
          timeout: null,
        ),
        throwsStateError,
      );
      expect(() => handle.allocateBuffer(64), throwsStateError);
      expect(() => handle.bufferStats, throwsStateError);
      // Cached getters follow the same "dead throws on everything" rule.
      expect(() => handle.deviceDescriptor, throwsStateError);
      expect(() => handle.configurations, throwsStateError);
      expect(() => handle.activeConfigurationNumber, throwsStateError);
    });

    test('detach/attach 转发后端（0107 接线）', () async {
      final v = _vector('golden-winusb-demo-device');
      final fakeDev = fakeDeviceFromVector(v);
      debugBackend = FakeUsbBackend(devices: [fakeDev]);

      final handle = await (await listDevices()).single.open();
      await handle.detachKernelDriver(1);
      await handle.attachKernelDriver(1);

      expect(fakeDev.openedHandles.single.driverCalls, [
        ('detach', 1),
        ('attach', 1),
      ], reason: '公开面到达后端（Linux 实义转发面；fake 记录面）');
      await handle.close();
    });

    test('close 后端点 submit 家族以 Cancelled 模拟终结（不进系统）', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(1);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;
      await handle.close();

      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        inEp.read(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
    });

    test('close 发起即冻结：close() 未 await 时窗口内到达的调用同规（mid-close）', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(1);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;

      final closing = handle
          .close(); // Not awaited — the freeze takes effect at initiation (synchronous section).
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      expect(() => handle.claimInterface(0), throwsStateError);
      await closing;
    });
  });

  group('未打开设备 query*String 三态（剧本 §3.1.4）', () {
    test('有效：金向量三串命中（临时 open + ep0 通道）', () async {
      final v = _vector('golden-usb-flash-datatraveler-3.0');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

      final d = (await listDevices()).single;
      expect(await d.queryManufacturerString(), 'Kingston');
      expect(await d.queryProductString(), 'DataTraveler 3.0');
      expect(await d.querySerialNumberString(), 'E0D55EA57B7B5B16');
    });

    test('无字符串索引：iXxx = 0 → null（不查询）', () async {
      final v = _vector('synthetic-device-no-string-indices');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

      final d = (await listDevices()).single;
      expect(await d.queryManufacturerString(), isNull);
      expect(await d.queryProductString(), isNull);
      expect(await d.querySerialNumberString(), isNull);
    });

    test('读取失败：索引在、串缺失 → 异常透传（有效索引同设备仍命中）', () async {
      final v = _vector('golden-winusb-demo-device');
      final patched = Uint8List.fromList(v.deviceDescriptor)
        ..[14] = 9; // iManufacturer points at out-of-table index 9.
      debugBackend = FakeUsbBackend(
        devices: [
          FakeDevice(
            info: demoAnchor(nativeKey: 6).info,
            descriptors: {(1, 0): patched, (2, 0): v.configurations.single.$2},
            strings: v.strings, // Has 1/2/3, no 9.
          ),
        ],
      );

      final d = (await listDevices()).single;
      await expectLater(
        d.queryManufacturerString(),
        throwsA(isA<UsbStallException>()),
      );
      expect(await d.queryProductString(), 'WinUSB Demo Device');
    });

    test('查询中设备拔出：Disconnected 兜底', () async {
      final device = fakeDeviceFromVector(
        _vector('golden-usb-flash-datatraveler-3.0'),
      );
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;

      final d = (await listDevices()).single;
      fake.unplug(device);
      await expectLater(
        d.queryManufacturerString(),
        throwsA(isA<UsbDisconnectedException>()),
      );
    });
  });

  group('句柄侧字符串读取畸形包装（0146 立桶 → 0156 句柄侧分型）', () {
    // Same injection technique as the query-side S5 group: malformed
    // answers are injected as raw (3, index) bytes. The handle's two read
    // paths surface malformed answers as UsbInvalidDescriptorException (a
    // direct UsbException subtype); the query family and the open chain
    // keep surfacing them as Unknown. The message carries the segment
    // name; transfer outcomes (STALL / Disconnected) do not pass through
    // this wrapper.

    test(
      'getStringDescriptor：畸形 string 应答 → UsbInvalidDescriptorException（0156 换型）',
      () async {
        final v = _vector('golden-usb-flash-datatraveler-3.0');
        debugBackend = FakeUsbBackend(
          devices: [
            FakeDevice(
              info: demoAnchor(nativeKey: 7).info,
              descriptors: {
                (1, 0): v.deviceDescriptor,
                (2, 0): v
                    .configurations
                    .single
                    .$2, // The open flow's descriptor tree stays valid.
                (3, 1): Uint8List.fromList([0x02, 0x01]), // Type not 3 (0x01).
              },
              strings: v.strings,
            ),
          ],
        );

        final handle = await (await listDevices()).single.open();
        await expectLater(
          handle.getStringDescriptor(1),
          throwsA(
            isA<UsbInvalidDescriptorException>().having(
              (e) => e.message,
              'message',
              contains('字符串描述符'),
            ),
          ),
        );
        await handle.close();
      },
    );

    test(
      'getStringDescriptorSupportedLanguages：畸形 LANGID 应答 → UsbInvalidDescriptorException',
      () async {
        final v = _vector('golden-usb-flash-datatraveler-3.0');
        debugBackend = FakeUsbBackend(
          devices: [
            FakeDevice(
              info: demoAnchor(nativeKey: 8).info,
              descriptors: {
                (1, 0): v.deviceDescriptor,
                (2, 0): v.configurations.single.$2,
                (3, 0): Uint8List.fromList([
                  0x02,
                  0x02,
                ]), // LANGID answer with type not 3.
              },
              strings: v.strings,
            ),
          ],
        );

        final handle = await (await listDevices()).single.open();
        await expectLater(
          handle.getStringDescriptorSupportedLanguages(),
          throwsA(
            isA<UsbInvalidDescriptorException>().having(
              (e) => e.message,
              'message',
              contains('LANGID'),
            ),
          ),
        );
        await handle.close();
      },
    );

    test('0156 分型直系：句柄畸形被 UsbException 接住、不被 UsbUnknownException 接住', () async {
      // Behavior-level reverse assertion: a change in the catch face is
      // the breaking-change pin — on UsbUnknownException no longer
      // intercepts (not its subtype after the retype), on UsbException
      // still catches, and the runtime type is exactly the new type.
      final v = _vector('golden-usb-flash-datatraveler-3.0');
      debugBackend = FakeUsbBackend(
        devices: [
          FakeDevice(
            info: demoAnchor(nativeKey: 9).info,
            descriptors: {
              (1, 0): v.deviceDescriptor,
              (2, 0): v.configurations.single.$2,
              (3, 1): Uint8List.fromList([
                0x02,
                0x01,
              ]), // Same injection as above: type not 3.
            },
            strings: v.strings,
          ),
        ],
      );

      final handle = await (await listDevices()).single.open();
      Object? caught;
      try {
        await handle.getStringDescriptor(1);
        fail('畸形应答必以 Future 错误终结');
      } on UsbUnknownException {
        fail('0156 换型后句柄畸形不再入 Unknown 桶（未发布窗口合法破坏）');
      } on UsbException catch (e) {
        caught = e;
      }
      expect(caught, isA<UsbInvalidDescriptorException>());
      await handle.close();
    });
  });
}
