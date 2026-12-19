// Public-API regression for control transfers: device-level and
// interface-level controlIn/Out, the timeout extremes (null = no timeout,
// Duration.zero = immediate timeout), argument validation, cross-family
// error attribution (Cancelled on close is a transfer-family outcome;
// device-level failures like disconnection are device-family), close-time
// Cancelled, string descriptor three-state reads, and the alt-setting
// family.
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

/// GET_CONFIGURATION standard shape (shared by the groups below to narrow the assertion surface).
UsbControlRequest get _getConfigurationRequest => UsbControlRequest(
  type: UsbRequestType.standard,
  recipient: UsbRecipient.device,
  request: 0x08,
);

/// Plain device (control transfers auto-succeed on the next turn).
FakeDevice _plainDevice({int nativeKey = 1}) =>
    fakeDeviceFromVector(_vector, nativeKey: nativeKey);

/// Held device (holdControlTransfers — the vehicle for scripting in-flight control-transfer completions).
FakeDevice _heldDevice({int nativeKey = 9}) => FakeDevice(
  info: demoAnchor(nativeKey: nativeKey).info,
  descriptors: {
    (1, 0): _vector.deviceDescriptor,
    for (final (i, cfg) in _vector.configurations.indexed) (2, i): cfg.$2,
  },
  strings: _vector.strings,
  holdControlTransfers: true,
);

/// Two-interface held device (UVC vector tree; interfaces 0/1 claimable via
/// the public API, and interface 0 owns an 0x87 interrupt IN endpoint for
/// endpoint-face assertions).
FakeDevice _heldTwoIfaceDevice() {
  final uvc = loadDescriptorVectors().singleWhere(
    (v) => v.name == 'golden-linux-bison-uvc-camera',
  );
  return FakeDevice(
    info: demoAnchor(nativeKey: 10).info,
    descriptors: {
      (1, 0): uvc.deviceDescriptor,
      for (final (i, cfg) in uvc.configurations.indexed) (2, i): cfg.$2,
    },
    interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
    holdControlTransfers: true,
  );
}

Future<UsbDeviceHandle> _openSingle(FakeUsbBackend fake) async =>
    (await listDevices()).single.open();

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('control transfer normal paths (device-level + interface-level)', () {
    test(
      'device-level IN zero-filled / OUT full ACK / OUT no data stage',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);

        final status = await handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        expect(
          status,
          Uint8List(2),
          reason: 'fake auto-success = zero-filled to the requested length',
        );

        final acked = await handle.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.vendor,
            recipient: UsbRecipient.device,
            request: 0x55,
          ),
          data: Uint8List.fromList([1, 2, 3]),
          timeout: null,
        );
        expect(acked, 3);

        // Zero data phase (wLength 0): ACK 0. The macOS backend must not pass
        // a null pData — zero-length requests still use a 1-byte dummy buffer.
        final zlp = await handle.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.vendor,
            recipient: UsbRecipient.device,
            request: 0x56,
          ),
          timeout: null,
        );
        expect(zlp, 0);

        await handle.close();
      },
    );

    test(
      'interface-level controlIn·Out: same semantics (macOS/Linux via device-level ep0)',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);

        final report = await iface.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.klass,
            recipient: UsbRecipient.interface,
            request: 0x01,
            index: 0,
          ),
          4,
          timeout: null,
        );
        expect(report, Uint8List(4));

        final acked = await iface.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.klass,
            recipient: UsbRecipient.interface,
            request: 0x09,
            index: 0,
          ),
          data: Uint8List.fromList([9, 9]),
          timeout: null,
        );
        expect(acked, 2);

        await iface.release();
        await handle.close();
      },
    );
  });

  group('timeout extremes (null = untimed / Duration.zero = immediate timeout)', () {
    test(
      'Duration.zero: device-level and interface-level both throw UsbControlTimeoutException, '
      'never reaching the system (the 0ms timer fires before anything else)',
      () async {
        // Held device: if Duration.zero were not intercepted in the core, the
        // transfer would hang (a test-timeout failure); correct interception
        // settles it immediately, independent of fake behavior.
        final held = _heldDevice();
        final fake = FakeUsbBackend(devices: [held]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);

        await expectLater(
          handle.controlTransferIn(_statusRequest, 2, timeout: Duration.zero),
          throwsA(isA<UsbControlTimeoutException>()),
        );
        await expectLater(
          handle.controlTransferOut(_statusRequest, timeout: Duration.zero),
          throwsA(isA<UsbControlTimeoutException>()),
        );
        await expectLater(
          iface.controlTransferIn(_statusRequest, 2, timeout: Duration.zero),
          throwsA(isA<UsbControlTimeoutException>()),
        );

        await handle.close();
      },
    );

    test(
      'Duration.zero: control-class descriptor reads follow the same rule (getDescriptor / getStringDescriptor)',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);

        await expectLater(
          handle.getDescriptor(
            descriptorType: 1,
            descriptorIndex: 0,
            timeout: Duration.zero,
          ),
          throwsA(isA<UsbControlTimeoutException>()),
        );
        await expectLater(
          handle.getStringDescriptor(1, timeout: Duration.zero),
          throwsA(isA<UsbControlTimeoutException>()),
        );

        await handle.close();
      },
    );

    test(
      'timeout: null = untimed: no timer interference (suspends until disconnect teardown)',
      () async {
        final held = _heldDevice();
        final fake = FakeUsbBackend(devices: [held]);
        debugBackend = fake;
        final handle = await _openSingle(fake);

        // Explicit null = no timeout (no default since the parameter became
        // required — the choice is explicit).
        final ctrl = handle.controlTransferIn(_statusRequest, 2, timeout: null);
        var settled = false;
        unawaited(
          ctrl.then((_) => settled = true, onError: (_) => settled = true),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          settled,
          isFalse,
          reason: 'untimed installs no timer — still in flight after 30ms',
        );

        fake.unplug(
          held,
        ); // The way out besides cancellation: disconnect completion.
        await expectLater(ctrl, throwsA(isA<UsbDisconnectedException>()));
        await handle.close();
      },
    );
  });

  group(
    'parameter validation (synchronous ArgumentError — a parameter error is not a transfer outcome)',
    () {
      test(
        'length / data domains (wLength ≤ 65535) and request field domains',
        () async {
          final fake = FakeUsbBackend(devices: [_plainDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          expect(
            () =>
                handle.controlTransferIn(_statusRequest, 65536, timeout: null),
            throwsArgumentError,
          );
          expect(
            () => handle.controlTransferIn(_statusRequest, -1, timeout: null),
            throwsArgumentError,
          );
          expect(
            () => handle.controlTransferOut(
              _statusRequest,
              data: Uint8List(65536),
              timeout: null,
            ),
            throwsArgumentError,
          );
          expect(
            () => handle.controlTransferOut(
              UsbControlRequest(
                type: UsbRequestType.standard,
                recipient: UsbRecipient.device,
                request: 256,
              ),
              timeout: null,
            ),
            throwsArgumentError,
          );
          expect(
            () => handle.controlTransferOut(
              UsbControlRequest(
                type: UsbRequestType.standard,
                recipient: UsbRecipient.device,
                request: 0,
                value: 65536,
              ),
              timeout: null,
            ),
            throwsArgumentError,
          );
          expect(
            () => handle.controlTransferOut(
              UsbControlRequest(
                type: UsbRequestType.standard,
                recipient: UsbRecipient.device,
                request: 0,
                index: 65536,
              ),
              timeout: null,
            ),
            throwsArgumentError,
          );
          expect(
            () => handle.controlTransferIn(
              _statusRequest,
              2,
              timeout: const Duration(milliseconds: -1),
            ),
            throwsArgumentError,
            reason: 'a negative duration is not a legal timeout',
          );

          await handle.close();
        },
      );

      test(
        'interface-level validates the same way (incl. alt setting domain 0–255)',
        () async {
          final fake = FakeUsbBackend(devices: [_plainDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);
          final iface = await handle.claimInterface(0);

          expect(
            () => iface.controlTransferIn(_statusRequest, 65536, timeout: null),
            throwsArgumentError,
          );
          expect(() => iface.setAltSetting(256), throwsArgumentError);
          expect(() => iface.setAltSetting(-1), throwsArgumentError);

          await iface.release();
          await handle.close();
        },
      );
    },
  );

  group('error family cross-family attribution (types follow the mechanism)', () {
    test(
      'disconnect: in-flight and later calls both throw UsbDisconnectedException (device-level family)',
      () async {
        final held = _heldDevice();
        final fake = FakeUsbBackend(devices: [held]);
        debugBackend = fake;
        final handle = await _openSingle(fake);

        final inFlight = handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        fake.unplug(held);
        await expectLater(inFlight, throwsA(isA<UsbDisconnectedException>()));
        // New calls after disconnect: a device-level failure, not the transfer family (cross-family gap).
        await expectLater(
          handle.controlTransferIn(_statusRequest, 2, timeout: null),
          throwsA(
            allOf(
              isA<UsbDisconnectedException>(),
              isNot(isA<UsbTransferException>()),
            ),
          ),
        );
        await handle.close();
      },
    );

    test(
      'close teardown: in-flight control transfer UsbTransferCancelledException (transfer family)'
      ' — type-separated from device-level failures; a blanket catch UsbException nets them all',
      () async {
        final fake = FakeUsbBackend(devices: [_heldDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);

        final inFlight = handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final closing = handle.close();
        await expectLater(
          inFlight,
          throwsA(
            allOf(
              isA<UsbTransferCancelledException>(),
              isA<UsbTransferException>(),
            ),
          ),
          reason:
              'the Cancelled teardown of a control transfer belongs to the transfer family (spans both families)',
        );
        await closing;
      },
    );
  });

  group(
    'UsbControlException marker interface — the complete catch face for control transfer failures',
    () {
      test(
        'exactly ten types attached (six device-level + two transfer-level + two control subtypes); shared types are not attached',
        () {
          // The attached set, member by member: attaching the marker interface is
          // purely additive (implements only, inheritance unchanged); Stall and
          // Fault gained control-path-specific subtypes whose endpoint paths still
          // throw the parent type.
          const attached = <UsbException>[
            UsbDisconnectedException('x'),
            UsbControlTimeoutException('x'),
            UsbIncompatibleDriverException('x'),
            UsbUnsupportedException('x'),
            UsbHandleInvalidatedException('x'),
            UsbUnknownException('x'),
            UsbTransferCancelledException('x'),
            UsbTransferInvalidatedException('x'),
            UsbControlStallException('x'),
            UsbControlFaultException('x'),
          ];
          for (final e in attached) {
            expect(
              e,
              isA<UsbControlException>(),
              reason: '$e should carry the marker interface',
            );
          }
          // The control subtypes attach on both axes (marker + parent), so the
          // existing `catch (UsbStallException)` / `catch (UsbFaultException)`
          // faces are unchanged.
          expect(
            const UsbControlStallException('x'),
            isA<UsbStallException>(),
            reason:
                'the control Stall subtype still enters the parent catch face',
          );
          expect(
            const UsbControlFaultException('x'),
            isA<UsbFaultException>(),
            reason:
                'the control Fault subtype still enters the parent catch face',
          );
          // The not-attached set: the Stall/Fault parents surface via endpoint
          // paths and stay off the list (the behavior-level reverse assertions
          // are in the endpoint-path case below); AmbiguousStall is
          // endpoint-only (the control path maps GEN_FAILURE to Stall semantics
          // and never throws it); Busy has no control-transfer surface; the rest
          // are not control outcomes (a control-path disconnection is the
          // device-level Disconnected, not the transfer family).
          const notAttached = <UsbException>[
            UsbBusyException('x'),
            UsbAmbiguousStallException('x'),
            UsbTimeoutException('x'),
            UsbOtherException('x'),
            UsbInvalidTransferException('x'),
            UsbEndpointExclusiveException('x'),
            UsbUnknownTransferException('x'),
            UsbTransferDisconnectedException('x'),
          ];
          for (final e in notAttached) {
            expect(
              e,
              isNot(isA<UsbControlException>()),
              reason: '$e should not carry the marker',
            );
          }
        },
      );

      test(
        'timeout: caught by on UsbControlException (Duration.zero core interception path)',
        () async {
          final fake = FakeUsbBackend(devices: [_heldDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          try {
            await handle.controlTransferIn(
              _statusRequest,
              2,
              timeout: Duration.zero,
            );
            fail('Duration.zero did not settle with an exception');
          } on UsbControlException catch (e) {
            // Pin the exact type: a bare marker catch is too wide (any of the ten
            // attached types would pass, hiding a wrongly thrown
            // Stall/Disconnected on the Duration.zero path).
            expect(e, isA<UsbControlTimeoutException>());
          }

          await handle.close();
        },
      );

      test(
        'disconnect: in-flight control caught by on UsbControlException (device-level family)',
        () async {
          final held = _heldDevice();
          final fake = FakeUsbBackend(devices: [held]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          final ctrl = handle.controlTransferIn(
            _statusRequest,
            2,
            timeout: null,
          );
          fake.unplug(held);
          try {
            await ctrl;
            fail('disconnect did not settle with an exception');
          } on UsbControlException catch (e) {
            expect(e, isA<UsbDisconnectedException>());
            expect(
              e,
              isNot(isA<UsbTransferException>()),
              reason: 'family attribution unchanged (additive, no regression)',
            );
          }
          await handle.close();
        },
      );

      test(
        'cancel: close teardown caught by on UsbControlException (transfer-level — dual attachment)',
        () async {
          final fake = FakeUsbBackend(devices: [_heldDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          final ctrl = handle.controlTransferIn(
            _statusRequest,
            2,
            timeout: null,
          );
          final closing = handle.close();
          try {
            await ctrl;
            fail('close teardown did not settle with an exception');
          } on UsbControlException catch (e) {
            expect(e, isA<UsbTransferCancelledException>());
            expect(
              e,
              isA<UsbTransferException>(),
              reason:
                  'transfer family membership unchanged by the marker interface (existing family catch faces unchanged)',
            );
          }
          await closing;
        },
      );

      test(
        'invalidation: in-flight TransferInvalidated and the later HandleInvalidated are both caught',
        () async {
          final fake = FakeUsbBackend(devices: [_heldDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          final ctrl = handle.controlTransferIn(
            _statusRequest,
            2,
            timeout: null,
          );
          final resetting = handle.reset();
          try {
            await ctrl;
            fail('reset teardown did not settle with an exception');
          } on UsbControlException catch (e) {
            expect(e, isA<UsbTransferInvalidatedException>());
          }
          await resetting;
          try {
            await handle.controlTransferIn(_statusRequest, 2, timeout: null);
            fail(
              'control transfer on an invalidated handle did not settle with an exception',
            );
          } on UsbControlException catch (e) {
            expect(e, isA<UsbHandleInvalidatedException>());
          }
          await handle.close(); // The close obligation still applies.
        },
      );

      test(
        'control-path STALL: UsbControlStallException — caught via both the marker interface and the parent type',
        () async {
          // The ep0 GET_CONFIGURATION failure knob: the open flow tolerates this
          // query failing without breaking the claim chain; a direct
          // controlTransferIn through the same knob takes the failure path.
          final device = _plainDevice()..configurationQueryFails = true;
          final fake = FakeUsbBackend(devices: [device]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          try {
            await handle.controlTransferIn(
              _getConfigurationRequest,
              1,
              timeout: null,
            );
            fail('the GET_CONFIGURATION knob did not settle with an exception');
          } on UsbControlException catch (e) {
            // Caught on both axes: the marker interface (catch-face completeness)
            // and the parent type (additive — existing catch faces unchanged).
            expect(e, isA<UsbControlStallException>());
            expect(
              e,
              isA<UsbStallException>(),
              reason: 'parent-type catch surface unchanged',
            );
            expect(
              e,
              isA<UsbTransferException>(),
              reason: 'Stall family attribution unchanged',
            );
          }
          await handle.close();
        },
      );

      test('endpoint-path STALL / Fault: parent types thrown as-is, not caught by on UsbControlException '
          '(zero over-catch)', () async {
        // Bulk device (flash-drive vector: interface 0, bulk IN 0x81) —
        // endpoint-scripted Stall/Fault assemble the parent types; the fake's
        // control-path knobs are not involved in the endpoint path.
        final bulk = fakeDeviceFromVector(
          loadDescriptorVectors().singleWhere(
            (v) => v.name == 'golden-usb-flash-datatraveler-3.0',
          ),
        );
        final fake = FakeUsbBackend(devices: [bulk]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        final inEp = iface.endpoint(0x81) as UsbInEndpoint;

        Future<Object> run(FakeStep step) async {
          final future = inEp.submit(512);
          fake.script([step]);
          try {
            await future;
            fail('expected completion failure');
          } catch (e) {
            return e;
          }
        }

        final stall = await run(failWith(1, BackendTransferError.stall));
        expect(stall, isA<UsbStallException>());
        expect(
          stall,
          isNot(isA<UsbControlStallException>()),
          reason:
              'endpoint STALL always surfaces as the parent type (zero control-subtype contact)',
        );
        expect(
          stall,
          isNot(isA<UsbControlException>()),
          reason:
              'zero over-catch: endpoint STALL stays out of the control catch face',
        );

        final fault = await run(failWith(2, BackendTransferError.fault));
        expect(fault, isA<UsbFaultException>());
        expect(
          fault,
          isNot(isA<UsbControlException>()),
          reason:
              'zero over-catch: endpoint Fault stays out of the control catch face',
        );

        await handle.close();
      });
    },
  );

  // GET_CONFIGURATION special-casing sits behind the hold gate, so explicit
  // requests are scriptable again. STALL typing for the knob is carried by
  // the marker-interface group above (the knob still applies to the
  // direct-answer path).
  group(
    'GET_CONFIGURATION special-case narrowing (explicit request scriptable again)',
    () {
      test(
        'can suspend on a held device: the direct answer no longer precedes the hold — reset teardown settles as TransferInvalidated',
        () async {
          final held = _heldDevice();
          final fake = FakeUsbBackend(devices: [held]);
          debugBackend = fake;
          // The open chain itself passes through one hold first (200ms fallback).
          final handle = await _openSingle(fake);

          final ctrl = handle.controlTransferIn(
            _getConfigurationRequest,
            1,
            timeout: null,
          );
          var settled = false;
          unawaited(
            ctrl.then((_) => settled = true, onError: (_) => settled = true),
          );
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(
            settled,
            isFalse,
            reason:
                'GET_CONFIGURATION on a held device still suspends after the narrowing '
                '(before the narrowing the direct answer returned instantly — a distortion face where the "in-flight × teardown" script could not be constructed)',
          );

          final resetting = handle.reset();
          await expectLater(
            ctrl,
            throwsA(isA<UsbTransferInvalidatedException>()),
          );
          await resetting;
          await handle.close();
        },
      );

      test(
        'non-held device direct answer is content-equivalent: explicit GET_CONFIGURATION = the one-byte system-state answer',
        () async {
          final fake = FakeUsbBackend(devices: [_plainDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          final config = await handle.controlTransferIn(
            _getConfigurationRequest,
            1,
            timeout: null,
          );
          expect(
            config,
            Uint8List.fromList([1]),
            reason:
                'the special case still exists after the move (after the hold check) — the direct answer content = '
                'activeConfiguration system state; deleting the special case during the move would take the generic zero-fill [0] and go red',
          );
          await handle.close();
        },
      );

      test(
        'suspended control transfer with a bounded timeout: the deadline settles as UsbControlTimeoutException '
        '(both IN / OUT directions)',
        () async {
          // controlIn/controlOut forward the timeout to the held face — the
          // fake counterpart of the real backends' timeout carriers (macOS
          // kIOUSBTransactionTimeout / Linux URB timeout / WinUSB SEM_TIMEOUT);
          // the open chain's 200ms fallback path is pinned separately in
          // reset_setconfig_test.
          final fake = FakeUsbBackend(devices: [_heldDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          await expectLater(
            handle.controlTransferIn(
              _statusRequest,
              2,
              timeout: const Duration(milliseconds: 50),
            ),
            throwsA(isA<UsbControlTimeoutException>()),
            reason: 'IN: settles as timeout after 50ms suspended',
          );
          await expectLater(
            handle.controlTransferOut(
              _statusRequest,
              timeout: const Duration(milliseconds: 50),
            ),
            throwsA(isA<UsbControlTimeoutException>()),
            reason: 'OUT: timeout path is symmetric (coverage-gap pin)',
          );
          await handle.close();
        },
      );
    },
  );

  group(
    'release targeted-cancel of interface-originated in-flight control transfers',
    () {
      test(
        'interface-originated in-flight control × release → Cancelled; device-level in-flight transfers are not collateral',
        () async {
          final held = _heldDevice();
          final fake = FakeUsbBackend(devices: [held]);
          debugBackend = fake;
          final handle = await _openSingle(fake);
          final iface = await handle.claimInterface(0);

          final ifaceCtrl = iface.controlTransferIn(
            _statusRequest,
            2,
            timeout: null,
          );
          final deviceCtrl = handle.controlTransferIn(
            _statusRequest,
            2,
            timeout: null,
          );
          // Listeners first (microtask-order defense: settle fires synchronously inside the release orchestration).
          final ifaceExpect = expectLater(
            ifaceCtrl,
            throwsA(isA<UsbTransferCancelledException>()),
            reason:
                'release cancels interface-originated in-flight control transfers',
          );
          var deviceSettled = false;
          unawaited(
            deviceCtrl.then((_) {}, onError: (_) => deviceSettled = true),
          );
          await iface.release();
          await ifaceExpect;

          // Device-level in-flight is untouched (targeted cancel; collateral cancellation is macOS-only).
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(
            deviceSettled,
            isFalse,
            reason:
                'device-level in-flight control is not collateral to the interface release',
          );

          // close finishes the remainder (the other entry into cancellation).
          final deviceExpect = expectLater(
            deviceCtrl,
            throwsA(isA<UsbTransferCancelledException>()),
          );
          await handle.close();
          await deviceExpect;
        },
      );

      test(
        'control originating on another interface is not collateral (two interfaces — A release only takes A)',
        () async {
          final held = _heldTwoIfaceDevice();
          final fake = FakeUsbBackend(devices: [held]);
          debugBackend = fake;
          final handle = await _openSingle(fake);
          final ifaceA = await handle.claimInterface(0);
          final ifaceB = await handle.claimInterface(1);

          final ctrlA = ifaceA.controlTransferIn(
            _statusRequest,
            2,
            timeout: null,
          );
          final ctrlB = ifaceB.controlTransferIn(
            _statusRequest,
            2,
            timeout: null,
          );
          final aExpect = expectLater(
            ctrlA,
            throwsA(isA<UsbTransferCancelledException>()),
          );
          var bSettled = false;
          unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
          await ifaceA.release();
          await aExpect;

          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(
            bSettled,
            isFalse,
            reason: 'in-flight control on another interface is not collateral',
          );

          final bExpect = expectLater(
            ctrlB,
            throwsA(isA<UsbTransferCancelledException>()),
          );
          await handle.close();
          await bExpect;
        },
      );
    },
  );

  // -------------------------------------------------------------------------
  // The macOS collateral-shape release knob (releaseCancelsAllControls):
  // the public-API view of the three-part promise. The backend-layer
  // collateral chain is covered in macos_control_backend_test; this group
  // pins what a user sees after calling release() — in-flight control
  // Futures settle as UsbTransferCancelledException. The promise: (1)
  // collateral happens only when this interface has in-flight controls;
  // (2) the collateral face is every other in-flight control on the same
  // handle (other interfaces + device-level), all Cancelled; (3) zero
  // collateral when nothing is in flight.
  // -------------------------------------------------------------------------
  group('release collateral shape (releaseCancelsAllControls platform knob)', () {
    test(
      'collateral face (promise 2): this interface has in-flight → all in-flight control on the same handle is Cancelled together',
      () async {
        final held = _heldTwoIfaceDevice();
        final fake = FakeUsbBackend(devices: [held])
          ..releaseCancelsAllControls = true;
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final ifaceA = await handle.claimInterface(0);
        final ifaceB = await handle.claimInterface(1);

        final ctrlA = ifaceA.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final ctrlB = ifaceB.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final ctrlDev = handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        // Listeners first (microtask-order defense: settle fires inside the release orchestration).
        final aExpect = expectLater(
          ctrlA,
          throwsA(isA<UsbTransferCancelledException>()),
          reason:
              'whole-pipe cancellation includes this interface origin (AbortPipeZero parity)',
        );
        final bExpect = expectLater(
          ctrlB,
          throwsA(isA<UsbTransferCancelledException>()),
          reason:
              'collateral face: in-flight control from other interfaces is Cancelled too',
        );
        final devExpect = expectLater(
          ctrlDev,
          throwsA(isA<UsbTransferCancelledException>()),
          reason:
              'collateral face: device-level-originated in-flight control is Cancelled too',
        );

        await ifaceA.release();
        await aExpect;
        await bExpect;
        await devExpect;

        await handle.close();
      },
    );

    test(
      'no in-flight means zero collateral (promises 1 and 3): this interface has none → other interfaces / device-level are unaffected',
      () async {
        final held = _heldTwoIfaceDevice();
        final fake = FakeUsbBackend(devices: [held])
          ..releaseCancelsAllControls = true;
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final ifaceA = await handle.claimInterface(0);
        final ifaceB = await handle.claimInterface(1);

        // A has nothing in flight; the collateral candidates (B + device-level) are present.
        final ctrlB = ifaceB.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final ctrlDev = handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        var bSettled = false;
        var devSettled = false;
        unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
        unawaited(ctrlDev.then((_) {}, onError: (_) => devSettled = true));

        await ifaceA.release();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          bSettled,
          isFalse,
          reason:
              'no in-flight on this interface — in-flight on other interfaces is not collateral (promises 1 and 3)',
        );
        expect(
          devSettled,
          isFalse,
          reason:
              'no in-flight on this interface — device-level in-flight is not collateral (promises 1 and 3)',
        );

        // close finishes the remainder (proof the untouched ones were still pending).
        final bExpect = expectLater(
          ctrlB,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        final devExpect = expectLater(
          ctrlDev,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await handle.close();
        await bExpect;
        await devExpect;
      },
    );

    test(
      'contrast: default knob (Windows/Linux targeted shape) — no collateral even with in-flight transfers',
      () async {
        final held = _heldTwoIfaceDevice();
        final fake = FakeUsbBackend(
          devices: [held],
        ); // Default false = targeted shape.
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final ifaceA = await handle.claimInterface(0);
        final ifaceB = await handle.claimInterface(1);

        final ctrlA = ifaceA.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final ctrlB = ifaceB.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final ctrlDev = handle.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final aExpect = expectLater(
          ctrlA,
          throwsA(isA<UsbTransferCancelledException>()),
          reason: 'the targeted shape still cancels this interface origin',
        );
        var bSettled = false;
        var devSettled = false;
        unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
        unawaited(ctrlDev.then((_) {}, onError: (_) => devSettled = true));

        await ifaceA.release();
        await aExpect;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          bSettled,
          isFalse,
          reason:
              'targeted shape (default knob): other interfaces are not collateral',
        );
        expect(
          devSettled,
          isFalse,
          reason:
              'targeted shape (default knob): device-level is not collateral',
        );

        final bExpect = expectLater(
          ctrlB,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        final devExpect = expectLater(
          ctrlDev,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await handle.close();
        await bExpect;
        await devExpect;
      },
    );

    test(
      'endpoint face is always targeted: even with the knob on, endpoint in-flight transfers on other interfaces are not collateral',
      () async {
        // The knob changes only the control-plane collateral shape — endpoint
        // transfers are always terminated by the interface-level predicate on
        // release (the endpoint face has no platform divergence). This pins
        // that the endpoint face stays out of the blast radius in the
        // whole-pipe shape.
        final held = _heldTwoIfaceDevice();
        final fake = FakeUsbBackend(devices: [held])
          ..releaseCancelsAllControls = true;
        debugBackend = fake;
        final handle = await _openSingle(fake);
        // Role assignment: A = interface 1 (holds the in-flight control that
        // triggers the whole-pipe shape); B = interface 0 (hosts the UVC
        // vector's only endpoint, 0x87 interrupt IN — the endpoint in flight
        // lives on the other interface).
        final ifaceA = await handle.claimInterface(1);
        final ifaceB = await handle.claimInterface(0);

        final ctrlA = ifaceA.controlTransferIn(
          _statusRequest,
          2,
          timeout: null,
        );
        final aExpect = expectLater(
          ctrlA,
          throwsA(isA<UsbTransferCancelledException>()),
          reason:
              'the control-plane whole-pipe shape still takes effect (A origin Cancelled)',
        );
        final ep = ifaceB.endpoint(0x87) as UsbInEndpoint;
        final bulk = ep.submit(
          512,
        ); // No scripted step → stays pending (the script is the whole truth).
        var epSettled = false;
        unawaited(bulk.then((_) {}, onError: (_) => epSettled = true));

        await ifaceA.release();
        await aExpect;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          epSettled,
          isFalse,
          reason:
              'endpoint settlement is always interface-targeted — endpoint in-flight transfers on other interfaces are untouched by the whole-pipe cancel',
        );

        // close finishes the remainder (proof the untouched ones were still pending).
        final epExpect = expectLater(
          bulk,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await handle.close();
        await epExpect;
      },
    );
  });

  group(
    'string three-state recheck (read path after control transfers landed)',
    () {
      test(
        'hit / index 0 ArgumentError / not provided STALL passthrough',
        () async {
          final fake = FakeUsbBackend(devices: [_plainDevice()]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          expect(await handle.getStringDescriptor(1), 'demo.example');
          expect(() => handle.getStringDescriptor(0), throwsArgumentError);
          await expectLater(
            handle.getStringDescriptor(9),
            throwsA(isA<UsbStallException>()),
            reason:
                'an unprovided string index settles as STALL (read-failure state)',
          );

          await handle.close();
        },
      );

      test(
        'getDescriptor generic direct read: BOS / vendor-custom types yield bytes on hit',
        () async {
          // The fake's descriptor table matches generically on (type, index) —
          // BOS (type 15) and vendor-specific descriptors take the same ep0
          // GET_DESCRIPTOR path.
          final device = FakeDevice(
            info: demoAnchor().info,
            descriptors: {
              (1, 0): _vector.deviceDescriptor,
              for (final (i, cfg) in _vector.configurations.indexed)
                (2, i): cfg.$2,
              (15, 0): Uint8List.fromList([5, 15, 0x0c, 0, 1]),
            },
            strings: _vector.strings,
          );
          final fake = FakeUsbBackend(devices: [device]);
          debugBackend = fake;
          final handle = await _openSingle(fake);

          expect(
            await handle.getDescriptor(descriptorType: 15, descriptorIndex: 0),
            [5, 15, 0x0c, 0, 1],
          );

          await handle.close();
        },
      );
    },
  );

  group('alt setting family (queryAltSetting / setAltSetting)', () {
    test(
      'queryAltSetting reflects the device-side value; setAltSetting writes back the descriptor view',
      () async {
        final device = _plainDevice();
        device.interfaces[0] = FakeInterfaceSpec(altSetting: 0);
        final fake = FakeUsbBackend(devices: [device]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);

        expect(await iface.queryAltSetting(), 0);
        expect(iface.descriptor.alternateSetting, 0);

        await iface.setAltSetting(
          0,
        ); // The vector has only alt 0: idempotent write-back.
        expect(iface.descriptor.alternateSetting, 0);

        await iface.release();
        await handle.close();
      },
    );

    test(
      'setAltSetting to a value outside the descriptor: device-side truth first, descriptor defends with StateError',
      () async {
        // The core does not pre-check against the descriptor tree (the
        // device-side result comes out first); after the write-back, the
        // descriptor getter throws StateError for a missing alt (a malformed
        // state — the fake writes back without validating).
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);

        await iface.setAltSetting(3);
        expect(() => iface.descriptor, throwsStateError);

        await iface.release();
        await handle.close();
      },
    );

    test(
      'after release, the alt setting family and interface-level control throw StateError synchronously',
      () async {
        final fake = FakeUsbBackend(devices: [_plainDevice()]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(0);
        await iface.release();

        expect(() => iface.queryAltSetting(), throwsStateError);
        expect(() => iface.setAltSetting(0), throwsStateError);
        expect(
          () => iface.controlTransferIn(_statusRequest, 2, timeout: null),
          throwsStateError,
        );

        await handle.close();
      },
    );
  });

  group('setAltSetting endpoint-in-use check (fail-fast moved earlier)', () {
    // The UVC vector's interface 1 has 12 alt settings: alt 0 has zero
    // endpoints, alt 1–11 each hold isoc endpoint 0x81 (isoc has no transfer
    // API, but endpoint() hands out a light view for any endpoint in the
    // descriptor — the predicate only cares that it was fetched).
    //
    // Why fail fast: after an alt switch, a stale endpoint object goes one
    // of two ways — same-number fork (alt 1 → 2: 0x81 still exists in the
    // new alt, so a later submit silently targets the new alt's 0x81, with
    // no error and already-wrong semantics — worse than a vague failure);
    // or missing-number fork (alt 1 → 0: the endpoint number disappears, so
    // a later submit fails late with a vague EINVAL/other).
    FakeDevice uvcDevice() => fakeDeviceFromVector(
      loadDescriptorVectors().singleWhere(
        (v) => v.name == 'golden-linux-bison-uvc-camera',
      ),
    );

    test(
      'endpoint held (nothing in flight) → Busy: both fork target values are blocked',
      () async {
        final device = uvcDevice();
        device.interfaces[1] = FakeInterfaceSpec(altSetting: 1);
        final fake = FakeUsbBackend(devices: [device]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(1);
        expect(await iface.queryAltSetting(), 1);

        final ep = iface.endpoint(0x81) as UsbInEndpoint;
        expect(
          ep.pending,
          0,
          reason: 'zero in flight — the only Busy source is the held endpoint',
        );
        await expectLater(
          iface.setAltSetting(2),
          throwsA(isA<UsbBusyException>()),
          reason:
              'same-number fork (0x81 still present in alt 2) — a silent-error surface, must block',
        );
        await expectLater(
          iface.setAltSetting(0),
          throwsA(isA<UsbBusyException>()),
          reason:
              'different-number fork (alt 0 has zero endpoints) — a deferred-error surface, must block',
        );
        await expectLater(
          iface.setAltSetting(1),
          throwsA(isA<UsbBusyException>()),
          reason:
              'an idempotent same-value switch is rejected too — the criterion ignores the target value (same as the nusb bitmap)',
        );

        await iface.release();
        await handle.close();
      },
    );

    test(
      'endpoint not held → allowed (multiple switches); once obtained it is sticky',
      () async {
        final device = uvcDevice();
        device.interfaces[1] = FakeInterfaceSpec(altSetting: 0);
        final fake = FakeUsbBackend(devices: [device]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(1);

        // endpoint() never called: repeated switching is allowed, and the descriptor view follows the write-back.
        await iface.setAltSetting(11);
        expect(iface.descriptor.alternateSetting, 11);
        await iface.setAltSetting(0);
        expect(
          iface.descriptor.endpoints,
          isEmpty,
          reason: 'alt 0 has zero endpoints',
        );
        await iface.setAltSetting(1);
        expect(iface.descriptor.alternateSetting, 1);

        // Fetched once = sticky for the interface's lifetime: Busy even with
        // zero in flight, with no clearing face (release + re-claim is the
        // way out, see the next case).
        final ep = iface.endpoint(0x81);
        expect(ep.endpointType, UsbEndpointType.isochronous);
        await expectLater(
          iface.setAltSetting(2),
          throwsA(isA<UsbBusyException>()),
        );
        await expectLater(
          iface.setAltSetting(0),
          throwsA(isA<UsbBusyException>()),
        );

        await iface.release();
        await handle.close();
      },
    );

    test(
      'release + re-claim = release path: the registry resets with the interface object',
      () async {
        final device = uvcDevice();
        device.interfaces[1] = FakeInterfaceSpec(altSetting: 1);
        final fake = FakeUsbBackend(devices: [device]);
        debugBackend = fake;
        final handle = await _openSingle(fake);
        final iface = await handle.claimInterface(1);
        expect(
          await iface.queryAltSetting(),
          1,
        ); // The core view tracks the device-side alt.
        iface.endpoint(0x81);
        await expectLater(
          iface.setAltSetting(0),
          throwsA(isA<UsbBusyException>()),
        );

        await iface.release();
        final fresh = await handle.claimInterface(1);
        await fresh.setAltSetting(
          0,
        ); // Fresh object — the endpoint-in-hand registry is empty, so it passes.
        expect(fresh.descriptor.alternateSetting, 0);

        await fresh.release();
        await handle.close();
      },
    );
  });
}
