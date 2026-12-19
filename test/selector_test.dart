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
        interfaceClass: 0x02, // CDC Control (comm)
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

  group('matches: all non-null fields ANDed together', () {
    test('vid+pid both given hits; one side missing means no match', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = (await listDevices()).single;

      expect(
        d.matches(const UsbDeviceSelector(vendorId: 0x0951, productId: 0x1666)),
        isTrue,
      );
      expect(
        d.matches(const UsbDeviceSelector(vendorId: 0x0951, productId: 0xFFFF)),
        isFalse,
        reason: 'pid misses — AND semantics',
      );
      expect(d.matches(const UsbDeviceSelector(vendorId: 0x1a40)), isFalse);
    });

    test(
      'empty selector (all null) matches everything (nusb all() parity)',
      () async {
        debugBackend = FakeUsbBackend(devices: [_massStorage()]);
        final d = (await listDevices()).single;
        expect(d.matches(const UsbDeviceSelector()), isTrue);
      },
    );

    test(
      'serialNumber uses the getter three-state rule: null fallback does not match a non-null condition',
      () async {
        debugBackend = FakeUsbBackend(devices: [_noSerial()]);
        final d = (await listDevices()).single;

        expect(
          d.serialNumber,
          isNull,
          reason: 'carrier premise: snapshot serial is null',
        );
        expect(
          d.matches(const UsbDeviceSelector(serialNumber: 'ABC123')),
          isFalse,
          reason:
              'null ≠ any non-null — the three-state rule does no truth-confirming IO',
        );
        expect(
          _massStorage().info.serialNumber,
          isNotNull,
        ); // contrast carrier sanity (not an assertion surface)
      },
    );

    test('serialNumber equality hits', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = (await listDevices()).single;
      expect(
        d.matches(const UsbDeviceSelector(serialNumber: 'E0D55EA57B7B5B16')),
        isTrue,
      );
    });
  });

  group(
    'klass (single-field form): device level or any interface level (nusb E8 rule)',
    () {
      test(
        'interface-level hit — the composite device class lives on the interface (device class 0)',
        () async {
          debugBackend = FakeUsbBackend(devices: [_massStorage()]);
          final d = (await listDevices()).single;
          expect(
            d.deviceClass,
            0,
            reason: 'carrier premise: device-level class 0',
          );
          expect(
            d.matches(const UsbDeviceSelector(klass: 0x08)),
            isTrue,
            reason: 'interface 0 bInterfaceClass = 0x08 (Mass Storage)',
          );
        },
      );

      test('device-level hit — the HUB class at device level', () async {
        debugBackend = FakeUsbBackend(devices: [_hub()]);
        final d = (await listDevices()).single;
        expect(
          d.deviceClass,
          0x09,
          reason: 'carrier premise: device-level class 0x09',
        );
        expect(d.matches(const UsbDeviceSelector(klass: 0x09)), isTrue);
      });

      test('neither level hits means no match', () async {
        debugBackend = FakeUsbBackend(devices: [_massStorage()]);
        final d = (await listDevices()).single;
        expect(
          d.matches(const UsbDeviceSelector(klass: 0x0A)), // CDC Data
          isFalse,
        );
      });

      test('klass ANDed with vid', () async {
        debugBackend = FakeUsbBackend(devices: [_massStorage(), _hub()]);
        final devices = await listDevices();
        final storage = devices.firstWhere((d) => d.vendorId == 0x0951);
        expect(
          storage.matches(
            const UsbDeviceSelector(vendorId: 0x0951, klass: 0x08),
          ),
          isTrue,
        );
        expect(
          storage.matches(
            const UsbDeviceSelector(vendorId: 0x0951, klass: 0x09),
          ),
          isFalse,
          reason: 'vid hits but class misses — AND',
        );
      });
    },
  );

  group('class triplet: klass+subclass+protocol all hit within one level', () {
    test('triplet fully hits at device level — HUB 09/00/02', () async {
      debugBackend = FakeUsbBackend(devices: [_hub()]);
      final d = (await listDevices()).single;
      expect(
        d.matches(
          const UsbDeviceSelector(klass: 0x09, subclass: 0, protocol: 2),
        ),
        isTrue,
        reason:
            'device-level bDeviceClass/SubClass/Protocol = 09/00/02 all hit',
      );
    });

    test(
      'single-field misalignment misses — each level must hit in full, no cross-level mixing',
      () async {
        debugBackend = FakeUsbBackend(devices: [_hub()]);
        final d = (await listDevices()).single;
        expect(
          d.matches(
            const UsbDeviceSelector(klass: 0x09, subclass: 0, protocol: 1),
          ),
          isFalse,
          reason:
              'device-level protocol 2≠1 misses; interface-level 09/00/00 '
              'protocol 0≠1 also misses — class from the device level plus '
              'protocol hoped from the interface level does not make a hit',
        );
      },
    );

    test(
      'triplet fully hits at interface level — CDC-ACM 02/02/01 exact class match',
      () async {
        debugBackend = FakeUsbBackend(devices: [_cdcAcm()]);
        final d = (await listDevices()).single;
        expect(
          d.matches(
            const UsbDeviceSelector(
              klass: 0x02,
              subclass: 0x02,
              protocol: 0x01,
            ),
          ),
          isTrue,
          reason:
              'device-level 02/02/00 protocol misses → comm interface 02/02/01 hits in full',
        );
        expect(
          d.matches(
            const UsbDeviceSelector(klass: 0x0A, subclass: 0, protocol: 0),
          ),
          isTrue,
          reason: 'data interface 0A/00/00 also hits (any interface level)',
        );
        expect(
          d.matches(
            const UsbDeviceSelector(
              klass: 0x02,
              subclass: 0x02,
              protocol: 0xFF,
            ),
          ),
          isFalse,
          reason: 'both levels of protocol (0x00 device / 0x01 comm) miss',
        );
      },
    );

    test(
      'partial triplet — klass+subclass without protocol (other fields at that level unconstrained)',
      () async {
        debugBackend = FakeUsbBackend(devices: [_massStorage(), _cdcAcm()]);
        final devices = await listDevices();
        final storage = devices.firstWhere((d) => d.vendorId == 0x0951);
        final acm = devices.firstWhere((d) => d.vendorId == 0x2341);
        expect(
          storage.matches(const UsbDeviceSelector(klass: 0x08, subclass: 6)),
          isTrue,
          reason: 'interface 08/06/50 — protocol absent means unconstrained',
        );
        expect(
          storage.matches(const UsbDeviceSelector(klass: 0x08, subclass: 7)),
          isFalse,
        );
        expect(
          acm.matches(const UsbDeviceSelector(klass: 0x02, subclass: 0x02)),
          isTrue,
          reason:
              'device-level 02/02/00 klass+subclass hits (protocol unconstrained)',
        );
      },
    );

    test(
      'subclass alone (no klass) also activates the triplet — strict judgment at both levels',
      () async {
        debugBackend = FakeUsbBackend(devices: [_massStorage(), _hub()]);
        final devices = await listDevices();
        final storage = devices.firstWhere((d) => d.vendorId == 0x0951);
        final hub = devices.firstWhere((d) => d.vendorId == 0x1a40);
        expect(
          storage.matches(const UsbDeviceSelector(subclass: 6)),
          isTrue,
          reason:
              'interface-level subclass 6 hits (class/protocol unconstrained)',
        );
        expect(
          hub.matches(const UsbDeviceSelector(subclass: 6)),
          isFalse,
          reason:
              'device-level 09/00/02 and interface-level 09/00/00 subclass '
              'are both 0≠6 — guards against implementation drift that treats '
              'non-null klass as the triplet activation condition',
        );
      },
    );
  });

  group('requestDevice: multi-selector OR + first-match order + null semantics', () {
    test('OR: the second selector hits', () async {
      debugBackend = FakeUsbBackend(devices: [_massStorage()]);
      final d = await requestDevice([
        const UsbDeviceSelector(vendorId: 0xFFFF), // no match
        const UsbDeviceSelector(vendorId: 0x0951, productId: 0x1666), // match
      ]);
      expect(d, isNotNull);
      expect(d!.vendorId, 0x0951);
    });

    test(
      'first match = the first matching device in enumeration order (multiple matches resolve by listDevices order)',
      () async {
        debugBackend = FakeUsbBackend(
          devices: [_massStorage(nativeKey: 1), _hub(nativeKey: 2)],
        );
        final d = await requestDevice([
          const UsbDeviceSelector(), // empty selector matches everything — first device hits
        ]);
        expect(d, isNotNull);
        expect(
          d!.vendorId,
          0x0951,
          reason: 'fake device-table order: storage first',
        );
      },
    );

    test(
      'no match returns null (not an exception — nusb None parity)',
      () async {
        debugBackend = FakeUsbBackend(devices: [_massStorage()]);
        expect(
          await requestDevice([
            const UsbDeviceSelector(vendorId: 0x1209, productId: 0x0001),
          ]),
          isNull,
        );
      },
    );

    test(
      'empty selector list → null (no condition to match means no hit)',
      () async {
        debugBackend = FakeUsbBackend(devices: [_massStorage()]);
        expect(await requestDevice(const []), isNull);
      },
    );

    test(
      'the serial condition on a serial-less device ORs down to the vid condition',
      () async {
        debugBackend = FakeUsbBackend(devices: [_noSerial()]);
        final d = await requestDevice([
          const UsbDeviceSelector(
            serialNumber: 'E0D55EA57B7B5B16',
          ), // three-state: no match
          const UsbDeviceSelector(vendorId: 0x1209), // match
        ]);
        expect(d, isNotNull);
        expect(d!.vendorId, 0x1209);
      },
    );

    test(
      'class triplet disambiguation via requestDevice — CDC-ACM exact match',
      () async {
        debugBackend = FakeUsbBackend(
          devices: [_massStorage(), _hub(), _cdcAcm()],
        );
        final d = await requestDevice([
          const UsbDeviceSelector(klass: 0x02, subclass: 0x02, protocol: 0x01),
        ]);
        expect(d, isNotNull);
        expect(
          d!.vendorId,
          0x2341,
          reason: 'the triplet uniquely hits CDC-ACM',
        );
      },
    );
  });
}
