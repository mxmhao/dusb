// UsbDeviceSelector + matches + requestDevice regression: pure core-layer
// behavior driven through the public API with the fake injected
// (debugBackend + resetBackend per case, same pattern as handle_chain_test).
// Coverage: AND combinations / klass matching at device level or any
// interface level / class triplets matching within a single level / partial
// triplets / subclass-only triplets / the serialNumber three-state rule /
// the empty selector matching everything / OR across selectors /
// first-match order / null on no match / null on an empty selector list.
import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

/// Mass-storage anchor shape (0951:1666, device class 0 = class lives on
/// the interface).
FakeDevice _massStorage({int nativeKey = 1}) => FakeDevice(
  info: fakeLinuxInfo(
    id: BackendDeviceId(portChain: [20, 1], nativeKey: nativeKey),
    deviceAddress: 2,
    vendorId: 0x0951,
    productId: 0x1666,
    deviceClass: 0,
    deviceSubclass: 0,
    deviceProtocol: 0,
    usbVersion: 0x0210,
    deviceVersion: 0x0100,
    speed: UsbSpeed.high,
    serialNumber: 'E0D55EA57B7B5B16',
    manufacturer: 'Kingston',
    product: 'DataTraveler 3.0',
    interfaces: const [
      UsbInterfaceSummary(
        interfaceNumber: 0,
        interfaceClass: 0x08, // Mass Storage
        interfaceSubclass: 6,
        interfaceProtocol: 0x50,
      ),
    ],
  ),
);

/// HUB shape (device class 0x09 — the device-level klass carrier; the
/// interface triplet 09/00/00 and device triplet 09/00/02 differ, giving
/// the misalignment axis for two-level triplet matching).
FakeDevice _hub({int nativeKey = 2}) => FakeDevice(
  info: fakeLinuxInfo(
    id: BackendDeviceId(portChain: [21, 2], nativeKey: nativeKey),
    deviceAddress: 3,
    vendorId: 0x1a40,
    productId: 0x0101,
    deviceClass: 0x09, // HUB (device-level class hit path)
    deviceSubclass: 0,
    deviceProtocol: 2,
    usbVersion: 0x0200,
    deviceVersion: 0x0100,
    speed: UsbSpeed.high,
    interfaces: const [
      UsbInterfaceSummary(
        interfaceNumber: 0,
        interfaceClass: 0x09,
        interfaceSubclass: 0,
        interfaceProtocol: 0,
      ),
    ],
  ),
);

/// CDC-ACM shape (triplet carrier: device-level 02/02/00 vs comm
/// interface 02/02/01 differ — positive and negative carriers for both
/// matching levels).
FakeDevice _cdcAcm({int nativeKey = 4}) => FakeDevice(
  info: fakeLinuxInfo(
    id: BackendDeviceId(portChain: [23, 4], nativeKey: nativeKey),
    deviceAddress: 5,
    vendorId: 0x2341,
    productId: 0x0043,
    deviceClass: 0x02, // CDC-Control (class declared at device level)
    deviceSubclass: 0x02,
    deviceProtocol: 0x00, // differs from comm interface's 0x01: the axis
    usbVersion: 0x0200,
    deviceVersion: 0x0100,
    speed: UsbSpeed.full,
    interfaces: const [
      UsbInterfaceSummary(
        interfaceNumber: 0,
        interfaceClass: 0x02, // CDC Control（comm）
        interfaceSubclass: 0x02,
        interfaceProtocol: 0x01, // ACM
      ),
      UsbInterfaceSummary(
        interfaceNumber: 1,
        interfaceClass: 0x0A, // CDC Data
        interfaceSubclass: 0x00,
        interfaceProtocol: 0x00,
      ),
    ],
  ),
);

/// No-serial shape (getter falls back to null — negative carrier for the
/// three-state rule).
FakeDevice _noSerial({int nativeKey = 3}) => FakeDevice(
  info: fakeLinuxInfo(
    id: BackendDeviceId(portChain: [22, 3], nativeKey: nativeKey),
    deviceAddress: 4,
    vendorId: 0x1209,
    productId: 0x0001,
    deviceClass: 0,
    deviceSubclass: 0,
    deviceProtocol: 0,
    usbVersion: 0x0200,
    deviceVersion: 0x0100,
    speed: UsbSpeed.full,
    // serialNumber / manufacturer default to null, interfaces empty
  ),
);

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('matches：非 null 字段全 AND（0131 沿用裁决形态）', () {
    test('vid+pid 同给命中、单边不中即不命中', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = (await listDevices()).single;

      expect(
        d.matches(const UsbDeviceSelector(vendorId: 0x0951, productId: 0x1666)),
        isTrue,
      );
      expect(
        d.matches(const UsbDeviceSelector(vendorId: 0x0951, productId: 0xFFFF)),
        isFalse,
        reason: 'pid 不中——AND 语义',
      );
      expect(d.matches(const UsbDeviceSelector(vendorId: 0x1a40)), isFalse);
    });

    test('空 selector（全 null）匹配一切（nusb all() 对位）', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = (await listDevices()).single;
      expect(d.matches(const UsbDeviceSelector()), isTrue);
    });

    test('serialNumber 用 getter 三态口径：null 兜底对非 null 条件不匹配', () async {
      debugBackend = FakeUsbBackend(devices: [_noSerial()]);
      final d = (await listDevices()).single;

      expect(d.serialNumber, isNull, reason: '载体前提：快照 serial null');
      expect(
        d.matches(const UsbDeviceSelector(serialNumber: 'ABC123')),
        isFalse,
        reason: 'null ≠ 任意非 null——三态口径不做「确认真值」IO',
      );
      expect(
        _massStorage().info.serialNumber,
        isNotNull,
      ); // contrast carrier sanity (not an assertion surface)
    });

    test('serialNumber 相等命中', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = (await listDevices()).single;
      expect(
        d.matches(const UsbDeviceSelector(serialNumber: 'E0D55EA57B7B5B16')),
        isTrue,
      );
    });
  });

  group('klass（单字段形态）：设备级或任一接口级兼容（nusb E8 口径）', () {
    test('接口级命中——复合设备类在接口上（设备级 class 0）', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = (await listDevices()).single;
      expect(d.deviceClass, 0, reason: '载体前提：设备级 class 0');
      expect(
        d.matches(const UsbDeviceSelector(klass: 0x08)),
        isTrue,
        reason: '接口 0 bInterfaceClass = 0x08（Mass Storage）',
      );
    });

    test('设备级命中——HUB 类在设备级', () async {
      debugBackend = FakeUsbBackend(devices: [_hub()]);
      final d = (await listDevices()).single;
      expect(d.deviceClass, 0x09, reason: '载体前提：设备级 class 0x09');
      expect(d.matches(const UsbDeviceSelector(klass: 0x09)), isTrue);
    });

    test('两级都不中即不命中', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = (await listDevices()).single;
      expect(
        d.matches(const UsbDeviceSelector(klass: 0x0A)), // CDC Data
        isFalse,
      );
    });

    test('klass 与 vid AND 组合', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage(), _hub()]);
      final devices = await listDevices();
      final storage = devices.firstWhere((d) => d.vendorId == 0x0951);
      expect(
        storage.matches(const UsbDeviceSelector(vendorId: 0x0951, klass: 0x08)),
        isTrue,
      );
      expect(
        storage.matches(const UsbDeviceSelector(vendorId: 0x0951, klass: 0x09)),
        isFalse,
        reason: 'vid 中而 class 不中——AND',
      );
    });
  });

  group('类三元组：klass+subclass+protocol 同层全中（0137）', () {
    test('三元组设备级全中——HUB 09/00/02', () async {
      debugBackend = FakeUsbBackend(devices: [_hub()]);
      final d = (await listDevices()).single;
      expect(
        d.matches(
          const UsbDeviceSelector(klass: 0x09, subclass: 0, protocol: 2),
        ),
        isTrue,
        reason: '设备级 bDeviceClass/SubClass/Protocol = 09/00/02 全中',
      );
    });

    test('三元组单字段错位不命中——两级各自全中，不跨级混配', () async {
      debugBackend = FakeUsbBackend(devices: [_hub()]);
      final d = (await listDevices()).single;
      expect(
        d.matches(
          const UsbDeviceSelector(klass: 0x09, subclass: 0, protocol: 1),
        ),
        isFalse,
        reason:
            '设备级 protocol 2≠1 不中；接口级 09/00/00 protocol 0≠1 亦不中'
            '——class 中设备级、protocol 盼接口级不构成命中',
      );
    });

    test('三元组接口级全中——CDC-ACM 02/02/01 类精准匹配', () async {
      debugBackend = FakeUsbBackend(devices: [_cdcAcm()]);
      final d = (await listDevices()).single;
      expect(
        d.matches(
          const UsbDeviceSelector(klass: 0x02, subclass: 0x02, protocol: 0x01),
        ),
        isTrue,
        reason: '设备级 02/02/00 protocol 不中 → comm 接口 02/02/01 全中',
      );
      expect(
        d.matches(
          const UsbDeviceSelector(klass: 0x0A, subclass: 0, protocol: 0),
        ),
        isTrue,
        reason: 'data 接口 0A/00/00 亦命中（任一接口级）',
      );
      expect(
        d.matches(
          const UsbDeviceSelector(klass: 0x02, subclass: 0x02, protocol: 0xFF),
        ),
        isFalse,
        reason: '两级 protocol（0x00 设备级 / 0x01 comm）均不中',
      );
    });

    test('部分三元组——klass+subclass 无 protocol（该层其余字段不受约束）', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage(), _cdcAcm()]);
      final devices = await listDevices();
      final storage = devices.firstWhere((d) => d.vendorId == 0x0951);
      final acm = devices.firstWhere((d) => d.vendorId == 0x2341);
      expect(
        storage.matches(const UsbDeviceSelector(klass: 0x08, subclass: 6)),
        isTrue,
        reason: '接口 08/06/50——protocol 缺席即不约束',
      );
      expect(
        storage.matches(const UsbDeviceSelector(klass: 0x08, subclass: 7)),
        isFalse,
      );
      expect(
        acm.matches(const UsbDeviceSelector(klass: 0x02, subclass: 0x02)),
        isTrue,
        reason: '设备级 02/02/00 klass+subclass 中（protocol 不约束）',
      );
    });

    test('仅 subclass（无 klass）同样激活三元组——两级严格判定', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage(), _hub()]);
      final devices = await listDevices();
      final storage = devices.firstWhere((d) => d.vendorId == 0x0951);
      final hub = devices.firstWhere((d) => d.vendorId == 0x1a40);
      expect(
        storage.matches(const UsbDeviceSelector(subclass: 6)),
        isTrue,
        reason: '接口级 subclass 6 命中（class/protocol 不约束）',
      );
      expect(
        hub.matches(const UsbDeviceSelector(subclass: 6)),
        isFalse,
        reason:
            '设备级 09/00/02、接口级 09/00/00 subclass 均 0≠6——防'
            '「以 klass 非空为三元组激活条件」的实现漂移',
      );
    });
  });

  group('requestDevice：多 selector OR + 首匹配序 + null 语义', () {
    test('OR：第二个 selector 命中', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = await requestDevice([
        const UsbDeviceSelector(vendorId: 0xFFFF), // no match
        const UsbDeviceSelector(vendorId: 0x0951, productId: 0x1666), // match
      ]);
      expect(d, isNotNull);
      expect(d!.vendorId, 0x0951);
    });

    test('首匹配 = 枚举序第一台匹配设备（多台匹配取 listDevices 序）', () async {
      debugBackend = FakeUsbBackend(
        devices: [_massStorage(nativeKey: 1), _hub(nativeKey: 2)],
      );
      final d = await requestDevice([
        const UsbDeviceSelector(), // empty selector matches everything — first device hits
      ]);
      expect(d, isNotNull);
      expect(d!.vendorId, 0x0951, reason: 'fake 设备表序：storage 在前');
    });

    test('无匹配返回 null（非异常——nusb None 对位）', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      expect(
        await requestDevice([
          const UsbDeviceSelector(vendorId: 0x1209, productId: 0x0001),
        ]),
        isNull,
      );
    });

    test('空 selector 列表 → null（无条件可匹配即无命中）', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      expect(await requestDevice(const []), isNull);
    });

    test('serial 条件在无 serial 设备上 OR 兜到 vid 条件', () async {
      debugBackend = FakeUsbBackend(devices: [_noSerial()]);
      final d = await requestDevice([
        const UsbDeviceSelector(
          serialNumber: 'E0D55EA57B7B5B16',
        ), // three-state: no match
        const UsbDeviceSelector(vendorId: 0x1209), // match
      ]);
      expect(d, isNotNull);
      expect(d!.vendorId, 0x1209);
    });

    test('类三元组经 requestDevice 消歧——CDC-ACM 精准匹配', () async {
      debugBackend = FakeUsbBackend(
        devices: [_massStorage(), _hub(), _cdcAcm()],
      );
      final d = await requestDevice([
        const UsbDeviceSelector(klass: 0x02, subclass: 0x02, protocol: 0x01),
      ]);
      expect(d, isNotNull);
      expect(d!.vendorId, 0x2341, reason: '三元组唯一命中 CDC-ACM');
    });
  });
}
