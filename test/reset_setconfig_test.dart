// Public-API regression for reset / setConfiguration: distinct completion
// types (in-flight and new submits end as UsbTransferInvalidated,
// device-level operations as UsbHandleInvalidated — isomorphic to
// disconnection but never surfacing Disconnected), the Busy precondition
// on setConfiguration (system-level), the effect killing handle IO while
// scoping only to the handle and derived objects (cached getters keep
// working; snapshot sources carry no dead flag), the close obligation
// surviving, activeConfigurationNumber (one GET_CONFIGURATION at open,
// tolerated like nusb's guess_active_config), and multi-configuration
// claim unlocking.
//
// Everything goes through the public API with a fake backend injected;
// contract-layer behavior is covered by fake_backend_test — this file is
// the core-orchestration regression. Each case resets the backend on
// setup and teardown.
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector get _vector => loadDescriptorVectors().singleWhere(
  (v) => v.name == 'golden-winusb-demo-device',
);

/// Standard request template (GET_STATUS shape).
UsbControlRequest get _statusRequest => UsbControlRequest(
  type: UsbRequestType.standard,
  recipient: UsbRecipient.device,
  request: 0,
);

/// Plain device (control transfers auto-succeed on the next turn).
FakeDevice _plainDevice({int nativeKey = 1}) =>
    fakeDeviceFromVector(_vector, nativeKey: nativeKey);

/// Held device (holdControlTransfers — the vehicle for scripting how
/// reset/setConfiguration settle in-flight control transfers).
FakeDevice _heldDevice({int nativeKey = 9}) => FakeDevice(
  info: demoAnchor(nativeKey: nativeKey).info,
  descriptors: {
    (1, 0): _vector.deviceDescriptor,
    for (final (i, cfg) in _vector.configurations.indexed) (2, i): cfg.$2,
  },
  strings: _vector.strings,
  holdControlTransfers: true,
);

Future<UsbDeviceHandle> _openSingle(FakeUsbBackend fake) async =>
    (await listDevices()).single.open();

// ----- Multi-configuration vector (device descriptor with bNumConfigurations = 2 plus two config blobs) -----

/// Clone of the device descriptor with bNumConfigurations (byte 17) set to [n].
Uint8List _deviceDescriptorWithConfigs(int n) {
  final out = Uint8List.fromList(_vector.deviceDescriptor);
  out[17] = n;
  return out;
}

/// Configuration 1 (cfgValue 1): interface 0 only (vendor-specific, no endpoints).
final Uint8List _configOne = Uint8List.fromList([
  9, 2, 18, 0, 1, 1, 0, 0x80, 50, // CONFIGURATION: wTotalLength 18, 1 interface
  9,
  4,
  0,
  0,
  0,
  0xff,
  0,
  0,
  0, //   interface 0 alt 0: vendor-specific, no endpoints
]);

/// Configuration 2 (cfgValue 2): interface 0 (CDC-data class, distinct from config 1) + interface 1.
final Uint8List _configTwo = Uint8List.fromList([
  9,
  2,
  27,
  0,
  2,
  2,
  0,
  0x80,
  50, // CONFIGURATION: wTotalLength 27, 2 interfaces
  9, 4, 0, 0, 0, 0x0a, 0, 0, 0, //   interface 0 alt 0: CDC-data, no endpoints
  9,
  4,
  1,
  0,
  0,
  0xff,
  0,
  0,
  0, //   interface 1 alt 0: vendor-specific, no endpoints
]);

/// Multi-configuration fake device (the current configuration is staged via
/// [activeConfiguration] — the GET_CONFIGURATION system answer source;
/// [hold] enables in-flight control completion scripting).
FakeDevice _multiConfigDevice({
  required int activeConfiguration,
  bool hold = false,
}) => FakeDevice(
  info: demoAnchor(nativeKey: 7).info,
  interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
  descriptors: {
    (1, 0): _deviceDescriptorWithConfigs(2),
    (2, 0): _configOne,
    (2, 1): _configTwo,
  },
  strings: _vector.strings,
  activeConfiguration: activeConfiguration,
  holdControlTransfers: hold,
);

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('activeConfigurationNumber (GET_CONFIGURATION at open)', () {
    test(
      'single-configuration device = the fake system answer (default 1)',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        expect(handle.activeConfigurationNumber, 1);
        await handle.close();
      },
    );

    test('multi-configuration device takes the system answer (= 2)', () async {
      final fake = FakeUsbBackend(
        devices: [_multiConfigDevice(activeConfiguration: 2)],
      );
      debugBackend = fake;
      final handle = await _openSingle(fake);
      expect(handle.activeConfigurationNumber, 2);
      await handle.close();
    });

    test('held single-configuration: GET_CONFIGURATION hangs into the 200ms timeout → falls back to the descriptor value'
        ' (the open-chain fallback path testable for the first time)', () async {
      // The system state is deliberately 2: the direct answer (the fake's
      // pre-narrowing distortion) would give 2, while the timeout fallback
      // takes the descriptor's bConfigurationValue = 1 — the value split is
      // the behavior-level tell for which path ran, not a timing argument.
      final held = _heldDevice()..activeConfiguration = 2;
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final sw = Stopwatch()..start();
      final handle = await _openSingle(fake);
      sw.stop();
      expect(
        handle.activeConfigurationNumber,
        1,
        reason:
            'timeout fallback = single-configuration guess (the fault-tolerant equivalent of nusb guess_active_config)',
      );
      expect(
        sw.elapsedMilliseconds,
        greaterThanOrEqualTo(190),
        reason:
            'the fallback path is triggered by the bounded 200ms timeout (a hard limit in the handle.dart open chain —'
            ' living proof of the cost ceiling of "a pathological device slows open by 200ms")',
      );
      // The claim chain stays intact (the fallback value lands on config 1's interface face).
      final iface = await handle.claimInterface(0);
      await iface.release();
      await handle.close();
    });

    test(
      'held multi-configuration: the timeout fallback surfaces 0 (nothing to guess from) + unconfigured no-interface-face claim NotFound',
      () async {
        final held = _multiConfigDevice(activeConfiguration: 2, hold: true);
        final fake = FakeUsbBackend(devices: [held]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        expect(
          handle.activeConfigurationNumber,
          0,
          reason:
              'the multi-configuration failure face surfaces 0 (same as unwrap_or(0) — an abnormal device'
              ' state 0 and genuinely unconfigured are indistinguishable, documented as such)',
        );
        await expectLater(
          handle.claimInterface(0),
          throwsA(isA<UsbNotFoundException>()),
          reason:
              'unconfigured (0) has no interface face — the system side provides no interface service',
        );
        await handle.close();
      },
    );
  });

  group('multi-configuration claim unlocking (active-configuration verdict)', () {
    test(
      'active = 2: claiming interface 1 hits the configuration 2 interface face',
      () async {
        final fake = FakeUsbBackend(
          devices: [_multiConfigDevice(activeConfiguration: 2)],
        );
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(1);
        expect(iface.interfaceNumber, 1);
        expect(iface.descriptor.interfaceClass, 0xff);
        // Interface 0's descriptor comes from config 2 (CDC-data), distinguishable from config 1's 0xff.
        final iface0 = await handle.claimInterface(0);
        expect(iface0.descriptor.interfaceClass, 0x0a);
        await iface.release();
        await iface0.release();
        await handle.close();
      },
    );

    test(
      'GET_CONFIGURATION query failure (STALL): the single configuration falls back to the descriptor value, claim chain unbroken',
      () async {
        final device = _plainDevice()..configurationQueryFails = true;
        final fake = FakeUsbBackend(devices: [device]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        // The fallback is the single configuration's bConfigurationValue
        // (the tolerated equivalent of nusb's guess_active_config: always
        // send the query, fall back on failure, keep the claim chain alive).
        expect(handle.activeConfigurationNumber, 1);
        final iface = await handle.claimInterface(0);
        expect(iface.interfaceNumber, 0);
        await iface.release();
        await handle.close();
      },
    );

    test(
      'active = 1: interface 1 not in the active configuration → NotFound',
      () async {
        final fake = FakeUsbBackend(
          devices: [_multiConfigDevice(activeConfiguration: 1)],
        );
        debugBackend = fake;
        final handle = await _openSingle(fake);
        await expectLater(
          handle.claimInterface(1),
          throwsA(isA<UsbNotFoundException>()),
        );
        await handle.close();
      },
    );

    test('active = 0 (unconfigured): no interface face → NotFound', () async {
      final fake = FakeUsbBackend(
        devices: [_multiConfigDevice(activeConfiguration: 0)],
      );
      debugBackend = fake;
      final handle = await _openSingle(fake);
      await expectLater(
        handle.claimInterface(0),
        throwsA(isA<UsbNotFoundException>()),
      );
      await handle.close();
    });
  });

  group('reset teardown: distinct types, never hangs', () {
    test(
      'taking effect invalidates handle IO: device-level operations settle as HandleInvalidated (not Disconnected)',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        await handle.reset();

        final invalid = isA<UsbHandleInvalidatedException>();
        await expectLater(
          handle.controlTransferIn(_statusRequest, 2, timeout: null),
          throwsA(invalid),
        );
        await expectLater(handle.claimInterface(0), throwsA(invalid));
        await expectLater(
          handle.getDescriptor(descriptorType: 1, descriptorIndex: 0),
          throwsA(invalid),
        );
        await expectLater(handle.getStringDescriptor(1), throwsA(invalid));
        await expectLater(handle.reset(), throwsA(invalid));
        await expectLater(handle.setConfiguration(1), throwsA(invalid));

        // Type-separation assertion face: no Disconnected anywhere in the
        // family — reset is self-induced and the device is physically present.
        await expectLater(
          handle.controlTransferIn(_statusRequest, 2, timeout: null),
          throwsA(
            isA<UsbHandleInvalidatedException>().having(
              (e) => e,
              'type',
              isNot(isA<UsbDisconnectedException>()),
            ),
          ),
        );
        await handle.close(); // The close obligation still applies.
      },
    );

    test(
      'in-flight control transfers settle as TransferInvalidated (not Disconnected)',
      () async {
        final fake = FakeUsbBackend(devices: [_heldDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
        final resetting = handle.reset();
        await expectLater(
          ctrl,
          throwsA(
            isA<UsbTransferInvalidatedException>().having(
              (e) => e,
              'type separation',
              isNot(isA<UsbTransferDisconnectedException>()),
            ),
          ),
        );
        await resetting;
        await handle.close();
      },
    );

    test(
      'the interface dies with the handle: submit family Invalidated, interface-level operations HandleInvalidated,'
      ' release idempotent, cached getters as usual',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        // Golden vector: interface 0 bulk IN 0x81 (the endpoint view is taken
        // before reset — endpoint() does no IO; it is only the submit entry).
        final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
        await handle.reset();

        // The submit family (no transfer plane yet — the frozen path is the
        // completion face): settled as Invalidated from the completion side,
        // with the same type separation.
        await expectLater(
          endpoint.read(64),
          throwsA(isA<UsbTransferInvalidatedException>()),
        );
        // Interface-level control and the alt-setting family are device-level operations (ep0 route).
        await expectLater(
          iface.controlTransferIn(_statusRequest, 2, timeout: null),
          throwsA(isA<UsbHandleInvalidatedException>()),
        );
        await expectLater(
          iface.queryAltSetting(),
          throwsA(isA<UsbHandleInvalidatedException>()),
        );
        // The release path is unobstructed: release succeeds idempotently.
        await iface.release();
        // Cached getters keep working (what dies is IO, not the snapshot
        // data). Value assertions: the former isNotNull/>=0/isA trio was
        // always true — zero discriminating power; a reset that wrongly
        // dead-flagged the snapshot layer would not have gone red.
        expect(iface.interfaceNumber, 0);
        expect(handle.deviceDescriptor.vendorId, 0x1234);
        expect(handle.activeConfigurationNumber, 1);
        // claimed snapshot status quo: an interface killed by reset takes the
        // idempotent short-circuit on release (the system-side interface is
        // already gone with re-enumeration, nothing to return), the _claims
        // ledger is not rolled back, and the dead interface object stays in
        // the snapshot. Pin that status quo (identical object, always one).
        expect(handle.claimedInterfaces, hasLength(1));
        expect(identical(handle.claimedInterfaces.single, iface), isTrue);
        await handle.close();
      },
    );

    test(
      'invalidated gate full-member sweep (test-review batch: only 5 of the 13 gates pinned before)',
      () async {
        // Every _invalidatedError site in handle.dart: earlier tests covered
        // only queryAltSetting / controlTransferIn / getStringDescriptor /
        // claim / reset / setConfiguration; this test adds the remaining
        // members (all called after reset has taken effect — every one must
        // be a UsbHandleInvalidated Future error).
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
        await handle.reset();

        // Four handle-level members.
        await expectLater(
          handle.detachKernelDriver(0),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'detachKernelDriver invalidated gate',
        );
        await expectLater(
          handle.attachKernelDriver(0),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'attachKernelDriver invalidated gate',
        );
        await expectLater(
          handle.getStringDescriptorSupportedLanguages(timeout: null),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'getStringDescriptorSupportedLanguages invalidated gate',
        );
        await expectLater(
          handle.controlTransferOut(_statusRequest, timeout: null),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'handle-level controlTransferOut invalidated gate',
        );
        await expectLater(
          handle.detachAndClaimInterface(0),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'detachAndClaimInterface invalidated gate',
        );
        // Two interface-level members + endpoint clearHalt.
        await expectLater(
          iface.setAltSetting(0),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'interface-level setAltSetting invalidated gate',
        );
        await expectLater(
          iface.controlTransferOut(_statusRequest, timeout: null),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'interface-level controlTransferOut invalidated gate',
        );
        await expectLater(
          endpoint.clearHalt(),
          throwsA(isA<UsbHandleInvalidatedException>()),
          reason: 'clearHalt invalidated gate',
        );
        await handle.close();
      },
    );

    test(
      'close stays callable and must be called (the reclamation obligation survives); after close the end state wins'
      ' (synchronous StateError)',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        await handle.reset();
        await handle.close();
        // The close end-state wins over invalidated (synchronous StateError for non-transfer use).
        expect(() => handle.reset(), throwsStateError);
        expect(() => handle.setConfiguration(1), throwsStateError);
        expect(() => handle.activeConfigurationNumber, throwsStateError);
      },
    );

    group(
      'dead-state matrix missing cells (conflict cell invalidated+closed, interface face pinned for the first time)',
      () {
        // Matrix inventory: the pure states (released / closed / invalidated)
        // are covered by the handle_chain_test groups and the reset group
        // above; the combination cell (reset then close) was pinned on the
        // handle face only (the three assertions in the test above) — the
        // interface face (release / submit / cached getters / control family
        // / stream subscription) was fully missing. This group fills it and
        // pins the behavior baseline for the two ranking disagreements.
        test(
          'conflict combination: release throws StateError (dead owner first), submit settles as'
          ' Invalidated (invalidated first on the message face) — living proof of the two ranking disagreements',
          () async {
            final fake = FakeUsbBackend(devices: [_plainDevice()]);
            debugBackend = fake;
            final handle = await _openSingle(fake);
            final iface = await handle.claimInterface(0);
            final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
            await handle.reset();
            await handle.close();

            // release: dead-owner-first (synchronous StateError) — the same
            // object that succeeds idempotently in the pure-invalidated state
            // flips face when the death causes combine; no single total
            // ordering satisfies both sides, and the behavior is pinned here.
            expect(() => iface.release(), throwsStateError);
            // The submit family: Invalidated type with the invalidated wording
            // (not close's Cancelled / "handle closed" message) — the other
            // side of the ranking.
            await expectLater(
              endpoint.read(64),
              throwsA(
                isA<UsbTransferInvalidatedException>().having(
                  (e) => e.message,
                  'message',
                  contains('reset/setConfiguration'),
                ),
              ),
            );
          },
        );

        test(
          'conflict combination: cached getters and the interface-level control family throw synchronous StateError'
          ' (the guard intercepts dead-owner first — not the HandleInvalidated async channel)',
          () async {
            final fake = FakeUsbBackend(devices: [_plainDevice()]);
            debugBackend = fake;
            final handle = await _openSingle(fake);
            final iface = await handle.claimInterface(0);
            await handle.reset();
            await handle.close();

            // Cached getters: dead with the owner in the combination (contrast
            // the pure-invalidated case where they keep working).
            expect(() => iface.interfaceNumber, throwsStateError);
            expect(() => iface.descriptor, throwsStateError);
            // control / alt family: the guard intercepts dead-owner before the
            // invalidated channel — synchronous StateError, not the
            // HandleInvalidated Future error of the pure-invalidated state.
            expect(
              () => iface.controlTransferIn(_statusRequest, 2, timeout: null),
              throwsStateError,
            );
            expect(() => iface.queryAltSetting(), throwsStateError);
          },
        );

        test(
          'conflict combination mid-close window (close not awaited after reset): the same criterion live-reads _closed'
          ' (derived views must read live, not freeze fields at kill time)',
          () async {
            final fake = FakeUsbBackend(devices: [_plainDevice()]);
            debugBackend = fake;
            final handle = await _openSingle(fake);
            final iface = await handle.claimInterface(0);
            final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
            await handle.reset();

            final closing = handle
                .close(); // Not awaited — _closed is set in the
            // synchronous section while _killByOwnerClose runs only after close's
            // first await (the mid-close window). Calls arriving inside the window
            // see the same verdict as the end state: live-read _closed timing.
            expect(() => iface.release(), throwsStateError);
            await expectLater(
              endpoint.read(64),
              throwsA(isA<UsbTransferInvalidatedException>()),
            );
            expect(() => iface.interfaceNumber, throwsStateError);
            await closing;
          },
        );

        test(
          'invalidated pure-state new stream subscription: Invalidated error stream +'
          ' setNumTransfers StateError (frozen stream × invalidated death-cause cell)',
          () async {
            final fake = FakeUsbBackend(devices: [_plainDevice()]);
            debugBackend = fake;
            final handle = await _openSingle(fake);
            final iface = await handle.claimInterface(0);
            final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
            await handle.reset();

            final errors = <Object>[];
            final s = endpoint.stream();
            final sub = s.listen((_) {}, onError: errors.add);
            await Future<void>.delayed(Duration.zero);
            expect(errors.single, isA<UsbTransferInvalidatedException>());
            expect(
              () => s.setNumTransfers(2),
              throwsStateError,
              reason:
                  'a frozen stream always throws StateError — the invalidated death cause follows the same rule',
            );
            await sub.cancel();
            await handle.close();
          },
        );

        test(
          'closed-state new stream subscription: Cancelled error stream + setNumTransfers'
          ' StateError (the symmetric cell of the released shape — stream_sink_test pins only the release death cause)',
          () async {
            final fake = FakeUsbBackend(devices: [_plainDevice()]);
            debugBackend = fake;
            final handle = await _openSingle(fake);
            final iface = await handle.claimInterface(0);
            final endpoint = iface.endpoint(0x81) as UsbInEndpoint;
            await handle.close();

            final errors = <Object>[];
            final s = endpoint.stream();
            final sub = s.listen((_) {}, onError: errors.add);
            await Future<void>.delayed(Duration.zero);
            expect(errors.single, isA<UsbTransferCancelledException>());
            expect(() => s.setNumTransfers(2), throwsStateError);
            await sub.cancel();
          },
        );
      },
    );
  });

  group('setConfiguration', () {
    test(
      'precondition violation: already claimed → Busy (system-level)',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        await expectLater(
          handle.setConfiguration(1),
          throwsA(isA<UsbBusyException>()),
        );
        // The precondition violation does not take effect: the handle is not killed (iface still usable).
        expect(iface.interfaceNumber, 0);
        await iface.release();
        await handle.close();
      },
    );

    test(
      'precondition violation: non-exclusive (another handle on the same device present) → Busy; admitted after exclusivity is restored',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final devices = await listDevices();
        final handle = await devices.single.open();
        final other = await devices.single
            .open(); // Second handle on the same device (the non-exclusive face).
        await expectLater(
          handle.setConfiguration(1),
          throwsA(isA<UsbBusyException>()),
        );
        expect(handle.activeConfigurationNumber, 1); // Not in effect.
        await other.close(); // The other handle exits → exclusivity restored.
        await handle.setConfiguration(1); // Allowed through.
        await handle.close();
      },
    );

    test(
      'configuration value does not exist → NotFound (fake system-side existence per the descriptor table)',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        await expectLater(
          handle.setConfiguration(0x7f),
          throwsA(isA<UsbNotFoundException>()),
        );
        expect(handle.activeConfigurationNumber, 1); // Not in effect.
        await handle.close();
      },
    );

    test(
      'parameter domain: configurationValue outside 0–0xff throws ArgumentError synchronously',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        expect(() => handle.setConfiguration(-1), throwsArgumentError);
        expect(() => handle.setConfiguration(0x100), throwsArgumentError);
        // 0 and 0xff are legal domain values (0 = unconfigured — the
        // semantics are the system's); actually applying one would kill the
        // handle, which is out of scope for this argument-domain case.
        await handle.close();
      },
    );

    test(
      'taking effect: activeConfigurationNumber written back + handle IO invalidated (HandleInvalidated)'
      ' + in-flight control transfers TransferInvalidated',
      () async {
        final fake = FakeUsbBackend(
          devices: [_multiConfigDevice(activeConfiguration: 1, hold: true)],
        );
        debugBackend = fake;
        final handle = await _openSingle(fake);
        // Held multi-config: the open chain's GET_CONFIGURATION hangs into
        // the 200ms timeout → fallback 0. The focus here is the effect's
        // write-back; the initial fallback value does not affect the
        // assertions.
        expect(handle.activeConfigurationNumber, 0);
        final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
        final reconfiguring = handle.setConfiguration(2);
        await expectLater(
          ctrl,
          throwsA(isA<UsbTransferInvalidatedException>()),
        );
        await reconfiguring;
        expect(
          handle.activeConfigurationNumber,
          2,
        ); // Effect writes the cache back.
        await expectLater(
          handle.controlTransferIn(_statusRequest, 2, timeout: null),
          throwsA(isA<UsbHandleInvalidatedException>()),
        );
        await handle.close(); // The close obligation survives.
      },
    );
  });
}
