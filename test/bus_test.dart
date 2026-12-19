// listBuses / UsbBusInfo conversion-chain regression: mapping from the
// sealed backend contract to the public platform subclasses, driven
// through the fake backend.
//
// All cases go through the public API with the fake injected
// (debugBackend + resetBackend, same pattern as selector_test).
import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

/// Linux-shaped bus (the rootHub snapshot reuses demoAnchor's info).
LinuxBackendBusInfo _linuxBus({
  String? busId = '001',
  UsbControllerType type = UsbControllerType.xhci,
  String? driver = 'xhci-hcd',
  String? systemName = 'xHCI Host Controller',
}) => LinuxBackendBusInfo(
  busId: busId,
  controllerType: type,
  driver: driver,
  systemName: systemName,
  sysfsPath: '/sys/devices/pci0000:00/0000:00:14.0/usb1',
  busnum: 1,
  rootHub: demoAnchor().info,
);

/// Windows-shaped bus (the ACPI form serves as the busId-null carrier).
WindowsBackendBusInfo _windowsBus({
  String? busId = 'PCIROOT(0)#PCI(1400)#USBROOT(0)',
  UsbControllerType type = UsbControllerType.xhci,
  String? driver = 'USBXHCI',
}) => WindowsBackendBusInfo(
  busId: busId,
  controllerType: type,
  driver: driver,
  systemName: 'USB 根集线器 (USB 3.0)',
  instanceId: r'USB\ROOT_HUB(0)&PID&0',
  parentInstanceId: r'PCI\VEN_8086&DEV_9C31&SUBSYS_...',
  locationPaths: const ['PCIROOT(0)#PCI(1400)#USBROOT(0)'],
  devinst: 1234,
);

/// macOS-shaped bus (shape copied from locally observed values).
MacOSBackendBusInfo _macosBus({
  String busId = '01',
  int locationId = 0x01000000,
  int registryEntryId = 0x37D,
}) => MacOSBackendBusInfo(
  busId: busId,
  controllerType: UsbControllerType.xhci,
  driver: 'com.apple.driver.usb.AppleSynopsysUSB40XHCI',
  systemName: 'usb-drd1',
  locationId: locationId,
  registryEntryId: registryEntryId,
  className: 'AppleT8132USBXHCI',
  providerClassName: 'AppleARMIODevice',
  name: 'usb-drd1',
);

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('平台子类映射（sealed 契约 → 公开面，裁决 E）', () {
    test('Linux：四字段 + sysfsPath/busnum + rootHub 转 UsbDevice 视图', () async {
      debugBackend = FakeUsbBackend(buses: [_linuxBus()]);
      final buses = await listBuses();
      expect(buses, hasLength(1));
      final b = buses.single as UsbLinuxBusInfo;
      expect(b.busId, '001');
      expect(b.controllerType, UsbControllerType.xhci);
      expect(b.driver, 'xhci-hcd');
      expect(b.systemName, 'xHCI Host Controller');
      expect(b.sysfsPath, startsWith('/sys/devices/'));
      expect(b.busnum, 1);
      // rootHub is a UsbDevice view (its only public outlet; root hubs are
      // excluded from listDevices).
      expect(b.rootHub, isA<UsbDevice>());
      expect(b.rootHub.vendorId, demoAnchor().info.vendorId);
      expect(
        await listDevices(),
        isEmpty,
        reason: 'root hub 视图不回流 listDevices（hotplug §1.4 排除不变）',
      );
    });

    test('Windows：句柄面四件 + 裁决 C 的父 Service 形态', () async {
      debugBackend = FakeUsbBackend(buses: [_windowsBus()]);
      final b = (await listBuses()).single as UsbWindowsBusInfo;
      expect(b.busId, 'PCIROOT(0)#PCI(1400)#USBROOT(0)');
      expect(b.driver, 'USBXHCI', reason: '裁决 C：父设备 Service，非 usbhub');
      expect(b.instanceId, startsWith(r'USB\ROOT_HUB'));
      expect(b.parentInstanceId, startsWith('PCI'));
      expect(b.locationPaths, hasLength(1));
      expect(b.devinst, 1234);
    });

    test('macOS：五件句柄面 + name/systemName 同源（裁决 D）', () async {
      debugBackend = FakeUsbBackend(buses: [_macosBus()]);
      final b = (await listBuses()).single as UsbMacosBusInfo;
      expect(b.busId, '01');
      expect(b.locationId, 0x01000000);
      expect(b.registryEntryId, 0x37D);
      expect(b.className, 'AppleT8132USBXHCI');
      expect(b.providerClassName, 'AppleARMIODevice');
      expect(b.name, b.systemName, reason: '裁决 D：两者同源（沿父链 name）');
    });

    test('混平台形状经 fake 同表共存（转换互不干扰）', () async {
      debugBackend = FakeUsbBackend(
        buses: [_linuxBus(), _windowsBus(), _macosBus()],
      );
      final buses = await listBuses();
      expect(buses, hasLength(3));
      expect(buses[0], isA<UsbLinuxBusInfo>());
      expect(buses[1], isA<UsbWindowsBusInfo>());
      expect(buses[2], isA<UsbMacosBusInfo>());
    });
  });

  group('裁决 A：busId 取不到为 null（不伪造空串）', () {
    test('Windows ACPI 形态 → null', () async {
      debugBackend = FakeUsbBackend(buses: [_windowsBus(busId: null)]);
      final b = (await listBuses()).single as UsbWindowsBusInfo;
      expect(b.busId, isNull);
      expect(b.locationPaths, isNotEmpty, reason: 'ACPI 形态路径仍在句柄面');
    });
  });

  group('controllerType：unknown 降级 + vhci 成员（裁决 B）', () {
    test('未知名 → unknown', () async {
      debugBackend = FakeUsbBackend(
        buses: [
          _linuxBus(
            busId: '002',
            type: UsbControllerType.unknown,
            driver: null,
          ),
        ],
      );
      final b = (await listBuses()).single;
      expect(b.controllerType, UsbControllerType.unknown);
    });

    test('vhci 枚举成员可达（macOS VHCI 字典归宿）', () async {
      debugBackend = FakeUsbBackend(
        buses: [
          MacOSBackendBusInfo(
            busId: 'ff',
            controllerType: UsbControllerType.vhci,
            driver: null,
            systemName: null,
            locationId: 0xff000000,
            registryEntryId: 0x1,
            className: 'AppleUSBVHCI',
            providerClassName: 'IOUserUserClient',
          ),
        ],
      );
      expect((await listBuses()).single.controllerType, UsbControllerType.vhci);
    });
  });

  group('缺省面', () {
    test('空总线集（无控制器环境 / fake 缺省）→ 空表不抛', () async {
      debugBackend = FakeUsbBackend();
      expect(await listBuses(), isEmpty);
    });
  });

  group('设备 ↔ 总线关联（0139：busId join key）', () {
    test('device.busId ∈ listBuses 映射——同域关联成立（nusb 按总线分组）', () async {
      final v = loadDescriptorVectors().singleWhere((d) => d.vid == '0951');
      debugBackend = FakeUsbBackend(
        devices: [
          fakeDeviceFromVector(v, busId: '001'), // on bus 1
          fakeDeviceFromVector(v, nativeKey: 2, busId: '002'), // on bus 2
        ],
        buses: [
          _linuxBus(busId: '001'),
          _linuxBus(busId: '002'),
        ],
      );

      final buses = await listBuses();
      final devices = await listDevices();
      // Association assertion: every device's busId must find a same-domain
      // entry in the bus set — a naive toString()/format mismatch fails
      // here (guards against a silently broken join).
      final busIds = buses.map((b) => b.busId).toSet();
      for (final d in devices) {
        expect(busIds, contains(d.busId));
      }
      // Grouping use case: devices grouped by bus.
      final grouped = {
        for (final b in buses)
          b.busId: devices.where((d) => d.busId == b.busId).toList(),
      };
      expect(grouped['001'], hasLength(1));
      expect(grouped['002'], hasLength(1));
    });

    test('busId null 的设备不参与关联（先过滤再 join——裁决 A 口径）', () async {
      final v = loadDescriptorVectors().singleWhere((d) => d.vid == '0951');
      debugBackend = FakeUsbBackend(
        devices: [
          fakeDeviceFromVector(v, busId: '001'),
          fakeDeviceFromVector(v, nativeKey: 2), // ACPI-root-equivalent: null
        ],
        buses: [_linuxBus(busId: '001')],
      );

      final joinable = (await listDevices()).where((d) => d.busId != null);
      final busIds = (await listBuses()).map((b) => b.busId).toSet();
      expect(joinable, hasLength(1));
      for (final d in joinable) {
        expect(busIds, contains(d.busId));
      }
    });
  });
}
