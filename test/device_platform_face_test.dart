// Device-side platform-face view regression (core × fake — dispatch from
// the sealed backend subclasses to the public platform views, plus the
// platform handle faces; the three-platform probe cuts belong to hardware
// batches).
//
// Seams: S1 listDevices enumeration view face, S2 watchDevices hotplug
// event face, S3 listBuses rootHub face — all through the public API
// (debugBackend + resetBackend, same pattern as bus_test).
import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('S1: the listDevices enumeration view face', () {
    test(
      'Linux variant → UsbLinuxDevice (sysfsPath/busnum platform face + common face unchanged)',
      () async {
        debugBackend = FakeUsbBackend(devices: [demoAnchor()]);
        final devices = await listDevices();
        expect(devices, hasLength(1));
        final d = devices.single;
        expect(d, isA<UsbLinuxDevice>());
        final linux = d as UsbLinuxDevice;
        expect(linux.sysfsPath, '/sys/devices/usb20/20-1');
        expect(linux.busnum, 1);
        // Common face unchanged (view dispatch does not change common semantics).
        expect(d.vendorId, 0x0951);
        expect(d.productId, 0x1666);
      },
    );

    test(
      'Windows variant → UsbWindowsDevice (instanceId/parent/locationPaths)',
      () async {
        debugBackend = FakeUsbBackend(devices: [_windowsDevice()]);
        final d = (await listDevices()).single as UsbWindowsDevice;
        expect(d.instanceId, r'USB\VID_0951&PID_1666\E0D55EA5');
        expect(d.parentInstanceId, r'USB\ROOT_HUB(0)&PID&0');
        expect(d.locationPaths, const ['PCIROOT(0)#PCI(1400)#USBROOT(0)']);
        // Common face unchanged.
        expect(d.busId, '001');
      },
    );

    test(
      'macOS variant → UsbMacosDevice (locationId/registryEntryId)',
      () async {
        debugBackend = FakeUsbBackend(devices: [_macosDevice()]);
        final d = (await listDevices()).single as UsbMacosDevice;
        expect(d.locationId, 0x01000000);
        expect(d.registryEntryId, 0x37D);
        // Common face unchanged.
        expect(d.busId, '01');
      },
    );
  });

  group(
    'S2/S3 fact pins: the same-constructor dispatch face (hotplug events and rootHub on the same route)',
    () {
      test(
        'S2: the hotplug Connected event device = platform view (Linux variant)',
        () async {
          final fake = FakeUsbBackend();
          debugBackend = fake;
          final events = <UsbHotplugEvent>[];
          final sub = watchDevices().listen(events.add);
          fake.plug(demoAnchor(nativeKey: 2));
          await Future<void>.delayed(Duration.zero);
          await sub.cancel();
          expect(events, hasLength(1));
          expect(
            (events.single as UsbDeviceConnected).device,
            isA<UsbLinuxDevice>(),
          );
        },
      );

      test(
        'S3: UsbLinuxBusInfo.rootHub = UsbLinuxDevice (platform field passthrough)',
        () async {
          debugBackend = FakeUsbBackend(buses: [_linuxBus()]);
          final b = (await listBuses()).single as UsbLinuxBusInfo;
          expect(b.rootHub, isA<UsbLinuxDevice>());
          final hub = b.rootHub as UsbLinuxDevice;
          expect(hub.sysfsPath, '/sys/devices/usb20/20-1');
          expect(hub.busnum, 1);
        },
      );
    },
  );
}

/// Linux-shaped bus (the rootHub reuses the demoAnchor Linux variant
/// snapshot — same pattern as bus_test).
LinuxBackendBusInfo _linuxBus() => LinuxBackendBusInfo(
  busId: '001',
  controllerType: UsbControllerType.xhci,
  driver: 'xhci-hcd',
  systemName: 'xHCI Host Controller',
  sysfsPath: '/sys/devices/pci0000:00/0000:00:14.0/usb1',
  busnum: 1,
  rootHub: demoAnchor().info,
);

/// macOS-shaped device (busId = the established derivation from the top
/// two hex digits of locationID).
FakeDevice _macosDevice() => FakeDevice(
  info: MacOSBackendDeviceInfo(
    locationId: 0x01000000,
    registryEntryId: 0x37D,
    id: const BackendDeviceId(portChain: [1], nativeKey: 0x37D),
    deviceAddress: 2,
    vendorId: 0x0951,
    productId: 0x1666,
    deviceClass: 0,
    deviceSubclass: 0,
    deviceProtocol: 0,
    usbVersion: 0x0210,
    deviceVersion: 0x0100,
    speed: UsbSpeed.high,
    busId: '01',
    product: 'DataTraveler 3.0',
  ),
);

/// Windows-shaped device (busId derived by the established function from
/// the locationPaths topology prefix; the snapshot carries it).
FakeDevice _windowsDevice() => FakeDevice(
  info: WindowsBackendDeviceInfo(
    instanceId: r'USB\VID_0951&PID_1666\E0D55EA5',
    parentInstanceId: r'USB\ROOT_HUB(0)&PID&0',
    locationPaths: const ['PCIROOT(0)#PCI(1400)#USBROOT(0)'],
    id: const BackendDeviceId(portChain: [20, 1], nativeKey: 7),
    deviceAddress: 2,
    vendorId: 0x0951,
    productId: 0x1666,
    deviceClass: 0,
    deviceSubclass: 0,
    deviceProtocol: 0,
    usbVersion: 0x0210,
    deviceVersion: 0x0100,
    speed: UsbSpeed.high,
    busId: '001',
    product: 'DataTraveler 3.0',
  ),
);
