// CI coverage for the control plane's Windows disconnect "acceptance
// window" zombie IRP (the control-shaped twin of
// timeout_zombie_test's bulk face): a control IRP accepted inside the
// window never completes (the WinUSB platform fact), so the record
// would park the drain predicates (teardown / deferred release /
// hasOwnedInFlight) until the 60s forced gate. The shape under test:
// the abandoned bit (record stays in the table, predicates
// read the live subset) + its three companion set-points (close's
// synthetic settlement riding the close chain's interface-release
// segment, release's directed abandonment, the timeout grace
// backstop) + the disconnect-flag rejection of new interface-level
// control submissions.
//
// Zombie construction = the disconnectControlsAccepted knob + hold
// mode + unplug. Six criteria:
// 1. disconnect flag: with a watch session present (disconnect flag
//    set), new interface-level controls never reach the system —
//    plain UsbDisconnectedException (not the transfer-flavored type);
// 2. disconnect batch seam: an in-flight control settles through the
//    core's device-op ledger (wrapper = UsbDisconnectedException),
//    the batch touches neither the fake control table (no abandonment
//    site) nor the bulk abandon seam (control ids stay disjoint);
// 3. timeout grace: a timed held control on a gone device settles
//    bounded with ControlTimeout (timeout + grace, not a hang) and
//    the grace site records;
// 4. close chain bounded: an untimed zombie does not hang close —
//    the close chain's release segment abandons, dispose settles the
//    Future Cancelled;
// 5. release companion: release returns bounded, the zombie's Future
//    stays pending (settled only by the later close),
//    and close does not double-record the site;
// 6. first-to-arrive wins: close settling before the timeout timer
//    fires types the Future Cancelled — the late timer never steals;
// 7. late real callback: a kernel-style completion arriving after a
//    companion face settled the record reaps it from the table with
//    zero re-delivery (no stolen or duplicated outcome), and one
//    arriving on an abandoned-but-pending record (release-on-gone)
//    delivers Cancelled — the live-device release shape.
import 'dart:async';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (U-disk vector — interface 0; the control plane does
/// not care about endpoints, the shared vector keeps the file's
/// fixtures single-sourced with timeout_zombie_test).
FakeDevice _device({bool hold = false}) => fakeDeviceFromVector(
  _vector('golden-usb-flash-datatraveler-3.0'),
  holdControlTransfers: hold,
);

const _req = UsbControlRequest(
  type: UsbRequestType.vendor,
  recipient: UsbRecipient.interface,
  request: 0x01,
);

/// Opens without a watch session + the control-shape knobs (the
/// zombie-shape precondition for criteria 3–6: neither the disconnect
/// flag nor the disconnect batch finalization is present). Returns
/// (fake, device, handle, interface).
Future<(FakeUsbBackend, FakeDevice, UsbDeviceHandle, UsbInterface)>
_openUnwatched() async {
  final device = _device(hold: true);
  final fake = FakeUsbBackend(devices: [device]);
  fake.disconnectControlsAccepted = true; // Windows control shape
  debugBackend = fake;
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (fake, device, handle, iface);
}

/// Opens with a watch session present (the disconnect-flag leg —
/// criterion 1's precondition and criterion 2's batch delivery).
Future<
  (
    FakeUsbBackend,
    FakeDevice,
    UsbDeviceHandle,
    UsbInterface,
    StreamSubscription<UsbHotplugEvent>,
  )
>
_openWatched() async {
  final device = _device(hold: true);
  final fake = FakeUsbBackend(devices: [device]);
  fake.disconnectControlsAccepted = true;
  debugBackend = fake;
  final sub = watchDevices().listen((_) {});
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (fake, device, handle, iface, sub);
}

/// Yields the unplug to the library core (backendSideFinalize: false =
/// finalization responsibility handed to the core; without a watch
/// session nothing runs it — the grace / close / release backstops
/// are exactly the faces under test).
Future<void> _unplug(FakeUsbBackend fake, FakeDevice device) async {
  fake.unplug(device, backendSideFinalize: false);
  await Future<void>.delayed(Duration.zero);
}

/// Whether [future] is still pending after [probe] (the "Future
/// hangs until close" observation — no completion of either flavor).
Future<bool> _stillPendingAfter(Future<Object?> future, Duration probe) async {
  var done = false;
  future.then((_) => done = true, onError: (Object _) => done = true);
  await Future<void>.delayed(probe);
  return !done;
}

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('disconnect flag rejects new interface-level controls', () {
    test('plain UsbDisconnectedException, both entries, never reaching '
        'the system', () async {
      final (fake, device, handle, iface, sub) = await _openWatched();
      await _unplug(fake, device); // event delivered → flag set

      // Plain Disconnected (ledger settlement type), NOT the
      // transfer-flavored subclass — controls are device-level
      // operations in the core's ledger.
      final plainDisconnected = isA<UsbDisconnectedException>().having(
        (e) => e is UsbTransferDisconnectedException,
        'transfer-flavored',
        isFalse,
      );
      await expectLater(
        iface
            .controlTransferIn(_req, 4, timeout: null)
            .timeout(const Duration(seconds: 5)),
        throwsA(plainDisconnected),
      );
      await expectLater(
        iface
            .controlTransferOut(_req, timeout: null)
            .timeout(const Duration(seconds: 5)),
        throwsA(plainDisconnected),
      );
      // Never reached the fake: no acceptance, no hold entry.
      expect(fake.abandonedControls, isEmpty);
      expect(fake.abandonedTransferIds, isEmpty);

      await sub.cancel();
      await handle.close();
    });
  });

  group('disconnect batch: ledger settles the wrapper, control table '
      'untouched', () {
    test('in-flight control settles Disconnected via the ledger; no '
        'abandonment site, no bulk-seam crossing', () async {
      final (fake, device, handle, iface, sub) = await _openWatched();
      final future = iface.controlTransferIn(_req, 4, timeout: null);
      // Listener attached before the unplug: the ledger settles the
      // wrapper synchronously inside the disconnect batch — a bare
      // erroring Future with no listener is an unhandled zone error.
      var settled = false;
      future.then<void>(
        (_) {},
        onError: (_) {
          settled = true;
        },
      );
      // Let the submission land in-flight first (accepted + held).
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      expect(
        settled,
        true,
        reason: 'batch finalization completes before the assertion face',
      );

      // Wrapper settled by the device-op ledger (the user-visible
      // Future), typed exactly like every other ledger settlement.
      await expectLater(
        future.timeout(const Duration(seconds: 5)),
        throwsA(isA<UsbDisconnectedException>()),
      );
      // Seam assertions: the batch settled neither the fake control
      // table (no site — abandonment is a companion-face duty, the
      // real disconnect batch never touches the control table) nor
      // anything through the bulk abandon seam (control ids are
      // disjoint from the transfer registry).
      expect(fake.abandonedControls, isEmpty);
      expect(fake.abandonedTransferIds, isEmpty);

      // Close chain then abandons via the interface-release segment
      // and dispose settles the still-pending fake Future Cancelled
      // (dropped by the settled ledger — no unhandled error).
      await handle.close().timeout(const Duration(seconds: 5));
      expect(fake.abandonedControls, ['release']);

      await sub.cancel();
    });
  });

  group('timeout grace: bounded settlement on a gone device', () {
    test('timed held control settles ControlTimeout (timeout + grace) '
        'with the grace site', () async {
      final (fake, device, handle, iface) = await _openUnwatched();
      final future = iface.controlTransferIn(
        _req,
        4,
        timeout: const Duration(milliseconds: 50),
      );
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      // Bounded criterion line: 50ms timeout + ~250ms grace lands
      // far inside 5s — without the grace backstop the cancelled IRP
      // would never complete on an unplugged device.
      await expectLater(
        future.timeout(const Duration(seconds: 5)),
        throwsA(isA<UsbControlTimeoutException>()),
      );
      expect(fake.abandonedControls, ['grace']);
      expect(fake.abandonedTransferIds, isEmpty);

      await handle.close().timeout(const Duration(seconds: 5));
    });
  });

  group('close chain: zombie does not hang close', () {
    test('untimed zombie: close bounded, Future settles Cancelled via '
        'dispose, release-segment site records', () async {
      final (fake, device, handle, iface) = await _openUnwatched();
      final future = iface.controlTransferIn(_req, 4, timeout: null);
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      // Without the release-segment abandonment + dispose settlement
      // the close chain would wait on the zombie up to the 60s forced
      // gate; with them it stays bounded.
      final settleType = expectLater(
        future,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close().timeout(const Duration(seconds: 5));
      await settleType;
      // Close chain ordering: the interface-release segment abandons
      // (the real cancelPendingControl(abandoning: true) face), the
      // dispose settlement rides it without a second site.
      expect(fake.abandonedControls, ['release']);
    });
  });

  group('release companion: bounded release, Future hangs until close', () {
    test('release returns bounded, site records once, close settles '
        'the hanging Future without double-recording', () async {
      final (fake, device, handle, iface) = await _openUnwatched();
      final future = iface.controlTransferIn(_req, 4, timeout: null);
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      // Release bounded: without the abandonment the deferred free
      // keyed on hasOwnedInFlight would wait on the zombie forever —
      // nativeReleased never completing.
      await iface.release().timeout(const Duration(seconds: 5));
      expect(fake.abandonedControls, ['release']);
      // The abandonment releases the bookkeeping; the Future itself
      // hangs until close's synthetic settlement.
      expect(
        await _stillPendingAfter(future, const Duration(milliseconds: 100)),
        isTrue,
        reason: 'release abandons without settling — close carries it',
      );

      final settleType = expectLater(
        future,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close().timeout(const Duration(seconds: 5));
      await settleType;
      // No double record: the zombie bit guarded the dispose pass.
      expect(fake.abandonedControls, ['release']);
    });
  });

  group('first-to-arrive wins: close settlement preempts the timer', () {
    test('close before the timeout fires types Cancelled; the late '
        'timer never steals the type', () async {
      final (fake, device, handle, iface) = await _openUnwatched();
      // 200ms: outside the close chain's completion (ms-scale), so
      // close settles first; dispose's abort cancels the timer before
      // it ever fires.
      final future = iface.controlTransferIn(
        _req,
        4,
        timeout: const Duration(milliseconds: 200),
      );
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      final settleType = expectLater(
        future,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close().timeout(const Duration(seconds: 5));
      await settleType;
      expect(fake.abandonedControls, ['release']);
      // The timer window has fully passed: a mistaken firing would
      // surface as a second settlement attempt (unhandled error /
      // site record) — none may appear.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(fake.abandonedControls, ['release']);
    });
  });

  group('late real callback: reap without stealing', () {
    test('grace-settled record: late callback reaps the table entry, '
        'zero re-delivery', () async {
      final (fake, device, handle, iface) = await _openUnwatched();
      final future = iface.controlTransferIn(
        _req,
        4,
        timeout: const Duration(milliseconds: 50),
      );
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      // Grace settles ControlTimeout first.
      await expectLater(
        future.timeout(const Duration(seconds: 5)),
        throwsA(isA<UsbControlTimeoutException>()),
      );

      // The kernel-side CancelIoEx retirement arrives after the grace
      // settlement: reap only — a second delivery would surface as a
      // StateError on the already-completed Future (unhandled async
      // error) or a duplicated site record; neither may appear.
      device.openedHandles.single.completeHeldControl();
      await Future<void>.delayed(Duration.zero);
      expect(fake.abandonedControls, ['grace']);

      await handle.close().timeout(const Duration(seconds: 5));
    });

    test('abandoned-by-release record: late callback delivers '
        'Cancelled and leaves the table', () async {
      final (fake, device, handle, iface) = await _openUnwatched();
      final future = iface.controlTransferIn(_req, 4, timeout: null);
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      await iface.release().timeout(const Duration(seconds: 5));
      expect(fake.abandonedControls, ['release']);
      expect(
        await _stillPendingAfter(future, const Duration(milliseconds: 100)),
        isTrue,
      );

      // Kernel-side CancelIoEx retirement arrives on the unplugged
      // device's eventual reconnect shape / a live device's release:
      // the record delivers Cancelled and leaves the table — the
      // abandonment bit never blocks delivery.
      final settleType = expectLater(
        future,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      device.openedHandles.single.completeHeldControl();
      await settleType;
      // No double record: the zombie bit keeps the site list stable.
      expect(fake.abandonedControls, ['release']);

      await handle.close().timeout(const Duration(seconds: 5));
    });
  });
}
