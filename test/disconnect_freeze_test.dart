// Windows-style disconnect freeze: after the disconnect flag is set, the
// submit family synthesizes a Disconnected completion; combined with the
// dead-state ranking (persistent dead states checked first, the
// disconnect flag second) and the close/release boundedness regressions
// (disconnect + new submit → close returns within a bound).
//
// Driver shape: a live watchDevices session (the flag is set when the
// BackendDeviceLeft event is orchestrated; without a watch there is no
// flag) plus the fake knob disconnectSubmissionsAccepted, which mirrors
// the Windows accepted-submission window (without the guard, an accepted
// submission hangs forever and cancellation is useless on a gone device).
// The default Linux/macOS rejection shape is already pinned in
// bulk_transfer_test and is not redone here.
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (flash-drive vector: interface 0 bulk IN 0x81 + bulk OUT 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Submission-settlement assertion body with the disconnect flag present
/// (the wording is the unified semantics — same source as the
/// batch-termination message).
final _disconnected = isA<UsbTransferDisconnectedException>().having(
  (e) => e.message,
  'message',
  contains('disconnected'),
);

/// Capture face for "settles with an error": done / close must not
/// succeed (fail's Never return type must not leak into then-callback
/// inference, or the statements after it become dead code).
Future<Object> _errorOf(Future<void> f) async {
  try {
    await f;
  } on Object catch (e) {
    return e;
  }
  fail('the Future must not succeed');
}

/// Stream-subscription capture leg (shared by the pipeline cases):
/// subscribe → collect the error → await done (5s bound) → unsubscribe,
/// returning the first error (an error-closed pipeline yields exactly
/// one; more than one explodes via `.single` and fails the test).
Future<Object> _errorOfStream(Stream<void> stream) async {
  final errors = <Object>[];
  final done = Completer<void>();
  final sub = stream.listen((_) {}, onError: errors.add, onDone: done.complete);
  await done.future.timeout(const Duration(seconds: 5));
  await sub.cancel();
  return errors.single;
}

/// Open + claim + endpoints + a watch (the flag-setting face). [accepted]
/// is the [FakeUsbBackend.disconnectSubmissionsAccepted] knob value
/// (default true = the Windows accepted-submission shape).
/// Returns (fake, device, handle, iface, IN, OUT, watch subscription).
Future<
  (
    FakeUsbBackend,
    FakeDevice,
    UsbDeviceHandle,
    UsbInterface,
    UsbInEndpoint,
    UsbOutEndpoint,
    StreamSubscription<UsbHotplugEvent>,
  )
>
_open({bool accepted = true}) async {
  final device = _bulkDevice();
  final fake = FakeUsbBackend(devices: [device]);
  fake.disconnectSubmissionsAccepted =
      accepted; // Windows accepted-submission shape.
  debugBackend = fake;
  final sub = watchDevices().listen((_) {});
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (
    fake,
    device,
    handle,
    iface,
    iface.endpoint(0x81) as UsbInEndpoint,
    iface.endpoint(0x02) as UsbOutEndpoint,
    sub,
  );
}

/// Disconnect + event delivery (flag set): unplug hands the in-flight
/// settlement to the core (Windows does not actively complete in-flight
/// IO on unplug; the settlement is synthesized by the core), then yields
/// one event-loop turn.
Future<void> _unplugDelivered(FakeUsbBackend fake, FakeDevice device) async {
  fake.unplug(device, backendSideFinalize: false);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('disconnect-flag matrix (five entries settle by simulated completion)', () {
    test('IN submit / read · OUT write / submit / submitZlp: settle as '
        'Disconnected from the completion side — never reach the backend, '
        'take no FIFO slot', () async {
      final (fake, device, _, _, inEp, outEp, sub) = await _open();
      await _unplugDelivered(fake, device);

      // Each of the five entries: same-type settlement, and the backend's
      // submission ledger stays empty (zero acceptances — the strongest
      // observable face of "a synthesized completion takes no FIFO slot").
      await expectLater(inEp.submit(512), throwsA(_disconnected));
      await expectLater(
        inEp.read(512, timeout: const Duration(seconds: 2)),
        throwsA(_disconnected),
      );
      await expectLater(outEp.submit(Uint8List(64)), throwsA(_disconnected));
      await expectLater(outEp.submitZlp(), throwsA(_disconnected));
      await expectLater(
        outEp.write(Uint8List(64), timeout: const Duration(seconds: 2)),
        throwsA(_disconnected),
      );
      expect(
        fake.submissions,
        isEmpty,
        reason:
            'the guard short-circuits in the synchronous section — zero backend acceptances',
      );

      await sub.cancel();
    });

    test('convenience-layer timed read settles Disconnected immediately '
        '(the hung-timed-read shape dissolved — the timeout timer is never '
        'armed)', () async {
      final (fake, device, _, _, inEp, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      // The type assertion is the discriminator: if the convenience-layer
      // timeout were armed, the settlement type would be the Timeout
      // family (the real failure shape was an armed timeout with a
      // useless cancellation and a forever-pending Future; the 5s outer
      // bound turns that regression into a fast failure).
      await expectLater(
        inEp
            .read(512, timeout: const Duration(seconds: 2))
            .timeout(const Duration(seconds: 5)),
        throwsA(_disconnected),
      );
      expect(fake.submissions, isEmpty);

      await sub.cancel();
    });

    test(
      'transfers in flight at disconnect still batch-settle (the flag only blocks new submissions)',
      () async {
        final (fake, device, _, _, inEp, _, sub) = await _open();
        // No script: the submission is accepted and hangs; when the
        // disconnect event arrives, the core synthesizes Disconnected (the
        // registry's message differs from the guard's — asserted by type).
        // The listener goes on first (propagation without a listener is an
        // unhandled zone error).
        final future = inEp.submit(512);
        var settled = false;
        future.then<void>(
          (_) {},
          onError: (_) {
            settled = true;
          },
        );
        await Future<void>.delayed(
          Duration.zero,
        ); // Let the submission land in flight first.
        await _unplugDelivered(fake, device);
        expect(
          settled,
          true,
          reason:
              'the in-flight batch settlement completes before the assertion face',
        );
        await expectLater(
          future,
          throwsA(isA<UsbTransferDisconnectedException>()),
        );

        await sub.cancel();
      },
    );
  });

  group(
    'death-state-cell ranking against the disconnect flag (persistent death wins)',
    () {
      test('×closed: submit after disconnect→close settles as Cancelled '
          '(the handle-was-closed wording — death-state first rank)', () async {
        final (fake, device, handle, _, inEp, outEp, sub) = await _open();
        await _unplugDelivered(fake, device);

        await handle
            .close(); // close after disconnect is bounded (see the group below).
        await expectLater(
          inEp.submit(512),
          throwsA(
            isA<UsbTransferCancelledException>().having(
              (e) => e.message,
              'message',
              contains('handle was closed'),
            ),
          ),
        );
        await expectLater(
          outEp.write(Uint8List(64)),
          throwsA(isA<UsbTransferCancelledException>()),
        );
        expect(fake.submissions, isEmpty);
        await sub.cancel();
      });

      test(
        '×released: submit after disconnect→release settles as Cancelled '
        '(the interface-was-released wording — death-state first rank)',
        () async {
          final (fake, device, _, iface, inEp, _, sub) = await _open();
          await _unplugDelivered(fake, device);

          await iface
              .release(); // release after disconnect is bounded (the in-flight set is always empty).
          await expectLater(
            inEp.submit(512),
            throwsA(
              isA<UsbTransferCancelledException>().having(
                (e) => e.message,
                'message',
                contains('interface was released'),
              ),
            ),
          );
          expect(fake.submissions, isEmpty);
          await sub.cancel();
        },
      );

      test('×invalidated: reset→disconnect dual-flag submit settles as '
          'Invalidated (the invalidated wording — the ranking\'s disconnect '
          'extension)', () async {
        final (fake, device, handle, _, inEp, _, sub) = await _open();
        await handle
            .reset(); // reset succeeds first and sets _invalidated (the fake keeps the device object).
        await _unplugDelivered(
          fake,
          device,
        ); // The disconnect then sets _disconnected.

        await expectLater(
          inEp.submit(512),
          throwsA(
            isA<UsbTransferInvalidatedException>().having(
              (e) => e.message,
              'message',
              contains('handle was reset/setConfiguration'),
            ),
          ),
        );
        expect(fake.submissions, isEmpty);
        await sub.cancel();
      });
    },
  );

  group('scenario regression (close / release orchestration stays bounded)', () {
    test('disconnect + new submit (refused) → close returns bounded '
        '(the >150s hang shape dissolved)', () async {
      final (fake, device, handle, _, inEp, _, sub) = await _open();
      await _unplugDelivered(fake, device);

      // The hang report's operational sequence (disconnect → new submit →
      // close): the guard rejects the submission in the synchronous
      // section → the _cancelInFlight wait face is always empty → close is
      // no longer suppressed by a hung submission (the flag is set after
      // the batch settlement — the timing cash-in of an already-drained
      // in-flight set).
      await expectLater(inEp.submit(512), throwsA(_disconnected));
      expect(fake.submissions, isEmpty);
      await handle.close().timeout(const Duration(seconds: 5));
      await sub.cancel();
    });

    test(
      'close directly after disconnect (no new submit) is bounded too (the correct-posture path does not regress)',
      () async {
        final (fake, device, handle, _, _, _, sub) = await _open();
        await _unplugDelivered(fake, device);

        await handle.close().timeout(const Duration(seconds: 5));
        await sub.cancel();
      },
    );

    test(
      'disconnect + new submit + release: the interface-reclaim path stays bounded',
      () async {
        final (fake, device, _, iface, inEp, _, sub) = await _open();
        await _unplugDelivered(fake, device);

        await expectLater(inEp.submit(512), throwsA(_disconnected));
        await iface.release().timeout(const Duration(seconds: 5));
        await sub.cancel();
      },
    );
  });

  group(
    'pipeline three-entry guard (new pipelines after disconnect close with Disconnected immediately)',
    () {
      /// Scenario leg for a new stream subscription after disconnect:
      /// returns an (error, backendSubmissions) record. Both knob shapes
      /// (true = Windows accepts / false = Linux rejects) converge on the
      /// same type — after the guard short-circuits synchronously, the two
      /// shapes are indistinguishable to the backend.
      Future<({Object error, int backendSubmissions})>
      streamLegAfterDisconnect({required bool accepted}) async {
        final (fake, device, _, _, inEp, _, sub) = await _open(
          accepted: accepted,
        );
        await _unplugDelivered(fake, device);

        final error = await _errorOfStream(inEp.stream(transferSize: 512));
        await sub.cancel();
        final count = fake.submissions.length;
        resetBackend(); // Self-contained leg: swapping backends requires a
        // reset first — the precondition for running both shapes back to back.
        return (error: error, backendSubmissions: count);
      }

      /// Scenario leg for a new sink enqueue after disconnect (add + close flush), same return face.
      Future<({Object error, int backendSubmissions})> sinkLegAfterDisconnect({
        required bool accepted,
        bool terminateZlp = false,
      }) async {
        final (fake, device, _, _, _, outEp, sub) = await _open(
          accepted: accepted,
        );
        await _unplugDelivered(fake, device);

        final sink = outEp.sink(terminateWithZeroLengthPacket: terminateZlp);
        Object error;
        if (terminateZlp) {
          // No add: close goes straight to the terminating ZLP — the pipelineSubmitZlp discriminator.
          error = await _errorOf(sink.close());
        } else {
          sink.add(Uint8List(64));
          error = await _errorOf(sink.done);
          await _errorOf(
            sink.close(),
          ); // Already sealed: idempotent return of the same sealed Future.
        }
        await sub.cancel();
        final count = fake.submissions.length;
        resetBackend(); // Self-contained leg: swapping backends requires a reset first.
        return (error: error, backendSubmissions: count);
      }

      test(
        'new stream subscription (pipelineSubmitIn): both shapes converge '
        '— immediate Disconnected error close + zero backend acceptances',
        () async {
          final win = await streamLegAfterDisconnect(accepted: true);
          final linux = await streamLegAfterDisconnect(accepted: false);
          expect(
            win.error,
            _disconnected,
            reason:
                'Windows accepted-submission shape: the guard precedes the backend',
          );
          expect(
            linux.error,
            _disconnected,
            reason:
                'Linux refused-submission shape: aligned with the natural form',
          );
          expect(
            win.backendSubmissions,
            0,
            reason:
                'the guard short-circuits in the synchronous section (no FIFO slot taken)',
          );
          expect(
            linux.backendSubmissions,
            0,
            reason:
                'the guard short-circuit keeps even the refused-submission shape off the backend',
          );
        },
      );

      test('new sink add (pipelineSubmitOut): both shapes converge — done '
          'fails with Disconnected immediately + zero backend acceptances', () async {
        final win = await sinkLegAfterDisconnect(accepted: true);
        final linux = await sinkLegAfterDisconnect(accepted: false);
        expect(
          win.error,
          _disconnected,
          reason:
              'Windows accepted-submission shape: the guard precedes the backend',
        );
        expect(
          linux.error,
          _disconnected,
          reason:
              'Linux refused-submission shape: aligned with the natural form',
        );
        expect(
          win.backendSubmissions,
          0,
          reason:
              'the guard short-circuits in the synchronous section (no FIFO slot taken)',
        );
        expect(
          linux.backendSubmissions,
          0,
          reason:
              'the guard short-circuit keeps even the refused-submission shape off the backend',
        );
      });

      test(
        'new sink close-flush ZLP (pipelineSubmitZlp): Disconnected '
        'immediately — the close flush never enters the hang window',
        () async {
          final (fake, device, _, _, _, outEp, sub) = await _open();
          await _unplugDelivered(fake, device);

          final sink = outEp.sink(terminateWithZeroLengthPacket: true);
          await expectLater(sink.close(), throwsA(_disconnected));
          expect(fake.submissions, isEmpty);
          await sub.cancel();
        },
      );

      test(
        'sink close with no ZLP and nothing queued: done completes normally (the zero-submission path is untouched)',
        () async {
          final (fake, device, _, _, _, outEp, sub) = await _open();
          await _unplugDelivered(fake, device);

          final sink = outEp.sink();
          await sink.close();
          expect(fake.submissions, isEmpty);
          await sub.cancel();
        },
      );
    },
  );

  group(
    'pipeline flag-combination ranking (death state checked first, disconnect flag second)',
    () {
      // The pipeline-entry combination cells are constructed through the
      // "stream() created before the dead state + listened after it" window
      // (an unsubscribed pipeline is not in the kill registry — the border
      // window between creation-face live pipelines and kill-face layering;
      // the sink side attaches at creation, so its dead state always arrives
      // via pipelineShutdown — an existing face, not this group's
      // discriminator).

      test('×closed: subscription after disconnect→close settles as '
          'Cancelled (the handle-was-closed wording — death-state first '
          'rank)', () async {
        final (fake, device, handle, _, inEp, _, sub) = await _open();
        final stream = inEp.stream(
          transferSize: 512,
        ); // Created before the dead state.
        await _unplugDelivered(fake, device);
        await handle.close();

        final error = await _errorOfStream(stream);
        expect(
          error,
          isA<UsbTransferCancelledException>().having(
            (e) => e.message,
            'message',
            contains('handle was closed'),
          ),
        );
        expect(fake.submissions, isEmpty);
        await sub.cancel();
      });

      test('×released: subscription after disconnect→release settles as '
          'Cancelled (the interface-was-released wording — death-state '
          'first rank)', () async {
        final (fake, device, _, iface, inEp, _, sub) = await _open();
        final stream = inEp.stream(transferSize: 512);
        await _unplugDelivered(fake, device);
        await iface.release();

        final error = await _errorOfStream(stream);
        expect(
          error,
          isA<UsbTransferCancelledException>().having(
            (e) => e.message,
            'message',
            contains('interface was released'),
          ),
        );
        expect(fake.submissions, isEmpty);
        await sub.cancel();
      });

      test('×invalidated: reset→disconnect dual-flag subscription settles '
          'as Invalidated (the invalidated wording — death-state first '
          'rank)', () async {
        final (fake, device, handle, _, inEp, _, sub) = await _open();
        final stream = inEp.stream(transferSize: 512);
        await handle
            .reset(); // reset succeeds first and sets _invalidated (the fake keeps the device object).
        await _unplugDelivered(
          fake,
          device,
        ); // The disconnect then sets _disconnected.

        final error = await _errorOfStream(stream);
        expect(
          error,
          isA<UsbTransferInvalidatedException>().having(
            (e) => e.message,
            'message',
            contains('handle was reset/setConfiguration'),
          ),
        );
        expect(fake.submissions, isEmpty);
        await sub.cancel();
      });
    },
  );

  group(
    'regression (the close side-door via the stream/sink channels, dissolved)',
    () {
      test('disconnect + new stream subscription (refused) → close returns '
          'bounded (the case1 side-door shape dissolved)', () async {
        final (fake, device, handle, _, inEp, _, sub) = await _open();
        await _unplugDelivered(fake, device);

        await _errorOfStream(inEp.stream(transferSize: 512));
        expect(
          fake.submissions,
          isEmpty,
          reason: 'the registry stays empty → the close wait face stays empty',
        );
        await handle.close().timeout(const Duration(seconds: 5));
        await sub.cancel();
      });

      test(
        'disconnect + new sink enqueue (refused) → close returns bounded (the case2 side-door shape)',
        () async {
          final (fake, device, handle, _, _, outEp, sub) = await _open();
          await _unplugDelivered(fake, device);

          final sink = outEp.sink();
          sink.add(Uint8List(64));
          await expectLater(sink.done, throwsA(_disconnected));
          expect(fake.submissions, isEmpty);
          await handle.close().timeout(const Duration(seconds: 5));
          await sub.cancel();
        },
      );
    },
  );
}
