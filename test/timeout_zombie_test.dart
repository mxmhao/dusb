// CI coverage for the Windows disconnect "acceptance window" zombie
// IRP: convenience-layer timeout synthesized settlement (grace-window
// backstop) + backend in-flight-table abandonment (abandonTransfer).
//
// Zombie construction = the disconnectSubmissionsAccepted knob (the
// Windows accepted-submission shape) + unplug with no watch session:
// the disconnect flag is never set and the disconnect batch
// finalization is absent (watcher-less disconnect coordination is a
// known gap handled separately; the grace backstop does not depend
// on it being closed), so the in-flight transfer is fully "held by
// the driver inside the acceptance window, completion callback and
// every cancel primitive unreachable". Four criteria:
// 1. a timed convenience read no longer hangs forever — the
//    grace-window synthesized settlement ends it bounded with
//    UsbTimeoutException + per-record backend abandonment;
// 2. same shape + close: close is not hung by the zombie convenience
//    transfer, and the Future ends with Cancelled (the close
//    snapshot sets userCancelled first; the late timeout timer does
//    not steal the typing);
// 3. first to arrive wins: the real cancel callback lands inside the
//    grace window → the record leaves the table, the grace timer
//    yields and does not abandon;
// 4. with a watch session present: the disconnect batch settles
//    in-flight transfers as Disconnected + abandons each backend
//    record.
import 'dart:async';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (U-disk vector: interface 0 bulk IN 0x81, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Opens without a watch session (the zombie-shape precondition for
/// criteria 1–3): neither the disconnect flag nor the disconnect
/// batch finalization is present. Returns (fake, device, handle, IN
/// endpoint).
Future<(FakeUsbBackend, FakeDevice, UsbDeviceHandle, UsbInEndpoint)>
_openUnwatched() async {
  final device = _bulkDevice();
  final fake = FakeUsbBackend(devices: [device]);
  fake.disconnectSubmissionsAccepted = true; // accepted-submission shape
  debugBackend = fake;
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (fake, device, handle, iface.endpoint(0x81) as UsbInEndpoint);
}

/// Opens with a watch session present (the disconnect-batch leg — the
/// disconnect flag is set when the BackendDeviceLeft event is
/// delivered).
Future<
  (
    FakeUsbBackend,
    FakeDevice,
    UsbDeviceHandle,
    UsbInEndpoint,
    StreamSubscription<UsbHotplugEvent>,
  )
>
_openWatched() async {
  final device = _bulkDevice();
  final fake = FakeUsbBackend(devices: [device]);
  fake.disconnectSubmissionsAccepted = true; // accepted-submission shape
  debugBackend = fake;
  final sub = watchDevices().listen((_) {});
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (fake, device, handle, iface.endpoint(0x81) as UsbInEndpoint, sub);
}

/// Yields the unplug to the library core (backendSideFinalize: false =
/// in-flight finalization responsibility handed to the core; without
/// a watch session that lands on the timeout-grace backstop — exactly
/// this file's main assertion face).
Future<void> _unplug(FakeUsbBackend fake, FakeDevice device) async {
  fake.unplug(device, backendSideFinalize: false);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('zombie shape (unwatched disconnect acceptance window)', () {
    test('timed convenience read settles bounded with UsbTimeoutException '
        '+ per-record backend abandonment', () async {
      final (fake, device, handle, inEp) = await _openUnwatched();
      final future = inEp.read(512, timeout: const Duration(milliseconds: 50));
      // Let the submission land in-flight first (accepted).
      await Future<void>.delayed(Duration.zero);
      // Zombie in place: gone + cancel primitives ineffective, no
      // batch finalization.
      await _unplug(fake, device);

      // Bounded criterion line (a forever-hang turns this red).
      await expectLater(
        future.timeout(const Duration(seconds: 5)),
        throwsA(isA<UsbTimeoutException>()),
      );
      // Abandonment propagation: the synthesized settlement is
      // accompanied by abandonTransfer (backend in-flight-table
      // removal — direct observation of the drain predicate being
      // unblocked).
      expect(fake.abandonedTransferIds, [fake.submissions.single.transferId]);

      await handle.close();
    });

    test('zombie convenience transfer + close: close returns bounded, '
        'Future ends with Cancelled', () async {
      final (fake, device, handle, inEp) = await _openUnwatched();
      final future = inEp.read(512, timeout: const Duration(milliseconds: 50));
      await Future<void>.delayed(Duration.zero);
      await _unplug(fake, device);

      // The wait face of _cancelInFlight is the convenience-timeout
      // Future: cancel primitives are ineffective on a gone device
      // and, without a synthesized settlement, this close hung
      // forever — the grace window still takes over after close.
      // Typing: the close snapshot sets userCancelled first → the
      // late timer callback does not steal the type → the
      // synthesized settlement category is Cancelled.
      final settleType = expectLater(
        future,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      // Listener attached first (the synthesized settlement happens
      // inside close's wait face, before any later assertion — a
      // bare Future completing with an error and no listener is an
      // unhandled zone error).
      await handle.close().timeout(const Duration(seconds: 5));
      await settleType;
      expect(fake.abandonedTransferIds, [fake.submissions.single.transferId]);
    });
  });

  group('grace-window first-to-arrive-wins (race adjudication)', () {
    test('real cancel callback lands inside the grace window: record '
        'leaves the table, grace yields, no abandonment', () async {
      final (fake, _, handle, inEp) = await _openUnwatched();
      // Race construction: a single-transfer cancel delivery delay
      // of 100ms < the 250ms grace window — the real callback
      // arrives and leaves the table before the grace timer fires
      // (settleIfPending hits its not-in-table false branch); the
      // device stays present the whole time (the cancel path
      // schedules delivery normally — the timing discriminator
      // between the alive leg and the zombie leg).
      fake.singleCancelDeliveryDelay = const Duration(milliseconds: 100);
      final future = inEp.read(512, timeout: const Duration(milliseconds: 50));
      await Future<void>.delayed(Duration.zero);

      await expectLater(
        future.timeout(const Duration(seconds: 5)),
        // timerFired set first → typed as timeout.
        throwsA(isA<UsbTimeoutException>()),
      );
      // Assert emptiness only after the grace window has fully
      // passed: the false branch gets a complete turn (a mistaken
      // abandonment would show here as non-empty).
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        fake.abandonedTransferIds,
        isEmpty,
        reason:
            'real callback wins — no synthesized settlement, '
            'no abandonment',
      );

      await handle.close();
    });
  });

  group('disconnect batch settlement with per-record abandonment', () {
    test('in-flight settles batched as Disconnected + per-record backend '
        'abandonment', () async {
      final (fake, device, handle, inEp, sub) = await _openWatched();
      // No convenience timeout — the pure in-flight face of the
      // batch leg.
      final future = inEp.submit(512);
      var settled = false;
      future.then<void>(
        (_) {},
        onError: (_) {
          settled = true;
        },
      );
      // Let the submission land in-flight first.
      await Future<void>.delayed(Duration.zero);
      // Event delivery → disconnect batch finalization.
      await _unplug(fake, device);

      expect(
        settled,
        true,
        reason:
            'batch finalization completes '
            'before the assertion face',
      );
      await expectLater(
        future,
        throwsA(isA<UsbTransferDisconnectedException>()),
      );
      // Per-record abandonment: the disconnect batch's synthesized
      // settlements are each accompanied by abandonTransfer (the
      // propagation face of unblocking the drain predicate).
      expect(fake.abandonedTransferIds, [fake.submissions.single.transferId]);

      await sub.cancel();
      await handle.close();
    });
  });
}
