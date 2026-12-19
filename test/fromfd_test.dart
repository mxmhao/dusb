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

  group('公开面 openFromFd（fake 注入缝）', () {
    test('采用：描述符树装配 + 采用记录恰一次（fd 接管语义的观测面）', () async {
      final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
      debugBackend = fake;

      final handle = await UsbDeviceHandle.openFromFd(42);
      addTearDown(handle.close);

      expect(fake.adoptedFds, [42], reason: '传入即让渡——恰一次采用记录');
      // The open flow mirrors the enumeration path: descriptor tree plus
      // active config (the GET_CONFIGURATION answer = the fake's
      // activeConfiguration default of 1).
      expect(handle.deviceDescriptor.vendorId, 0x0951);
      expect(handle.configurations, isNotEmpty);
      expect(handle.activeConfigurationNumber, 1);
    });

    test('speed = 构造期快照穿透（fromFdSpeed 供给）', () async {
      final fake = FakeUsbBackend()
        ..fromFdDevice = vectorDevice()
        ..fromFdSpeed = UsbSpeed.superSpeed;
      debugBackend = fake;

      final handle = await UsbDeviceHandle.openFromFd(7);
      addTearDown(handle.close);
      expect(handle.speed, UsbSpeed.superSpeed);
    });

    test('speed 缺省 unknown（旧内核 GET_SPEED ENOTTY 降级的注入形态）', () async {
      final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
      debugBackend = fake;

      final handle = await UsbDeviceHandle.openFromFd(7);
      addTearDown(handle.close);
      expect(fake.fromFdSpeed, UsbSpeed.unknown);
      expect(handle.speed, UsbSpeed.unknown);
    });

    test('close 收口关 fd 恰一次；幂等二次 close 不重复关；其后 speed 同步 StateError', () async {
      final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
      debugBackend = fake;

      final handle = await UsbDeviceHandle.openFromFd(42);
      await handle.close();
      await handle.close(); // idempotent

      expect(fake.closedFds, [42], reason: 'close 收尾同步关 fd——恰一次');
      expect(() => handle.speed, throwsStateError);
    });

    test('参数域从完成侧出（fd < 0 → Future ArgumentError，非同步抛）', () {
      debugBackend = FakeUsbBackend();
      final future = UsbDeviceHandle.openFromFd(-1);
      // The static method itself does not throw (construction is async; errors surface from the completion side, as on the enumeration face).
      expect(future, isA<Future<UsbDeviceHandle>>());
      expect(future, throwsArgumentError);
    });

    test('未编排采用源 → Future StateError（fake 剧本面惯例）', () {
      debugBackend = FakeUsbBackend();
      expect(UsbDeviceHandle.openFromFd(1), throwsStateError);
    });

    test('两台 fromFd 并存（多锚同插观测面的注入形态）', () async {
      final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
      debugBackend = fake;

      final a = await UsbDeviceHandle.openFromFd(5);
      final b = await UsbDeviceHandle.openFromFd(6);
      await a.close();
      await b.close();

      expect(fake.adoptedFds, [5, 6]);
      expect(fake.closedFds, [5, 6]);
    });
  });

  group('Android 拒载面（debugAndroidHost 宿主模拟）', () {
    test(
      'listDevices / listBuses / requestDevice 以 UnsupportedError 终结 + 指路文案',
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
          reason: '公开层拒载打点（一次性）',
        );
      },
    );

    test('watchDevices 流错误（listen 时刻交付——注册失败同通道）', () async {
      debugAndroidHost = true;
      await expectLater(watchDevices(), emitsError(isA<UnsupportedError>()));
    });

    test('打点一次性：二次拒载不重复提示', () async {
      debugAndroidHost = true;
      debugBackend = FakeUsbBackend();
      await expectLater(listDevices(), throwsUnsupportedError);
      await expectLater(listDevices(), throwsUnsupportedError);
      expect(
        debugHintLog.where((k) => k == 'android-face-rejected'),
        hasLength(1),
      );
    });

    test('openFromFd 在 Android 宿主照常放行（唯一打开入口）', () async {
      debugAndroidHost = true;
      final fake = FakeUsbBackend()..fromFdDevice = vectorDevice();
      debugBackend = fake;

      final handle = await UsbDeviceHandle.openFromFd(9);
      await handle.close();
      expect(fake.adoptedFds, [9]);
    });
  });

  group('Linux 后端纵深守卫（公开层拒载之外的兜底；不触 FFI）', () {
    test('listDevices / listBuses 守卫先于 sysfs 访问', () {
      debugAndroidHost = true;
      final backend = LinuxBackend();
      expect(backend.listDevices, throwsUnsupportedError);
      expect(backend.listBuses, throwsUnsupportedError);
    });

    test('watchDevices 守卫先于 netlink socket 创建', () {
      debugAndroidHost = true;
      final backend = LinuxBackend();
      expect(
        () => backend.watchDevices(onEvent: (_) {}),
        throwsUnsupportedError,
      );
    });

    test('桌面宿主（非 Android）零影响：守卫不触发', () async {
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
    });
  });

  group('GET_SPEED 速度码纯函数（nusb device.rs:541-554 对位）', () {
    test('1=low 2=full 3=high 5=superSpeed 6=superSpeedPlus', () {
      expect(usbSpeedFromGetSpeedCode(1), UsbSpeed.low);
      expect(usbSpeedFromGetSpeedCode(2), UsbSpeed.full);
      expect(usbSpeedFromGetSpeedCode(3), UsbSpeed.high);
      expect(usbSpeedFromGetSpeedCode(5), UsbSpeed.superSpeed);
      expect(usbSpeedFromGetSpeedCode(6), UsbSpeed.superSpeedPlus);
    });

    test('4=无线 USB 不支持 / 0 / 表外码 → null（调用侧降 unknown）', () {
      expect(
        usbSpeedFromGetSpeedCode(4),
        isNull,
        reason: 'wireless USB——nusb 同款不映射',
      );
      expect(usbSpeedFromGetSpeedCode(0), isNull);
      expect(usbSpeedFromGetSpeedCode(99), isNull);
    });

    test('ioctl 号黄金向量（_IO(U, 31) = 0x0000551F）', () {
      expect(usbdevfsGetSpeed, 0x0000551F);
    });
  });
}
