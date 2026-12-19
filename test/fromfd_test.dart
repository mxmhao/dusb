// Android fromFd adaptation regression: the public face (adoption
// semantics / speed snapshot / close settling the fd / errors from the
// completion side), the Android rejection face (enumeration / hotplug /
// listBuses rejected with a debug hint), Linux backend depth guards, and
// the GET_SPEED speed-code pure function.
//
// Host simulation: the debugAndroidHost injection seam lets tests
// simulate the Android rejection decision on any host; platform
// dispatch is unaffected by the injection (guards and dispatch are
// separate). The backend depth cases touch no FFI (the guards run before
// any sysfs access — lazy top-level evaluation never fires off-target).
import 'dart:io';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/linux/linux_backend.dart';
import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:dusb/src/debug_hints.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

void main() {
  setUp(() {
    resetDebugLogs();
    debugAndroidHost = false;
  });

  tearDown(() {
    resetBackend();
    debugAndroidHost = false;
    resetDebugLogs();
  });

  FakeDevice vectorDevice() {
    final v = loadDescriptorVectors().singleWhere((v) => v.vid == '0951');
    return fakeDeviceFromVector(v);
  }

  group('public-face openFromFd (fake injection seam)', () {
    test(
      'adoption: descriptor tree assembly + exactly one adoption record (the observable face of fd-takeover semantics)',
      () async {
        final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
        debugBackend = fake;

        final handle = await UsbDeviceHandle.openFromFd(42);
        addTearDown(handle.close);

        expect(
          fake.adoptedFds,
          [42],
          reason:
              'handing over the fd transfers it — exactly one adoption record',
        );
        // The open flow mirrors the enumeration path: descriptor tree plus
        // active config (the GET_CONFIGURATION answer = the fake's
        // activeConfiguration default of 1).
        expect(handle.deviceDescriptor.vendorId, 0x0951);
        expect(handle.configurations, isNotEmpty);
        expect(handle.activeConfigurationNumber, 1);
      },
    );

    test(
      'speed = construction-time snapshot passthrough (fromFdSpeed supply)',
      () async {
        final fake = FakeUsbBackend()
          ..fromFdDevice = vectorDevice()
          ..fromFdSpeed = UsbSpeed.superSpeed;
        debugBackend = fake;

        final handle = await UsbDeviceHandle.openFromFd(7);
        addTearDown(handle.close);
        expect(handle.speed, UsbSpeed.superSpeed);
      },
    );

    test(
      'speed defaults to unknown (the injected shape of the GET_SPEED ENOTTY downgrade on old kernels)',
      () async {
        final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
        debugBackend = fake;

        final handle = await UsbDeviceHandle.openFromFd(7);
        addTearDown(handle.close);
        expect(fake.fromFdSpeed, UsbSpeed.unknown);
        expect(handle.speed, UsbSpeed.unknown);
      },
    );

    test(
      'close tears down and closes the fd exactly once; an idempotent second close does not close again; afterwards speed throws StateError synchronously',
      () async {
        final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
        debugBackend = fake;

        final handle = await UsbDeviceHandle.openFromFd(42);
        await handle.close();
        await handle.close(); // idempotent

        expect(fake.closedFds, [
          42,
        ], reason: 'close teardown closes the fd synchronously — exactly once');
        expect(() => handle.speed, throwsStateError);
      },
    );

    test(
      'argument domain surfaces from the completion side (fd < 0 → Future ArgumentError, not a synchronous throw)',
      () {
        debugBackend = FakeUsbBackend();
        final future = UsbDeviceHandle.openFromFd(-1);
        // The static method itself does not throw (construction is async; errors surface from the completion side, as on the enumeration face).
        expect(future, isA<Future<UsbDeviceHandle>>());
        expect(future, throwsArgumentError);
      },
    );

    test(
      'no scripted adoption source → Future StateError (fake script-surface convention)',
      () {
        debugBackend = FakeUsbBackend();
        expect(UsbDeviceHandle.openFromFd(1), throwsStateError);
      },
    );

    test(
      'two fromFd handles coexist (the injected shape of the multi-anchor simultaneous-plug observation face)',
      () async {
        final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
        debugBackend = fake;

        final a = await UsbDeviceHandle.openFromFd(5);
        final b = await UsbDeviceHandle.openFromFd(6);
        await a.close();
        await b.close();

        expect(fake.adoptedFds, [5, 6]);
        expect(fake.closedFds, [5, 6]);
      },
    );
  });

  group('Android rejection face (debugAndroidHost host simulation)', () {
    test(
      'listDevices / listBuses / requestDevice settle as UnsupportedError + pointer message',
      () async {
        debugAndroidHost = true;
        debugBackend = FakeUsbBackend(devices: [vectorDevice()]);

        await expectLater(
          listDevices(),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              allOf([
                contains('Android'),
                contains('UsbManager'),
                contains('openFromFd'),
              ]),
            ),
          ),
        );
        await expectLater(listBuses(), throwsUnsupportedError);
        await expectLater(requestDevice(const []), throwsUnsupportedError);
        expect(
          debugHintLog,
          contains('android-face-rejected'),
          reason: 'public-layer rejection logging (one-shot)',
        );
      },
    );

    test(
      'watchDevices stream error (delivered at listen time — registration failure on the same channel)',
      () async {
        debugAndroidHost = true;
        await expectLater(watchDevices(), emitsError(isA<UnsupportedError>()));
      },
    );

    test('one-shot logging: a second rejection does not log again', () async {
      debugAndroidHost = true;
      debugBackend = FakeUsbBackend();
      await expectLater(listDevices(), throwsUnsupportedError);
      await expectLater(listDevices(), throwsUnsupportedError);
      expect(
        debugHintLog.where((k) => k == 'android-face-rejected'),
        hasLength(1),
      );
    });

    test(
      'openFromFd is still allowed on an Android host (the sole open entry)',
      () async {
        debugAndroidHost = true;
        final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
        debugBackend = fake;

        final handle = await UsbDeviceHandle.openFromFd(9);
        await handle.close();
        expect(fake.adoptedFds, [9]);
      },
    );
  });

  group(
    'Linux backend depth guards (fallback beyond the public-layer rejection; no FFI touched)',
    () {
      test('listDevices / listBuses guards precede sysfs access', () {
        debugAndroidHost = true;
        final backend = LinuxBackend();
        expect(backend.listDevices, throwsUnsupportedError);
        expect(backend.listBuses, throwsUnsupportedError);
      });

      test('watchDevices guard precedes netlink socket creation', () {
        debugAndroidHost = true;
        final backend = LinuxBackend();
        expect(
          () => backend.watchDevices(onEvent: (_) {}),
          throwsUnsupportedError,
        );
      });

      test(
        'desktop host (non-Android) zero impact: guards do not fire',
        () async {
          debugAndroidHost = false;
          final backend = LinuxBackend();
          // Without a sysfs root (macOS/Windows test hosts) → empty lists
          // (no crash, no FFI); on a real Linux host sysfs exists, so normal
          // enumeration output is the positive criterion that the guard did
          // not fire — assert entry types only, never a device count (the
          // attached set is random).
          if (!Directory('/sys/bus/usb/devices').existsSync()) {
            expect(await backend.listDevices(), isEmpty);
            expect(backend.listBuses(), isEmpty);
          } else {
            expect(
              await backend.listDevices(),
              everyElement(isA<BackendDeviceInfo>()),
            );
            expect(backend.listBuses(), everyElement(isA<BackendBusInfo>()));
          }
        },
      );
    },
  );

  group(
    'GET_SPEED speed-code pure function (parity with nusb device.rs:541-554)',
    () {
      test('1=low 2=full 3=high 5=superSpeed 6=superSpeedPlus', () {
        expect(usbSpeedFromGetSpeedCode(1), UsbSpeed.low);
        expect(usbSpeedFromGetSpeedCode(2), UsbSpeed.full);
        expect(usbSpeedFromGetSpeedCode(3), UsbSpeed.high);
        expect(usbSpeedFromGetSpeedCode(5), UsbSpeed.superSpeed);
        expect(usbSpeedFromGetSpeedCode(6), UsbSpeed.superSpeedPlus);
      });

      test(
        '4 = wireless USB unsupported / 0 / off-table codes → null (caller downgrades to unknown)',
        () {
          expect(
            usbSpeedFromGetSpeedCode(4),
            isNull,
            reason: 'wireless USB — unmapped, same as nusb',
          );
          expect(usbSpeedFromGetSpeedCode(0), isNull);
          expect(usbSpeedFromGetSpeedCode(99), isNull);
        },
      );

      test('ioctl number golden vector (_IO(U, 31) = 0x0000551F)', () {
        expect(usbdevfsGetSpeed, 0x0000551F);
      });
    },
  );
}
