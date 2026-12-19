// Exclusive reservation of timed convenience calls on interrupt
// endpoints. Coverage: the pipeline-level criterion (any in-flight or
// live pipeline on the endpoint), UsbEndpointExclusiveException from the
// completion side in both directions (typed apart from the
// invalid-transfer parameter error), the timeout vehicle = timer plus
// endpoint-level cancellation, timeouts carrying partialData, atomicity
// of concurrent double timed calls (criterion check + reservation in
// the synchronous section), positive coexistence on bulk endpoints
// (single-transfer vehicle), platform gating (no exclusivity in the
// Windows/Linux shape), and the clearHalt landing surface.
//
// Fake injection, all through the public API; the `interruptTimedExclusive`
// knob set to true simulates the macOS platform capability (default
// false = the Windows/Linux shape). resetBackend resets transfer ids to
// a deterministic sequence (first submission = 1).
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Interrupt device (HID gamepad vector: interface 0 interrupt IN 0x81 +
/// OUT 0x02, mps 64).
FakeDevice _interruptDevice() =>
    fakeDeviceFromVector(_vector('golden-hid-gamepad'));

/// Bulk device (flash-drive vector: interface 0 bulk IN 0x81 + OUT 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Boilerplate open + claim + endpoint pickup: [exclusive] sets the macOS platform-capability knob.
Future<
  (FakeUsbBackend, UsbDeviceHandle, UsbInterface, UsbInEndpoint, UsbOutEndpoint)
>
_open(FakeDevice device, {bool exclusive = true}) async {
  final fake = FakeUsbBackend(devices: [device]);
  fake.interruptTimedExclusive = exclusive;
  debugBackend = fake;
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (
    fake,
    handle,
    iface,
    iface.endpoint(0x81) as UsbInEndpoint,
    iface.endpoint(0x02) as UsbOutEndpoint,
  );
}

/// Exclusive assertion helper: typed apart — Exclusive, not
/// InvalidTransfer — and the message names the mutual-exclusion cause
/// (a human-readable contract; programmatic checks use the type).
Matcher _exclusive() => isA<UsbEndpointExclusiveException>()
    .having(
      (e) => e,
      'typed apart from the parameter error',
      isNot(isA<UsbInvalidTransferException>()),
    )
    .having(
      (e) => e.message,
      'the message names the mutual-exclusion cause',
      contains('mutually exclusive with concurrent transfers'),
    );

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('direction one: a timed call meets in-flight/live pipeline', () {
    test(
      'timed read meets an in-flight submit → Exclusive rejection from the completion side',
      () async {
        final (fake, _, _, inEp, _) = await _open(_interruptDevice());

        final held = inEp.submit(64); // in flight (no script step = pending)
        await expectLater(
          inEp.read(64, timeout: const Duration(seconds: 5)),
          throwsA(_exclusive()),
          reason:
              'simulated completion, never entering the system — the criterion covers any in-flight transfer (not only timed);'
              ' synchronous rejection does not race, the margin is seconds-scale',
        );
        expect(
          inEp.pending,
          1,
          reason: 'the rejected one is not registered (takes no FIFO slot)',
        );

        // The pre-existing in-flight transfer is unharmed: it delivers once completed normally.
        fake.script([
          complete(1, data: [7]),
        ]);
        expect((await held).data, [7]);
        fake.checkDrained();
      },
    );

    test(
      'timed write meets in-flight → the same rejection (OUT direction)',
      () async {
        final (fake, _, _, _, outEp) = await _open(_interruptDevice());

        final held = outEp.submit(Uint8List.fromList([1, 2]));
        await expectLater(
          outEp.write(
            Uint8List.fromList([3]),
            timeout: const Duration(seconds: 5),
          ),
          throwsA(_exclusive()),
          reason:
              'synchronous rejection does not race, the margin is seconds-scale',
        );
        fake.script([complete(1, actualLength: 2)]);
        await held;
        fake.checkDrained();
      },
    );

    test(
      'pipeline-level criterion: a zero-in-flight window does not admit — untimed in flight is rejected too',
      () async {
        final (_, _, _, inEp, _) = await _open(_interruptDevice());

        final untimed = inEp.read(64); // no timeout: an untimed in-flight read
        final untimedCheck = expectLater(
          untimed,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await expectLater(
          inEp.read(64, timeout: const Duration(seconds: 5)),
          throwsA(_exclusive()),
          reason:
              '"no timed in flight" does not constitute admission — any in-flight transfer would be'
              ' collateral-killed by the endpoint-level cancel; synchronous rejection does not race, the margin is seconds-scale',
        );
        // Criterion release: once the untimed transfer settles, timed calls are admitted again (see the retry-succeeds case).
        await inEp.cancelAll();
        await untimedCheck;
      },
    );

    test('Duration.zero = immediate timeout requires no exclusivity', () async {
      final (_, _, _, inEp, _) = await _open(_interruptDevice());

      final held = inEp.submit(64);
      final heldCheck = expectLater(
        held,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await expectLater(
        inEp.read(64, timeout: Duration.zero),
        throwsA(isA<UsbTimeoutException>()),
        reason:
            'an immediate timeout never enters the system and takes no cancel action — no blast radius means no exclusivity precondition',
      );
      await inEp.cancelAll();
      await heldCheck;
    });
  });

  group('direction two: submissions arriving while a timed call is in flight', () {
    test(
      'submit / read rejected the same way; endpoint-level criterion — other endpoints enter the system normally',
      () async {
        final (fake, _, _, inEp, outEp) = await _open(_interruptDevice());

        final timed = inEp.read(64, timeout: const Duration(milliseconds: 10));
        await expectLater(inEp.submit(64), throwsA(_exclusive()));
        await expectLater(
          inEp.read(64),
          throwsA(_exclusive()),
          reason:
              'untimed read belongs to the submit family too — it would be collateral-killed by the endpoint-level cancel',
        );
        // OUT is a different endpoint (0x02) — outside the IN endpoint's exclusivity blast radius, it delivers normally.
        final writing = outEp.write(Uint8List.fromList([1]));
        await expectLater(timed, throwsA(isA<UsbTimeoutException>()));
        fake.script([complete(2, actualLength: 1)]);
        expect(await writing, 1);
        fake.checkDrained();
      },
    );

    test(
      'retry succeeds once the timed call settles (the disposition basis for the timing-conflict shape)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_interruptDevice());

        // Round one: the timed read times out (submissions during it are rejected).
        await expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 10)),
          throwsA(isA<UsbTimeoutException>()),
        );
        // Round two: the reservation died with it — the submission enters the system normally.
        final future = inEp.submit(64);
        fake.script([
          complete(2, data: [9]),
        ]);
        expect((await future).data, [9]);
        fake.checkDrained();
      },
    );

    test(
      'cancelAll lands first and releases exclusivity: new submissions normal after the Cancelled settlement',
      () async {
        final (fake, _, _, inEp, _) = await _open(_interruptDevice());

        final timed = inEp.read(64, timeout: const Duration(seconds: 5));
        final cancelled = inEp.cancelAll();
        await expectLater(
          timed,
          throwsA(isA<UsbTransferCancelledException>()),
          reason:
              'the user cancel lands first → Cancelled (first trigger decides the type)',
        );
        await cancelled;
        final future = inEp.submit(64);
        fake.script([
          complete(2, data: [1]),
        ]);
        expect((await future).data, [1]);
        fake.checkDrained();
      },
    );
  });

  group('timeout vehicle: timer + endpoint-level cancel', () {
    test(
      'timed read timeout → Timeout (no script step pending, the timer triggers the endpoint cancel)',
      () async {
        final (_, _, _, inEp, _) = await _open(_interruptDevice());

        await expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 30)),
          throwsA(isA<UsbTimeoutException>()),
        );
        expect(inEp.pending, 0);
      },
    );

    test('timed write timeout follows the same rule (OUT direction)', () async {
      final (_, _, _, _, outEp) = await _open(_interruptDevice());

      await expectLater(
        outEp.write(
          Uint8List.fromList([1, 2, 3]),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<UsbTimeoutException>()),
      );
    });

    test(
      'timeout carries partialData (partial bytes recalled by the endpoint cancel are always copied)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_interruptDevice());
        fake.endpointCancelPartialData = [1, 2, 3, 4];

        await expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 30)),
          throwsA(
            isA<UsbTimeoutException>()
                .having((e) => e.partialData, 'partialData', [1, 2, 3, 4])
                .having((e) => e.actualLength, 'actualLength', 4),
          ),
          reason:
              'timer (timerFired) + endpoint cancel (cancelled category) → Timeout type',
        );
      },
    );
  });

  // Discriminating test for the "timer fires first" half: in the macOS
  // shape (knob true) that race cannot be constructed — direction one
  // rejects a timed call meeting any in-flight transfer or live pipeline,
  // direction two rejects the submit family while a timed call is in
  // flight (never registered), and double timed calls are rejected
  // atomically; when the timer fires the in-flight set is exactly
  // {the timed transfer}, so the single-transfer cancel has no collateral
  // surface, and the fake delivers endpoint-level cancels immediately.
  // The typing path is shared by both shapes, so this half lands on the
  // Windows/Linux shape (knob false, single-transfer cancelTransfer —
  // other in-flight transfers are KEPT): the window is built like the
  // bulk side (see bulk_transfer_test's timer-lands-first group;
  // singleCancelDeliveryDelay defers completion delivery, mirroring
  // CancelIoEx / DISCARDURB retire-then-complete ordering).
  group('race discrimination: the "timer fires first" half (Windows/Linux shape)', () {
    test(
      'timer lands first, cancelAll arrives later → Timeout (first trigger decides the type)',
      () async {
        final (fake, _, _, inEp, _) = await _open(
          _interruptDevice(),
          exclusive: false,
        );
        // Knob: defer the single-transfer cancel's completion delivery —
        // building the window "timer fired (cancelTransfer retired the
        // transfer), cancelAll snapshot lands next, completion still in
        // transit".
        fake.singleCancelDeliveryDelay = const Duration(milliseconds: 300);

        // Attach assertions first (an error completing before its listener becomes an unhandled async error — inherent to Dart).
        final timedCheck = expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 30)),
          throwsA(isA<UsbTimeoutException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        // The timer has fired and the completion is in transit (t+300ms) —
        // cancelAll lands after it (the snapshot still catches the
        // unsettled record): first trigger wins → Timeout, not Cancelled.
        expect(
          inEp.pending,
          1,
          reason:
              'window validity: retired ≠ settled — the timed transfer with its completion in transit'
              ' stays in the table, so the cancelAll snapshot can still catch it',
        );
        await inEp.cancelAll();
        await timedCheck;
      },
    );

    test(
      'timer wins × other in-flight on the same endpoint: timed=Timeout, other=Cancelled (killed by cancelAll, not collateral damage from the timer)',
      () async {
        final (fake, _, _, inEp, _) = await _open(
          _interruptDevice(),
          exclusive: false,
        );
        fake.singleCancelDeliveryDelay = const Duration(milliseconds: 300);

        final otherCheck = expectLater(
          inEp.submit(
            64,
          ), // another in-flight transfer (id 1, no script step = pending)
          throwsA(isA<UsbTransferCancelledException>()),
        );
        final timedCheck = expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 30)), // id 2
          throwsA(isA<UsbTimeoutException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        // The timer has fired: the single-transfer cancel retired only
        // the timed transfer (id 2) — the other (id 1) is KEPT (the
        // single-transfer vehicle never kills bystanders) and only
        // cancelAll settles it as Cancelled. This pins the reachable
        // verdict for "timer wins with another in-flight on the same
        // endpoint": it dies with the user's cancelAll, not the timer.
        // pending=2 also pins the window (a mistaken endpoint-level
        // cancel would have drained both records to 0 by now).
        expect(inEp.pending, 2);
        await inEp.cancelAll();
        await otherCheck;
        await timedCheck;
        expect(inEp.pending, 0, reason: 'both settlements leave the table');
        fake.checkDrained();
      },
    );
  });

  group(
    'concurrent double timed atomicity (criterion check + exclusive reservation in the synchronous section)',
    () {
      test(
        'double timed must not both pass the criterion: exactly one enters the system, the other Exclusive',
        () async {
          final (_, _, _, inEp, _) = await _open(_interruptDevice());

          final first = inEp.read(
            64,
            timeout: const Duration(milliseconds: 10),
          );
          final second = inEp.read(64, timeout: const Duration(seconds: 5));
          await expectLater(
            second,
            throwsA(_exclusive()),
            reason:
                'the second call is rejected in its synchronous section — the margin is seconds-scale (no racing the timer)',
          );
          await expectLater(first, throwsA(isA<UsbTimeoutException>()));
        },
      );

      test(
        'the reservation completes inside the synchronous section: pending=1 right after the first call returns, the second call decidable immediately (no event-loop turn)',
        () async {
          final (_, _, _, inEp, _) = await _open(_interruptDevice());

          final firstCheck = expectLater(
            inEp.read(64, timeout: const Duration(seconds: 5)),
            throwsA(isA<UsbTransferCancelledException>()),
          );
          expect(
            inEp.pending,
            1,
            reason:
                'registration completes within the synchronous section of read — criterion check and reservation are atomic',
          );
          expectLater(
            inEp.read(64, timeout: const Duration(seconds: 5)),
            throwsA(_exclusive()),
          );
          await inEp.cancelAll();
          await firstCheck;
        },
      );

      test(
        'IN/OUT endpoints hold exclusivity separately: crossing concurrency does not reject each other',
        () async {
          final (_, _, _, inEp, outEp) = await _open(_interruptDevice());

          final reading = inEp.read(
            64,
            timeout: const Duration(milliseconds: 10),
          );
          final writing = outEp.write(
            Uint8List.fromList([1]),
            timeout: const Duration(milliseconds: 10),
          );
          // Both enter the system (each endpoint has its own criterion) and each times out.
          await expectLater(reading, throwsA(isA<UsbTimeoutException>()));
          await expectLater(writing, throwsA(isA<UsbTimeoutException>()));
        },
      );
    },
  );

  group('platform gating and positive bulk coexistence (demarcation)', () {
    test(
      'bulk endpoint: a timed call fully coexists with concurrent submit (single-transfer timeout vehicle)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final held = inEp.submit(512); // concurrent in-flight transfer
        await expectLater(
          inEp.read(512, timeout: const Duration(milliseconds: 30)),
          throwsA(isA<UsbTimeoutException>()),
        );
        fake.script([
          complete(1, data: [6]),
        ]);
        expect((await held).data, [
          6,
        ], reason: 'the in-flight one was not collateral-killed');
        fake.checkDrained();
      },
    );

    test(
      'Windows/Linux shape (knob false): interrupt timed has no exclusivity, uses single-transfer cancel',
      () async {
        final (fake, _, _, inEp, _) = await _open(
          _interruptDevice(),
          exclusive: false,
        );

        final held = inEp.submit(
          64,
        ); // in flight (not a rejection criterion in the non-macOS shape)
        await expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 30)),
          throwsA(isA<UsbTimeoutException>()),
          reason:
              'the single-transfer cancel vehicle is fully present — timed coexists with concurrent in-flight',
        );
        fake.script([
          complete(1, data: [8]),
        ]);
        expect(
          (await held).data,
          [8],
          reason:
              'the single-transfer cancel did not collateral-kill the in-flight one',
        );
        fake.checkDrained();
      },
    );

    // ----- Windows-face rerun: positive coexistence of timed
    // convenience calls with pipelines (live streams/sinks). The same
    // scenario is an Exclusive rejection in the macOS shape (see the
    // corresponding group in stream_sink_test); the single-transfer
    // cancel vehicle (CancelIoEx / DISCARDURB) means no rejection and
    // no collateral damage. -----

    test(
      'Windows shape: interrupt timed × live stream coexist — no rejection, no collateral kill',
      () async {
        final (fake, _, _, inEp, _) = await _open(
          _interruptDevice(),
          exclusive: false,
        );

        final received = <Uint8List>[];
        final sub = inEp.stream().listen(received.add);
        await Future<void>.delayed(
          Duration.zero,
        ); // subscription refills enter the system (ids 1, 2)

        await expectLater(
          inEp.read(64, timeout: const Duration(milliseconds: 30)),
          throwsA(isA<UsbTimeoutException>()),
          reason:
              'a live pipeline is not a rejection criterion (the criterion is macOS interrupt only)',
        );

        // The stream pipeline survives the single-transfer cancel: in-flight refills deliver normally.
        fake.script([
          complete(1, data: [3]),
          complete(2, data: [4]),
        ]);
        await fake.idle();
        await sub.cancel();
        expect(
          received,
          [
            Uint8List.fromList([3]),
            Uint8List.fromList([4]),
          ],
          reason:
              'the pipeline survives the timed settlement, deliveries undisturbed',
        );
        fake.checkDrained();
      },
    );

    test(
      'Windows shape: interrupt timed write × live sink coexist — no rejection, in-flight undisturbed',
      () async {
        final (fake, _, _, _, outEp) = await _open(
          _interruptDevice(),
          exclusive: false,
        );

        final sink = outEp
            .sink(); // no batching by default: add submits immediately (id 1)
        sink.add(Uint8List.fromList(List.filled(64, 9)));

        await expectLater(
          outEp.write(
            Uint8List.fromList([1]),
            timeout: const Duration(milliseconds: 30),
          ),
          throwsA(isA<UsbTimeoutException>()),
          reason:
              'timed write coexists with a live sink (this scenario is Exclusive in the macOS shape)',
        );

        fake.script([complete(1, actualLength: 64)]);
        await sink.close(); // in-flight write settles → done completes normally
        fake.checkDrained();
      },
    );

    test(
      'timeout extremes: negative duration throws ArgumentError synchronously, null stays untimed',
      () async {
        final (fake, _, _, inEp, _) = await _open(_interruptDevice());

        expect(
          () => inEp.read(64, timeout: const Duration(milliseconds: -1)),
          throwsArgumentError,
        );
        final reading = inEp.read(
          64,
        ); // null = no time limit: no exclusivity required
        fake.script([
          complete(1, data: [5]),
        ]);
        expect(await reading, [5]);
        fake.checkDrained();
      },
    );

    test(
      'untimed × live pipeline coexistence (the admission half of the first sentence — test-review batch:'
      ' existing null cases had no pipeline present)',
      () async {
        // In the macOS shape the exclusivity criterion applies only to
        // convenience calls with a timeout: untimed read/write with a live
        // stream/sink run normally — pulling null into the criterion goes
        // red here.
        final (fake, _, _, inEp, outEp) = await _open(
          _interruptDevice(),
          exclusive: true,
        );

        final received = <Uint8List>[];
        final sub = inEp.stream().listen(received.add);
        await Future<void>.delayed(
          Duration.zero,
        ); // stream refills in flight (ids 1, 2)

        final reading = inEp.read(64); // no timeout — no exclusivity required
        final sink = outEp.sink();
        final writing = outEp.write(Uint8List.fromList(List.filled(64, 7)));

        // All lanes deliver normally (id order: 1, 2 stream, 3 read, 4
        // write — the sink holds no id until add; matches the script).
        fake.script([
          complete(1, data: [1]),
          complete(2, data: [2]),
          complete(3, data: [3]),
          complete(4, actualLength: 64),
        ]);
        expect(await reading, [
          3,
        ], reason: 'untimed read is outside the exclusivity criterion');
        expect(
          await writing,
          64,
          reason: 'untimed write is outside the exclusivity criterion',
        );
        await fake.idle();
        await sub.cancel();
        expect(
          received,
          hasLength(2),
          reason: 'the stream pipeline was not collateral-killed',
        );
        await sink.close();
        fake.checkDrained();
      },
    );
  });

  group('clearHalt', () {
    test(
      'live-state call: reaches the backend with correct addresses (test-review batch: originally zero assertions)',
      () async {
        final (fake, _, iface, inEp, outEp) = await _open(_interruptDevice());
        await inEp.clearHalt();
        await outEp.clearHalt();
        expect(
          fake.clearHaltCalls,
          [0x81, 0x02],
          reason:
              'core forwarding reaches the backend, endpoint addresses correct each time (the fake record is the semantics)',
        );
        // The interface is not released: the record keeps accumulating.
        await iface.endpoint(0x81).clearHalt();
        expect(fake.clearHaltCalls, hasLength(3));
      },
    );

    test(
      'dead state: synchronous StateError (the endpoint dies with the interface)',
      () async {
        final (_, _, iface, inEp, _) = await _open(_interruptDevice());
        await iface.release();
        expect(inEp.clearHalt, throwsStateError);
      },
    );
  });
}
