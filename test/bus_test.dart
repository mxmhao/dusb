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
  systemName: 'USB Root Hub (USB 3.0)',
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

  group('platform subclass mapping (sealed contract → public face)', () {
    test(
      'Linux: four fields + sysfsPath/busnum + rootHub as a UsbDevice view',
      () async {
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
          reason:
              'root hub views do not flow back into listDevices (the exclusion invariant holds)',
        );
      },
    );

    test(
      'Windows: four handle-face fields + the parent Service shape',
      () async {
        debugBackend = FakeUsbBackend(buses: [_windowsBus()]);
        final b = (await listBuses()).single as UsbWindowsBusInfo;
        expect(b.busId, 'PCIROOT(0)#PCI(1400)#USBROOT(0)');
        expect(
          b.driver,
          'USBXHCI',
          reason: 'the parent-device Service, not usbhub',
        );
        expect(b.instanceId, startsWith(r'USB\ROOT_HUB'));
        expect(b.parentInstanceId, startsWith('PCI'));
        expect(b.locationPaths, hasLength(1));
        expect(b.devinst, 1234);
      },
    );

    test(
      'macOS: five handle-face fields + name/systemName of one origin',
      () async {
        debugBackend = FakeUsbBackend(buses: [_macosBus()]);
        final b = (await listBuses()).single as UsbMacosBusInfo;
        expect(b.busId, '01');
        expect(b.locationId, 0x01000000);
        expect(b.registryEntryId, 0x37D);
        expect(b.className, 'AppleT8132USBXHCI');
        expect(b.providerClassName, 'AppleARMIODevice');
        expect(
          b.name,
          b.systemName,
          reason: 'both share one origin (name along the parent chain)',
        );
      },
    );

    test(
      'mixed-platform shapes coexist in one fake table (conversions do not interfere)',
      () async {
        debugBackend = FakeUsbBackend(
          buses: [_linuxBus(), _windowsBus(), _macosBus()],
        );
        final buses = await listBuses();
        expect(buses, hasLength(3));
        expect(buses[0], isA<UsbLinuxBusInfo>());
        expect(buses[1], isA<UsbWindowsBusInfo>());
        expect(buses[2], isA<UsbMacosBusInfo>());
      },
    );
  });

  group('busId null when unavailable (no fabricated empty string)', () {
    test('Windows ACPI shape → null', () async {
      debugBackend = FakeUsbBackend(buses: [_windowsBus(busId: null)]);
      final b = (await listBuses()).single as UsbWindowsBusInfo;
      expect(b.busId, isNull);
      expect(
        b.locationPaths,
        isNotEmpty,
        reason: 'the ACPI-shape paths are still present on the handle face',
      );
    });
  });

  group('controllerType: unknown downgrade + the vhci member', () {
    test('unknown name → unknown', () async {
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

    test(
      'the vhci enum member is reachable (the macOS VHCI dictionary destination)',
      () async {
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
        expect(
          (await listBuses()).single.controllerType,
          UsbControllerType.vhci,
        );
      },
    );
  });

  group('default face', () {
    test(
      'empty bus set (no-controller environment / fake default) → empty list without throwing',
      () async {
        debugBackend = FakeUsbBackend();
        expect(await listBuses(), isEmpty);
      },
    );
  });

  group('device ↔ bus association (busId join key)', () {
    test(
      'device.busId ∈ listBuses mapping — the same-domain association holds (nusb groups by bus)',
      () async {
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
      },
    );

    test(
      'devices with a null busId opt out of the association (filter first, then join)',
      () async {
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
      },
    );
  });
}
