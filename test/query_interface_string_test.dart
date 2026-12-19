// queryInterfaceString face (core × fake): the core orchestration —
// active-config preamble, config descriptor parsing and mismatch
// validation, first-alt-setting iInterface resolution, and string
// descriptor reads. The three-platform hardware batches run on the dev
// machines.
//
// Seams: (1) positive hit + first-alt rule, (2) zero value → null with
// no IO, (3) missing interface number → NotFound, (4) unconfigured →
// NotFound with distinct wording, (5) active-value mismatch → Unknown,
// (6) read-failure passthrough + unplug fallback. The Windows
// non-usbccgp getter shape is pinned in windows_pure_test (a pure
// function face, runnable on all platforms).
//
// The S5 group covers malformed-descriptor wrapping on the query side
// (four paths; the two handle-side paths live in handle_chain_test).
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

/// Fetch a single vector by its in-file name (the stable anchor test names refer to).
DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('S4: queryInterfaceString', () {
    test(
      '① positive hit: the first alt setting iInterface string (same-number alt1 stays out)',
      () async {
        final v = _vector('synthetic-config-iinterface-matrix');
        debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

        final d = (await listDevices()).single;
        // IF0 has alt0 (iInterface=2) and alt1 (iInterface=3): the first
        // alt's string is the one served — alt1's "IF0 ALT1" staying out is
        // the first-alt rule proven.
        expect(await d.queryInterfaceString(0), 'IF0 ALT0');
      },
    );

    test(
      '② zero value: iInterface = 0 → null (no string read — the short-circuit proven)',
      () async {
        final v = _vector('synthetic-config-iinterface-matrix');
        debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

        final d = (await listDevices()).single;
        // IF1's iInterface is 0 and the vector's strings have no index 0 —
        // if the core failed to short-circuit and did read, the fake would
        // serve the LANGID descriptor (the type-3 index-0 special answer)
        // → non-null → red.
        expect(await d.queryInterfaceString(1), isNull);
      },
    );

    test(
      '③ interface number absent → UsbNotFoundException (the same type as claim)',
      () async {
        final v = _vector('synthetic-config-iinterface-matrix');
        debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

        final d = (await listDevices()).single;
        // The matrix has only IF0 / IF1 — number 2 is not in the active config.
        await expectLater(
          d.queryInterfaceString(2),
          throwsA(isA<UsbNotFoundException>()),
        );
      },
    );

    test(
      '④ unconfigured (current value 0) → UsbNotFoundException (the message states unconfigured)',
      () async {
        final v = _vector('synthetic-config-iinterface-matrix');
        final device = fakeDeviceFromVector(v);
        device.activeConfiguration =
            0; // The GET_CONFIGURATION current-value source (fake system state).
        debugBackend = FakeUsbBackend(devices: [device]);

        final d = (await listDevices()).single;
        await expectLater(
          d.queryInterfaceString(0),
          throwsA(
            isA<UsbNotFoundException>().having(
              (e) => e.message,
              'message',
              contains('unconfigured'),
            ),
          ),
        );
      },
    );

    test(
      '⑤ active-value mismatch → UsbUnknownException (the device-state data-inconsistency bucket)',
      () async {
        final v = _vector('synthetic-config-iinterface-matrix');
        final blob = v.configurations.single.$2; // bConfigurationValue = 1.
        final device = FakeDevice(
          info: demoAnchor(nativeKey: 7).info,
          descriptors: {
            (1, 0): v.deviceDescriptor,
            (2, 0): blob,
            (
              2,
              1,
            ): blob, // Where activeConfig=2 points — the value is still 1 → mismatch.
          },
          strings: v.strings,
        )..activeConfiguration = 2;
        debugBackend = FakeUsbBackend(devices: [device]);

        final d = (await listDevices()).single;
        await expectLater(
          d.queryInterfaceString(0),
          throwsA(isA<UsbUnknownException>()),
        );
      },
    );

    test(
      '⑥a read-failure passthrough: iInterface points off the table → STALL',
      () async {
        final v = _vector('synthetic-config-iinterface-matrix');
        final device = FakeDevice(
          info: demoAnchor(nativeKey: 8).info,
          descriptors: {
            (1, 0): v.deviceDescriptor,
            (2, 0): v.configurations.single.$2,
          },
          strings: {
            3: 'IF0 ALT1', // The string table lacks index 2 (what IF0 alt0's iInterface points at).
          },
        );
        debugBackend = FakeUsbBackend(devices: [device]);

        final d = (await listDevices()).single;
        await expectLater(
          d.queryInterfaceString(0),
          throwsA(isA<UsbStallException>()),
        );
      },
    );

    test('⑥b device unplugged mid-query: Disconnected fallback', () async {
      final device = fakeDeviceFromVector(
        _vector('synthetic-config-iinterface-matrix'),
        nativeKey: 9,
      );
      final fake = FakeUsbBackend(devices: [device]);
      debugBackend = fake;

      final d = (await listDevices()).single;
      fake.unplug(device);
      await expectLater(
        d.queryInterfaceString(0),
        throwsA(isA<UsbDisconnectedException>()),
      );
    });
  });

  group(
    'S5: malformed-descriptor wrapping (the convenience-family unified bucket)',
    () {
      // Technique: raw (3, index) byte overrides — the strings table only
      // serves valid encodings, so malformed answers (wrong type /
      // truncation) are injected via _descriptors. The typed assertion is
      // UsbUnknownException with the descriptor segment name in the
      // message; transfer outcomes (STALL / Disconnected) do not pass
      // through this wrapper — the passthrough pins live in the group
      // above, separate from the malformed face.

      test(
        '① device leg: malformed device descriptor → UsbUnknownException (queryManufacturerString)',
        () async {
          final device = FakeDevice(
            info: demoAnchor(nativeKey: 10).info,
            descriptors: {
              (1, 0): Uint8List.fromList([
                0x12,
                0x01,
              ]), // Truncated: 2 bytes < 18.
            },
            strings: {},
          );
          debugBackend = FakeUsbBackend(devices: [device]);

          final d = (await listDevices()).single;
          await expectLater(
            d.queryManufacturerString(),
            throwsA(
              isA<UsbUnknownException>().having(
                (e) => e.message,
                'message',
                contains('device descriptor'),
              ),
            ),
          );
        },
      );

      test(
        '② config leg: malformed configuration descriptor → UsbUnknownException (queryInterfaceString)',
        () async {
          final device = FakeDevice(
            info: demoAnchor(nativeKey: 11).info,
            descriptors: {
              (2, 0): Uint8List.fromList([8, 0x02]), // Truncated: 2 bytes < 9.
            },
            strings: {},
          );
          debugBackend = FakeUsbBackend(devices: [device]);

          final d = (await listDevices()).single;
          await expectLater(
            d.queryInterfaceString(0),
            throwsA(
              isA<UsbUnknownException>().having(
                (e) => e.message,
                'message',
                contains('configuration descriptor'),
              ),
            ),
          );
        },
      );

      test(
        '③ string leg (the three query*String members): malformed string descriptor → UsbUnknownException',
        () async {
          final v = _vector('golden-usb-flash-datatraveler-3.0');
          final device = FakeDevice(
            info: demoAnchor(nativeKey: 12).info,
            descriptors: {
              (1, 0): v.deviceDescriptor, // Valid: iManufacturer = 1.
              (3, 1): Uint8List.fromList([0x02, 0x01]), // Type not 3 (0x01).
            },
            strings: v.strings,
          );
          debugBackend = FakeUsbBackend(devices: [device]);

          final d = (await listDevices()).single;
          await expectLater(
            d.queryManufacturerString(),
            throwsA(
              isA<UsbUnknownException>().having(
                (e) => e.message,
                'message',
                contains('string descriptor'),
              ),
            ),
          );
        },
      );

      test(
        '④ string leg (queryInterfaceString): malformed string descriptor → UsbUnknownException',
        () async {
          final v = _vector('synthetic-config-iinterface-matrix');
          final device = FakeDevice(
            info: demoAnchor(nativeKey: 13).info,
            descriptors: {
              (1, 0): v.deviceDescriptor,
              (2, 0): v
                  .configurations
                  .single
                  .$2, // bConfigurationValue = 1, matching the current value.
              (3, 2): Uint8List.fromList([
                0x02,
                0x01,
              ]), // What IF0's iInterface points at; type not 3.
            },
            strings: v.strings,
          );
          debugBackend = FakeUsbBackend(devices: [device]);

          final d = (await listDevices()).single;
          await expectLater(
            d.queryInterfaceString(0),
            throwsA(
              isA<UsbUnknownException>().having(
                (e) => e.message,
                'message',
                contains('string descriptor'),
              ),
            ),
          );
        },
      );
    },
  );
}
