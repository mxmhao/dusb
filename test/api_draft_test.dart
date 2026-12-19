// Public-entry wiring regression for listDevices(): snapshot mapping through
// the injected fake, the permission-denied path, and the minimal object
// chain (open → descriptor tree → strings).
//
// Backend-seam state is isolated per test case as in backend_seam_test:
// package:test runs sequentially in one isolate, and resetBackend runs
// before and after each case.
import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  test('listDevices：fake 快照映射为公开 UsbDevice 视图（字段逐项）', () async {
    final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
    final device = fakeDeviceFromVector(v);
    debugBackend = FakeUsbBackend(devices: [device]);

    final devices = await listDevices();
    expect(devices, hasLength(1));
    final d = devices.single;
    expect(d.vendorId, 0x0951);
    expect(d.productId, 0x1666);
    expect(d.deviceAddress, 2);
    expect(d.usbVersion, 0x0210);
    expect(d.deviceVersion, 0x0100);
    expect(d.speed, UsbSpeed.high);
    expect(d.manufacturer, 'Kingston');
    expect(d.product, 'DataTraveler 3.0');
    expect(d.serialNumber, 'E0D55EA57B7B5B16');
    expect(d.driver, isNull, reason: 'macOS/Linux 恒 null（平台矩阵）');
    expect(d.id.portChain, [20, 1]);

    // Identity: the same BackendDeviceId compares equal (session-scoped
    // equality semantics on the public face).
    expect(d.id, d.id);
    expect(d.id.hashCode, d.id.hashCode);
  });

  test('listDevices：接口摘要随视图供给（OS 缓存，无 IO）', () async {
    final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
    debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

    final d = (await listDevices()).single;
    expect(d.interfaces, isEmpty, reason: 'fake 缺省无接口摘要数据');
  });

  group('惰性源三字段（0108：快照 null → 首访直读 + memoize）', () {
    test('快照非空直用——不触惰性源（快照即权威）', () async {
      final lazy = FakeLazySource(
        manufacturer: () => 'LazyMfg',
        serialNumber: () => 'LazySer',
        interfaces: () => const [
          UsbInterfaceSummary(
            interfaceNumber: 9,
            interfaceClass: 9,
            interfaceSubclass: 9,
            interfaceProtocol: 9,
          ),
        ],
      );
      debugBackend = FakeUsbBackend(
        devices: [
          lazyAnchor(
            lazy,
            serialNumber: 'SnapSer',
            manufacturer: 'SnapMfg',
            interfaces: const [
              UsbInterfaceSummary(
                interfaceNumber: 0,
                interfaceClass: 8,
                interfaceSubclass: 6,
                interfaceProtocol: 0x50,
              ),
            ],
          ),
        ],
      );

      final d = (await listDevices()).single;
      expect(d.serialNumber, 'SnapSer');
      expect(d.manufacturer, 'SnapMfg');
      expect(d.interfaces.single.interfaceClass, 8);
      expect(lazy.serialNumberCalls, 0, reason: '快照非空不触源');
      expect(lazy.manufacturerCalls, 0);
      expect(lazy.interfacesCalls, 0, reason: '接口表非空同样不触源');
    });

    test('快照 null → 惰性首访恰一次（memoize 含 null 不重试）', () async {
      final lazy = FakeLazySource(
        manufacturer: () => 'LazyMfg',
        serialNumber: () => null, // eager read failed, lazy source fails too
      );
      debugBackend = FakeUsbBackend(devices: [lazyAnchor(lazy)]);

      final d = (await listDevices()).single;
      expect(d.manufacturer, 'LazyMfg');
      expect(d.manufacturer, 'LazyMfg'); // second read hits the memoized value
      expect(lazy.manufacturerCalls, 1);
      expect(d.serialNumber, isNull);
      expect(d.serialNumber, isNull);
      expect(lazy.serialNumberCalls, 1, reason: 'null 也 memoize——不重试');
    });

    test('interfaces：源 null / 无源 → 维持空表不抛', () async {
      debugBackend = FakeUsbBackend(
        devices: [
          lazyAnchor(FakeLazySource()), // source present, interfaces fn null
          lazyAnchor(null), // macOS/Linux shape: no lazy source at all
        ],
      );

      final devices = await listDevices();
      expect(devices, hasLength(2));
      for (final d in devices) {
        expect(d.interfaces, isEmpty);
        expect(d.manufacturer, isNull);
        expect(d.serialNumber, isNull);
      }
    });

    test('拔出后 getter null 兜底（已缓存 / 未缓存两态，0108 契约）', () async {
      final fake = FakeUsbBackend();
      late final FakeDevice device;
      // The source closure captures the device itself (after unplug the
      // device is gone from fake.devices, so a back-lookup would throw);
      // isGone stands in for "direct read failed" (a real source returns
      // null when the hub ioctl fails).
      final lazy = FakeLazySource(
        manufacturer: () => device.isGone ? null : 'LazyMfg',
      );
      device = lazyAnchor(lazy);
      fake.devices.add(device);
      debugBackend = fake;

      final cached = (await listDevices()).single;
      expect(cached.manufacturer, 'LazyMfg'); // memoized value holds
      final fresh = (await listDevices()).single; // a fresh, uncached view
      fake.unplug(device);

      // The getter neither throws nor re-reads (synchronous, non-throwing
      // convention): a cached view keeps its memoized value, and a fresh
      // view whose first direct read fails falls back to null.
      expect(cached.manufacturer, 'LazyMfg');
      expect(fresh.manufacturer, isNull);
    });
  });

  test(
    'listDevices 权限拒绝路径（§3.1.1）：Future 错误 UsbPermissionDeniedException',
    () async {
      debugBackend = FakeUsbBackend(enumerationDenied: true);
      await expectLater(
        listDevices(),
        throwsA(isA<UsbPermissionDeniedException>()),
      );
    },
  );

  group('关联观测三件（0139）', () {
    test('busId：快照字段直通视图（null 缺省不伪造）', () async {
      final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
      debugBackend = FakeUsbBackend(
        devices: [
          fakeDeviceFromVector(v, busId: '001'),
          fakeDeviceFromVector(v, nativeKey: 2), // no busId by default
        ],
      );
      final devices = await listDevices();
      expect(devices, hasLength(2));
      final withBus = devices.firstWhere((d) => d.busId == '001');
      expect(withBus.busId, '001');
      final without = devices.firstWhere((d) => d.busId == null);
      expect(without.busId, isNull, reason: '快照未给 → null 不伪造');
    });

    test('speed：句柄 getter = 设备视图快照穿透（open 前后一致）', () async {
      final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

      final d = (await listDevices()).single;
      expect(d.speed, UsbSpeed.high);
      final handle = await d.open();
      expect(handle.speed, d.speed, reason: '枚举视图穿透（0139 句柄面）');
      expect(handle.speed, UsbSpeed.high);

      await handle.close();
      // After close, cached-view members throw StateError synchronously
      // (same as deviceDescriptor).
      expect(() => handle.speed, throwsStateError);
    });

    test('speed：unknown 快照穿透（0108 B6——缺失不编造档位）', () async {
      final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
      debugBackend = FakeUsbBackend(
        devices: [fakeDeviceFromVector(v, speed: UsbSpeed.unknown)],
      );
      final d = (await listDevices()).single;
      expect(d.speed, UsbSpeed.unknown);
      final handle = await d.open();
      expect(handle.speed, UsbSpeed.unknown);
      await handle.close();
    });

    test(
      'LANGID：getStringDescriptorSupportedLanguages → fake 缺省 [0x0409]',
      () async {
        final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
        debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

        final handle = await (await listDevices()).single.open();
        expect(await handle.getStringDescriptorSupportedLanguages(), [0x0409]);
        // Boundary with getStringDescriptor: index 0 is an argument error
        // on the string-read side but a valid query on the LANGID side.
        expect(() => handle.getStringDescriptor(0), throwsArgumentError);
        await handle.close();
      },
    );

    test('LANGID：close 后同步 StateError（缓存视图守卫族）', () async {
      final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);
      final handle = await (await listDevices()).single.open();
      await handle.close();
      expect(handle.getStringDescriptorSupportedLanguages, throwsStateError);
    });
  });

  test('open：fake 正常路径——描述符树 + 字符串（对象链最小面）', () async {
    final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
    debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

    final d = (await listDevices()).single;
    final handle = await d.open();

    final dev = handle.deviceDescriptor;
    expect(dev.vendorId, 0x0951);
    expect(dev.manufacturerStringIndex, 1);
    expect(dev.productStringIndex, 2);
    expect(dev.serialNumberStringIndex, 3);
    expect(dev.numConfigurations, 1);

    expect(handle.configurations, hasLength(1));
    final cfg = handle.configurations.single;
    expect(cfg.configurationValue, 1);
    expect(cfg.interfaces.single.interfaceClass, 8);
    expect(cfg.interfaces.single.endpoints, hasLength(2));
    expect(cfg.interfaces.single.endpoints.first.maxPacketSize, 512);

    expect(await handle.getStringDescriptor(1), 'Kingston');
    expect(await handle.getStringDescriptor(2), 'DataTraveler 3.0');

    await handle.close();
    // close is idempotent: a second call does not throw.
    await handle.close();
  });

  test('open 权限拒绝（§3.1.1 open 侧）：Future 错误同型', () async {
    final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
    debugBackend = FakeUsbBackend(
      devices: [fakeDeviceFromVector(v, openDenied: true)],
    );

    final d = (await listDevices()).single;
    await expectLater(d.open(), throwsA(isA<UsbPermissionDeniedException>()));
  });

  test('字符串三态之「无字符串索引」（§3.1.4 载体）：索引 0 不进系统', () async {
    final v = loadDescriptorVectors().singleWhere(
      (v) => v.name == 'synthetic-device-no-string-indices',
    );
    debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

    final handle = await (await listDevices()).single.open();
    expect(handle.deviceDescriptor.manufacturerStringIndex, 0);
    // Index 0 is an argument error (LANGID queries go through a separate
    // channel) and throws synchronously: getStringDescriptor is non-async,
    // so argument errors never surface through a Future.
    expect(() => handle.getStringDescriptor(0), throwsArgumentError);
    await handle.close();
  });

  test('close 后非传输使用同步抛 StateError（async-semantics §8.2）', () async {
    final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
    debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

    final handle = await (await listDevices()).single.open();
    await handle.close();
    // Non-async surface: guards throw synchronously at the call site (a
    // guard inside an async body would degrade into a Future error).
    expect(
      () => handle.getDescriptor(descriptorType: 2, descriptorIndex: 0),
      throwsStateError,
    );
    expect(() => handle.getStringDescriptor(1), throwsStateError);
  });

  test('open 后设备拔出：Disconnected 兜底（fake markGone）', () async {
    final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
    final device = fakeDeviceFromVector(v);
    final fake = FakeUsbBackend(devices: [device]);
    debugBackend = fake;

    final d = (await listDevices()).single;
    final handle = await d.open();
    fake.unplug(device);
    await expectLater(
      handle.getDescriptor(descriptorType: 2, descriptorIndex: 0),
      throwsA(isA<UsbDisconnectedException>()),
    );
  });
}
