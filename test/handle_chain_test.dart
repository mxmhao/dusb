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

  group('claim object chain (happy path + endpoint view)', () {
    test(
      'claim → UsbInterface → endpoint: field-by-field + claimedInterfaces',
      () async {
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
        expect(inEp.pending, 0, reason: 'empty registry always 0');

        final outEp = iface.endpoint(0x02);
        expect(outEp, isA<UsbOutEndpoint>());
        expect(outEp.endpointAddress, 0x02);
        expect(outEp.endpointType, UsbEndpointType.bulk);

        await iface.release();
        await handle.close();
      },
    );

    test(
      'endpoint(): missing address NotFound; same number with only the other direction = direction-conflict ArgumentError',
      () async {
        final v = _vector('golden-winusb-demo-device');
        debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

        final iface = await (await (await listDevices()).single.open())
            .claimInterface(0);

        // Endpoint numbers 1/2 each have exactly one direction (0x81 IN / 0x02 OUT).
        expect(
          () => iface.endpoint(0x82),
          throwsA(isA<ArgumentError>()),
          reason:
              'endpoint 2 is OUT only — the 0x82 direction conflicts with the descriptor (argument error)',
        );
        expect(
          () => iface.endpoint(0x01),
          throwsA(isA<ArgumentError>()),
          reason:
              'endpoint 1 is IN only — the 0x01 direction conflicts with the descriptor (argument error)',
        );
        expect(
          () => iface.endpoint(0x03),
          throwsA(isA<UsbNotFoundException>()),
          reason: 'endpoint number 3 absent in both directions',
        );
        expect(() => iface.endpoint(0x00), throwsArgumentError);
        expect(
          () => iface.endpoint(0x91),
          throwsArgumentError,
          reason: 'reserved bits',
        );
      },
    );

    test(
      'detachAndClaimInterface: identical to claimInterface off Linux (no-op detach)',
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

    test('duplicate claim of the same number → UsbBusyException', () async {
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

    test(
      'claim conflicts and misses (public surface): busy / unregistered interface number',
      () async {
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
      },
    );

    test(
      'multi-interface device: other interfaces unaffected after releasing one, re-claim of the same number yields a new object',
      () async {
        debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

        final handle = await (await listDevices()).single.open();
        final iface0a = await handle.claimInterface(0);
        final iface1 = await handle.claimInterface(1);
        await iface0a.release();

        expect(handle.claimedInterfaces, [
          iface1,
        ], reason: 'release removes itself from the list');
        final iface0b = await handle.claimInterface(0);
        expect(
          identical(iface0b, iface0a),
          isFalse,
          reason: 're-claim returns a new object',
        );
        expect(handle.claimedInterfaces, containsAll([iface0b, iface1]));

        await handle.close();
      },
    );

    test('claim after device unplug: Disconnected fallback', () async {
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

  group('release lifecycle (async-semantics / scenario)', () {
    test('release frozen at initiation: calls arriving in the un-awaited '
        'release() window follow the same rule (mid-release — same rule as '
        'mid-return and post-return)', () async {
      debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

      final handle = await (await listDevices()).single.open();
      final iface = await handle.claimInterface(1);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;

      final releasing = iface
          .release(); // Not awaited — _released is set in the synchronous section.
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
        reason:
            'submit arriving in the mid-return window: Cancelled simulated completion',
      );
      expect(
        () => iface.endpoint(0x81),
        throwsStateError,
        reason:
            'non-transfer use in the mid-return window: synchronous StateError',
      );
      expect(
        () => inEp.allocateBuffer(64),
        throwsStateError,
        reason:
            'the endpoint dies with the interface: same for non-transfer members',
      );
      await releasing;
      // Same rules after the return completes (contrast half).
      await expectLater(
        inEp.submit(512),
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
    });

    test('open chain malformed descriptor tree: dispose reaps + Unknown '
        'wrapping (the open-chain half of the split-side alignment)', () async {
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
            contains('malformed device descriptor'),
          ),
        ),
      );
      // Cleanup face: open failure disposes immediately — no open-handle ledger residue in the fake.
      expect(
        device.openedHandles,
        isEmpty,
        reason: 'backendHandle.dispose already reaped',
      );
    });

    test(
      'release: return + claimedInterfaces update + second release idempotent without throwing',
      () async {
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
      },
    );

    test(
      'after release dead: every non-transfer access throws StateError synchronously (cached getters included)',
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

    test(
      'after release the submit family never reaches the system; completion side settles as simulated Cancelled',
      () async {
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
      },
    );

    test(
      'handle still alive after release: close is callable and required (two-level explicit contract)',
      () async {
        debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

        final handle = await (await listDevices()).single.open();
        final iface = await handle.claimInterface(0);
        await iface.release();

        expect(handle.claimedInterfaces, isEmpty);
        await handle
            .close(); // release does not replace close (pool/system handle reclamation belongs to close).
      },
    );
  });

  group('close lifecycle (async-semantics / scenario)', () {
    test(
      'close: idempotent (second call does not throw) + claimed interfaces die with it',
      () async {
        debugBackend = FakeUsbBackend(devices: [_twoInterfaceDevice()]);

        final handle = await (await listDevices()).single.open();
        final iface = await handle.claimInterface(1);
        await handle.close();

        await handle.close(); // Idempotent.
        // The interface dies with the handle: non-transfer access StateError; release is a device-level operation — same.
        expect(() => iface.descriptor, throwsStateError);
        expect(() => iface.release(), throwsStateError);
      },
    );

    test(
      'after close non-transfer use throws StateError synchronously (device-level operation family + synchronous members)',
      () async {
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
      },
    );

    test('detach/attach forwards to the backend', () async {
      final v = _vector('golden-winusb-demo-device');
      final fakeDev = fakeDeviceFromVector(v);
      debugBackend = FakeUsbBackend(devices: [fakeDev]);

      final handle = await (await listDevices()).single.open();
      await handle.detachKernelDriver(1);
      await handle.attachKernelDriver(1);

      expect(
        fakeDev.openedHandles.single.driverCalls,
        [('detach', 1), ('attach', 1)],
        reason:
            'public surface reaches the backend (real forwarding on Linux; the fake records it)',
      );
      await handle.close();
    });

    test(
      'after close the endpoint submit family settles as simulated Cancelled (never reaches the system)',
      () async {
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
      },
    );

    test(
      'close frozen at initiation: calls arriving in the un-awaited close() window follow the same rule (mid-close)',
      () async {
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
      },
    );
  });

  group('unopened-device query*String three states (scenario)', () {
    test(
      'valid: golden-vector three strings hit (temporary open + ep0 channel)',
      () async {
        final v = _vector('golden-usb-flash-datatraveler-3.0');
        debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

        final d = (await listDevices()).single;
        expect(await d.queryManufacturerString(), 'Kingston');
        expect(await d.queryProductString(), 'DataTraveler 3.0');
        expect(await d.querySerialNumberString(), 'E0D55EA57B7B5B16');
      },
    );

    test('no string index: iXxx = 0 → null (no query issued)', () async {
      final v = _vector('synthetic-device-no-string-indices');
      debugBackend = FakeUsbBackend(devices: [fakeDeviceFromVector(v)]);

      final d = (await listDevices()).single;
      expect(await d.queryManufacturerString(), isNull);
      expect(await d.queryProductString(), isNull);
      expect(await d.querySerialNumberString(), isNull);
    });

    test(
      'read failure: index present, string missing → exception passed through (valid indexes on the same device still hit)',
      () async {
        final v = _vector('golden-winusb-demo-device');
        final patched = Uint8List.fromList(v.deviceDescriptor)
          ..[14] = 9; // iManufacturer points at out-of-table index 9.
        debugBackend = FakeUsbBackend(
          devices: [
            FakeDevice(
              info: demoAnchor(nativeKey: 6).info,
              descriptors: {
                (1, 0): patched,
                (2, 0): v.configurations.single.$2,
              },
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
      },
    );

    test('device unplugged mid-query: Disconnected fallback', () async {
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

  group('handle-side malformed wrapping for string reads', () {
    // Same injection technique as the query-side S5 group: malformed
    // answers are injected as raw (3, index) bytes. The handle's two read
    // paths surface malformed answers as UsbInvalidDescriptorException (a
    // direct UsbException subtype); the query family and the open chain
    // keep surfacing them as Unknown. The message carries the segment
    // name; transfer outcomes (STALL / Disconnected) do not pass through
    // this wrapper.

    test(
      'getStringDescriptor: malformed string answer → UsbInvalidDescriptorException',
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
              contains('string descriptor'),
            ),
          ),
        );
        await handle.close();
      },
    );

    test(
      'getStringDescriptorSupportedLanguages: malformed LANGID answer → UsbInvalidDescriptorException',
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

    test(
      'handle-side malformed answers caught by UsbException, not by UsbUnknownException',
      () async {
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
          fail('a malformed answer must settle as a Future error');
        } on UsbUnknownException {
          fail(
            'after the retype, handle-side malformed answers no longer land in the Unknown bucket (a legal break in the unreleased window)',
          );
        } on UsbException catch (e) {
          caught = e;
        }
        expect(caught, isA<UsbInvalidDescriptorException>());
        await handle.close();
      },
    );
  });
}
