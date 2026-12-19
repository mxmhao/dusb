// Bulk transfer core public-surface regression: submit Future-per-transfer,
// the read/write convenience layer (per-transfer timeouts), cancelAll
// snapshot semantics, cancellation races decided by whichever fires first,
// timeouts carrying partialData, disconnect/reset close-out types, the
// close/release disposal order, submission-side failure classification,
// argument-domain rejection delivered from the completion side, and the
// synchronous-throw backend-breach defense.
//
// Fake injected, everything through the public API. resetBackend resets
// transferId to a deterministic in-process order (first submission = 1),
// so script steps address transfers by submission order. Per-case
// isolation as in handle_chain_test: resetBackend before and after.
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (flash-drive vector: interface 0, bulk IN 0x81 + bulk OUT
/// 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Interrupt device (HID vector: interface 0, interrupt IN 0x81 + OUT
/// 0x02, mps 64).
FakeDevice _interruptDevice() =>
    fakeDeviceFromVector(_vector('golden-hid-gamepad'));

/// Boilerplate for open + claim + endpoint lookup: returns
/// (fake, handle, iface, IN, OUT).
Future<
  (FakeUsbBackend, UsbDeviceHandle, UsbInterface, UsbInEndpoint, UsbOutEndpoint)
>
_open(FakeDevice device) async {
  final fake = FakeUsbBackend(devices: [device]);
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

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('submission and completion (default channel)', () {
    test(
      'IN submit: success + short-read truncation (actualLength takes effect)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.submit(1024);
        fake.script([
          complete(1, data: [1, 2, 3]),
        ]); // 3-byte short read
        final result = await future;

        expect(result.actualLength, 3);
        expect(result.data, Uint8List.fromList([1, 2, 3]));
      },
    );

    test(
      'IN submit: zero-length success (ZLP / empty read) delivers empty data (n==0 early-exit shape pin)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.submit(512);
        fake.script([
          complete(1),
        ]); // no data and actualLength = zero-length success
        final result = await future;

        expect(result.actualLength, 0);
        expect(
          result.data,
          isEmpty,
          reason:
              'n == 0 keeps the Uint8List(0) early exit, never entering the owned copy-out',
        );
      },
    );

    test(
      'completion FIFO baseline (smoke level): equal delays deliver in submission order on one endpoint',
      () async {
        // Baseline only: with arrivals in submission order this test would
        // still pass without any reorder buffer — the discriminating cases
        // live in the out-of-order groups of fifo_reorder_test. Here we
        // only lock the ordered-arrival → ordered-delivery baseline.
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final order = <int>[];
        final f1 = inEp.submit(512).then((r) => order.add(1));
        final f2 = inEp.submit(512).then((r) => order.add(2));
        fake.script([
          complete(1, data: [10]),
          complete(2, data: [20]),
        ]);
        await Future.wait([f1, f2]);
        expect(order, [1, 2]);
      },
    );

    test('OUT submit: completion value = bytes ACKed by the device', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());

      final future = outEp.submit(Uint8List.fromList(List.filled(300, 7)));
      fake.script([complete(1, actualLength: 300)]);
      expect(await future, 300);
    });

    test(
      'pending count: submitted means in flight, settled means off the table (the pending face of the registry triple duty)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        expect(inEp.pending, 0);
        final future = inEp.submit(512);
        expect(inEp.pending, 1);
        fake.script([
          complete(1, data: [1]),
        ]);
        await future;
        expect(inEp.pending, 0);
      },
    );
  });

  group(
    'parameter-domain rejection on the completion side (simulated completions take no slot)',
    () {
      test(
        'IN: zero length and non-multiples of maxPacketSize settle as InvalidTransfer',
        () async {
          final (_, _, _, inEp, _) = await _open(_bulkDevice());

          await expectLater(
            inEp.submit(0),
            throwsA(isA<UsbInvalidTransferException>()),
          );
          await expectLater(
            inEp.submit(100), // 100 % 512 != 0
            throwsA(isA<UsbInvalidTransferException>()),
          );
          await expectLater(
            inEp.read(0),
            throwsA(isA<UsbInvalidTransferException>()),
          );
        },
      );

      test(
        'OUT: zero-length data and length without a buffer are rejected the same way',
        () async {
          final (_, _, _, _, outEp) = await _open(_bulkDevice());

          await expectLater(
            outEp.submit(Uint8List(0)),
            throwsA(isA<UsbInvalidTransferException>()),
          );
          await expectLater(
            outEp.submit(Uint8List.fromList([1]), length: 1),
            throwsA(isA<UsbInvalidTransferException>()),
            reason: 'length without a buffer = misuse',
          );
          await expectLater(
            outEp.write(Uint8List(0)),
            throwsA(isA<UsbInvalidTransferException>()),
          );
        },
      );

      test(
        'simulated completions take no FIFO slot: after a rejection, normal submits on the same endpoint deliver as usual',
        () async {
          final (fake, _, _, inEp, _) = await _open(_bulkDevice());

          final rejectedCheck = expectLater(
            // rejected (never enters the system)
            inEp.submit(100),
            throwsA(isA<UsbInvalidTransferException>()),
          );
          // A simulated completion takes no id / FIFO slot: the rejected
          // one is unregistered, so the normal submission gets id 1.
          final ok = inEp.submit(512);
          fake.script([
            complete(1, data: [9]),
          ]);
          await rejectedCheck;
          expect((await ok).data, [9]);
        },
      );
    },
  );

  group('cancelAll (the only cancellation granularity)', () {
    test(
      'snapshot semantics: cancels the in-flight set, later new submits unaffected; returns after everything settles',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        // Attach assertions first (an erroring completion arriving before a
        // listener becomes an unhandled async error — inherent Dart Future
        // behavior).
        final f1Check = expectLater(
          inEp.submit(512),
          throwsA(isA<UsbTransferCancelledException>()),
        );
        final f2Check = expectLater(
          inEp.submit(512),
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await inEp.cancelAll(); // no script steps → both get cancelled
        await f1Check;
        await f2Check;
        expect(inEp.pending, 0);

        // Submissions afterwards deliver normally (snapshot semantics).
        final f3 = inEp.submit(512);
        fake.script([
          complete(3, data: [5]),
        ]);
        expect((await f3).data, [5]);
      },
    );

    test(
      'return timing: the future completes after the entire cancelled set settles',
      () async {
        final (_, _, _, inEp, _) = await _open(_bulkDevice());

        final f1 = inEp.submit(512);
        final settled = <int>[];
        f1.then((_) => settled.add(1), onError: (_) => settled.add(1));
        await inEp.cancelAll();
        // By the time the cancelAll Future completes, f1 must already be
        // settled.
        expect(settled, [1]);
      },
    );

    test(
      'already completed results are not rewritten: transfers that finished first keep their real outcomes',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final f1 = inEp.submit(512);
        fake.script([
          complete(1, data: [8]),
        ]);
        await f1;
        await inEp
            .cancelAll(); // already-settled transfers are not in the snapshot
        final result =
            await f1; // the Future is fixed: the real result can be re-read
        expect(result.data, [8]);
      },
    );

    test(
      'cancelAll with nothing in flight completes immediately, endpoint unaffected',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());
        var done = false;
        final cancelling = inEp.cancelAll().whenComplete(() => done = true);
        // Discriminable form of "completes immediately": after one event
        // loop turn it is done — the cancelled set is empty and there is
        // nothing to wait for.
        await Future<void>.delayed(Duration.zero);
        expect(
          done,
          isTrue,
          reason: 'empty in-flight set: cancelAll has nothing to wait for',
        );
        await cancelling;
        expect(inEp.pending, 0);
        // Submissions afterwards work normally (snapshot semantics:
        // cancellation only affects the in-flight set at call time).
        final future = inEp.submit(512);
        fake.script([
          complete(1, data: [9]),
        ]);
        expect((await future).data, [9]);
      },
    );
  });

  group('convenience-layer timeout (single-transfer implementation)', () {
    test(
      'timed read timeout → UsbTimeoutException (timer + single-transfer cancel carrier)',
      () async {
        final (_, _, _, inEp, _) = await _open(_bulkDevice());

        await expectLater(
          inEp.read(512, timeout: const Duration(milliseconds: 30)),
          throwsA(isA<UsbTimeoutException>()),
          reason:
              'no script step pointing at it = pending; the timer fires the single-transfer cancel → timeout type',
        );
        expect(
          inEp.pending,
          0,
          reason: 'the timed-out transfer has left the table',
        );
      },
    );

    test(
      'Duration.zero = immediate timeout: never reaches the system',
      () async {
        final (_, _, _, inEp, _) = await _open(_bulkDevice());

        await expectLater(
          inEp.read(512, timeout: Duration.zero),
          throwsA(isA<UsbTimeoutException>()),
        );
        expect(inEp.pending, 0);
      },
    );

    test(
      'cancelAll lands first → Cancelled (whichever fires first decides the type)',
      () async {
        final (_, _, _, inEp, _) = await _open(_bulkDevice());

        final timed = inEp.read(
          512,
          timeout: const Duration(milliseconds: 500),
        );
        // cancelAll lands first (the timer is far from due).
        final cancelFuture = inEp.cancelAll();
        await expectLater(timed, throwsA(isA<UsbTransferCancelledException>()));
        await cancelFuture;
      },
    );

    test(
      'timer lands first, cancelAll arrives later → Timeout (whichever fires first decides the type)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());
        // Knob: delays the completion delivery of a single-transfer cancel —
        // creating a window where the timer has fired (cancelTransfer has
        // retired the transfer), the cancelAll snapshot lands afterwards,
        // and the completion has not yet arrived.
        fake.singleCancelDeliveryDelay = const Duration(milliseconds: 300);

        // Attach assertions first (erroring completion before a listener =
        // unhandled async error, inherent to Dart).
        final timedCheck = expectLater(
          inEp.read(512, timeout: const Duration(milliseconds: 30)),
          throwsA(isA<UsbTimeoutException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        // At this point the timer has fired, the transfer is retired, and
        // the completion is in flight (t+300ms) — cancelAll lands after the
        // timer: whoever fires first fixes the type → Timeout (not
        // Cancelled).
        await inEp.cancelAll();
        await timedCheck;
      },
    );

    test(
      'timedOut category carries partialData (completion-side shape of a macOS kernel TO)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.submit(1024);
        fake.script([
          failWith(1, BackendTransferError.timedOut, partialData: [1, 2, 3, 4]),
        ]);
        await expectLater(
          future,
          throwsA(
            isA<UsbTimeoutException>()
                .having((e) => e.partialData, 'partialData', [1, 2, 3, 4])
                .having((e) => e.actualLength, 'actualLength', 4),
          ),
        );
      },
    );

    test(
      'bulk coexistence positive: timed calls and concurrent submits are not rejected',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final held = inEp.submit(
          512,
        ); // concurrent in-flight (no script step = parked)
        final timed = inEp.read(512, timeout: const Duration(milliseconds: 30));
        await expectLater(timed, throwsA(isA<UsbTimeoutException>()));

        // The in-flight one was not killed by mistake: delivers after a
        // normal completion.
        fake.script([
          complete(1, data: [6]),
        ]);
        expect((await held).data, [6]);
      },
    );

    test('timed write timeout follows the same rule (OUT direction)', () async {
      final (_, _, _, _, outEp) = await _open(_bulkDevice());

      await expectLater(
        outEp.write(
          Uint8List.fromList([1, 2]),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<UsbTimeoutException>()),
      );
    });

    test(
      'untimed read/write: submit + await semantics (null = untimed)',
      () async {
        final (fake, _, _, inEp, outEp) = await _open(_bulkDevice());

        final reading = inEp.read(512);
        final writing = outEp.write(Uint8List.fromList([1, 2, 3]));
        fake.script([
          complete(1, data: [4, 4]),
          complete(2, actualLength: 3),
        ]);
        expect(await reading, [4, 4]);
        expect(await writing, 3);
      },
    );

    // The full battery of timed convenience calls on interrupt endpoints
    // (both-direction exclusivity / atomicity / partialData / platform
    // gating) lives in interrupt_exclusive_test.

    test(
      'negative duration: synchronous ArgumentError (same guard as the control-transfer extremes)',
      () async {
        final (_, _, _, inEp, _) = await _open(_bulkDevice());
        expect(
          () => inEp.read(512, timeout: const Duration(milliseconds: -1)),
          throwsArgumentError,
        );
      },
    );
  });

  group('error family assembly (mapping table)', () {
    test(
      'STALL / Fault / other / unknown categories → the corresponding exception subfamilies',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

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
          isNot(isA<UsbAmbiguousStallException>()),
          reason:
              'macOS/Linux completion codes are injective, always surfacing as the parent type',
        );
        expect(
          await run(failWith(2, BackendTransferError.fault)),
          isA<UsbFaultException>(),
        );
        expect(
          await run(failWith(3, BackendTransferError.other)),
          isA<UsbOtherException>()
              .having((e) => e.partialData, 'partialData', isNull)
              .having((e) => e.actualLength, 'actualLength', 0),
        );
        expect(
          await run(
            failWith(4, BackendTransferError.unknown, platformCode: -536875370),
          ),
          isA<UsbUnknownTransferException>().having(
            (e) => e.osErrorCode,
            'osErrorCode',
            -536875370,
          ),
        );
        // invalid (a kernel-side -EINVAL completion): same rule as other —
        // no partialData by semantics (a partial length reported by the
        // completion side is dropped) and actualLength always 0.
        expect(
          await run(
            failWith(5, BackendTransferError.invalid, partialData: [9]),
          ),
          isA<UsbInvalidTransferException>()
              .having((e) => e.partialData, 'partialData', isNull)
              .having((e) => e.actualLength, 'actualLength', 0),
        );
      },
    );

    test('ambiguousStall: core-registry construction leg end to end', () async {
      // The Windows backend test only covers the enumeration half
      // (mapWinTransferCompletionError producing
      // BackendTransferError.ambiguousStall); this end-to-end case feeds
      // the enum straight through failWith to exercise the registry-side
      // construction of UsbAmbiguousStallException.
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.submit(512);
      fake.script([
        failWith(1, BackendTransferError.ambiguousStall, platformCode: 31),
      ]);
      await expectLater(
        future,
        throwsA(
          isA<UsbAmbiguousStallException>()
              .having((e) => e.osErrorCode, 'osErrorCode', 31)
              .having(
                (e) => e.message,
                'message names the cause',
                contains('ERROR_GEN_FAILURE'),
              ),
        ),
      );
    });

    test(
      'OUT error path keeps actualLength + partialData is always null '
      '(failWith previously had no standalone actualLength injection point; this face had zero coverage)',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        // The device already ACKed 300 bytes before the STALL — the
        // criterion for where a retry would resume.
        final future = outEp.submit(Uint8List.fromList(List.filled(512, 1)));
        fake.script([
          failWith(
            1,
            BackendTransferError.stall,
            actualLength: 300,
            platformCode: 9,
          ),
        ]);
        await expectLater(
          future,
          throwsA(
            isA<UsbStallException>()
                .having((e) => e.actualLength, 'actualLength (ACKed)', 300)
                .having(
                  (e) => e.partialData,
                  'partialData (always null for OUT)',
                  isNull,
                ),
          ),
        );
      },
    );

    test(
      'accepted-then-failed completion: other on the completion side, submit does not throw synchronously',
      () async {
        // The script's failWith takes the accepted-then-failed-completion
        // path; a true submission-side failure (accepted signal false) is
        // covered by the next test.
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final future = outEp.submit(Uint8List.fromList([1]));
        fake.script([failWith(1, BackendTransferError.other)]);
        await expectLater(future, throwsA(isA<UsbOtherException>()));
      },
    );

    test(
      'submission system-call failure (ENOMEM shape): accepted false, '
      'other on the completion side, never entering the in-flight table',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        fake.failNextSubmissions = 1;
        final future = outEp.submit(Uint8List.fromList([1]));
        // A submission that failed acceptance never enters the fake's
        // in-flight bookkeeping (complements the pending-count assertion
        // in fifo_reorder_test; here we pin the bookkeeping itself).
        await expectLater(future, throwsA(isA<UsbOtherException>()));
        expect(
          fake.submissions,
          isEmpty,
          reason: 'a failed acceptance never enters the in-flight table',
        );
        expect(
          fake.failNextSubmissions,
          0,
          reason: 'the knob is consumed exactly once',
        );
      },
    );
  });

  group(
    'backend-contract synchronous-throw defense (a contract breach is not an acceptance failure)',
    () {
      // A well-formed fake never throws, and the previous group pinned
      // failed acceptance (a legal contract path) — this group injects a
      // "submit throws synchronously" contract breach via
      // throwOnNextSubmission and pins the core's fallback: an `other`
      // simulated completion that takes no FIFO slot (`catch (_)` also
      // swallows Errors — pinned as-is).
      test(
        'IN: the breached future settles as other + takes no slot (not stuck behind the head, not blocking '
        'successors) + the knob is consumed exactly once',
        () async {
          final (fake, _, _, inEp, _) = await _open(_bulkDevice());

          final held = inEp.submit(
            512,
          ); // 1: queue head parked (no script completion)
          fake.throwOnNextSubmission = true;
          final breached = inEp.submit(
            512,
          ); // 2: sync breach throw → other fallback
          await expectLater(breached, throwsA(isA<UsbOtherException>()));
          expect(
            inEp.pending,
            1,
            reason:
                'the breached transfer takes no slot — only the head is in flight',
          );
          expect(
            fake.throwOnNextSubmission,
            isFalse,
            reason: 'the knob is consumed exactly once',
          );

          final next = inEp.submit(512); // 3: next submission after the breach
          fake.script([
            complete(1, data: [10]),
            complete(3, data: [30]),
          ]);
          // 3 is delivered after 1 via the FIFO (legitimate ordering); if 2
          // had occupied a zombie head slot, 3 would never be delivered —
          // this await landing is itself the observable proof that a breach
          // takes no slot.
          expect((await next).data, [30]);
          expect((await held).data, [10]);
        },
      );

      test(
        'OUT: same fallback (the breach surfaces as an Error — catch (_) swallowing Errors is '
        'pinned as-is) + the knob fires once and does not stick to later submissions',
        () async {
          final (fake, _, _, _, outEp) = await _open(_bulkDevice());

          fake.throwOnNextSubmission = true;
          final breached = outEp.submit(Uint8List.fromList([1, 2, 3]));
          await expectLater(breached, throwsA(isA<UsbOtherException>()));
          expect(
            outEp.pending,
            0,
            reason: 'the breached transfer takes no slot',
          );
          expect(
            fake.throwOnNextSubmission,
            isFalse,
            reason: 'the knob is consumed exactly once',
          );

          // The knob is single-shot: the next submission is accepted and
          // delivered normally (a breach does not contaminate later
          // submissions).
          final next = outEp.submit(Uint8List.fromList([4, 5]));
          fake.script([complete(2, actualLength: 2)]);
          expect(await next, 2);
        },
      );
    },
  );

  group('disconnect teardown', () {
    test(
      'in-flight transfers settle as Disconnected + partialData copied out',
      () async {
        final device = _bulkDevice();
        final (fake, _, _, inEp, _) = await _open(device);

        final future = inEp.submit(1024);
        fake.script([
          failWith(1, BackendTransferError.disconnected, partialData: [7, 7]),
        ]);
        await expectLater(
          future,
          throwsA(
            isA<UsbTransferDisconnectedException>().having(
              (e) => e.partialData,
              'partialData',
              [7, 7],
            ),
          ),
        );
      },
    );

    test(
      'new submit after disconnect: classified as Disconnected on the submission side',
      () async {
        final device = _bulkDevice();
        final (fake, _, _, inEp, _) = await _open(device);

        fake.unplug(device);
        await expectLater(
          inEp.submit(512),
          throwsA(isA<UsbTransferDisconnectedException>()),
          reason:
              'a new submit after disconnect never reaches the system and settles as Disconnected on the completion side',
        );
      },
    );
  });

  group('reset / setConfiguration teardown (type separation)', () {
    test(
      'reset with in-flight transfers → Invalidated (asserting it does not surface as Disconnected) + new submits get the same type',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.submit(512);
        await handle.reset();
        await expectLater(
          future,
          throwsA(
            isA<UsbTransferInvalidatedException>().having(
              (e) => e is! UsbTransferDisconnectedException,
              'cause separation',
              isTrue,
            ),
          ),
        );
        // After reset the handle's IO is dead: new submissions terminate
        // with a simulated Invalidated.
        await expectLater(
          inEp.submit(512),
          throwsA(isA<UsbTransferInvalidatedException>()),
        );
      },
    );

    test(
      'setConfiguration precondition violation (already claimed) → Busy; in-flight transfers unaffected',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

        await expectLater(
          handle.setConfiguration(1),
          throwsA(isA<UsbBusyException>()),
        );

        final future = inEp.submit(512);
        await expectLater(
          handle.setConfiguration(0),
          throwsA(isA<UsbBusyException>()),
          reason:
              'still rejected with the claim present — a precondition violation triggers no teardown',
        );
        expect(
          inEp.pending,
          1,
          reason:
              'in-flight transfers are unaffected on the precondition-violation path',
        );
        fake.script([
          complete(1, data: [3]),
        ]);
        expect((await future).data, [3]);
      },
    );
  });

  group('lifecycle teardown (settlement order)', () {
    test(
      'close: in-flight transfers settle as Cancelled → the close future completes after them; submits after the freeze get the same type',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.submit(512);
        final settled = <String>[];
        future.then(
          (_) => settled.add('ok'),
          onError: (Object e) => settled.add('err'),
        );
        await handle.close();
        expect(
          settled,
          ['err'],
          reason:
              'when the close future completes, in-flight transfers have already settled',
        );
        await expectLater(
          future,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        // Frozen from the call site: after close the submit family delivers
        // simulated Cancelled from the completion side.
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
      'release: in-flight transfers are cancelled and awaited first, then the endpoint is dead',
      () async {
        final (_, handle, iface, inEp, _) = await _open(_bulkDevice());

        final future = inEp.submit(512);
        final settled = <String>[];
        future.then(
          (_) => settled.add('ok'),
          onError: (Object e) => settled.add('err'),
        );
        await iface.release();
        expect(settled, ['err']);
        await expectLater(
          future,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        expect(() => inEp.pending, throwsStateError);
        await handle.close();
      },
    );

    test(
      'setAltSetting with transfers in flight → Busy (device-level operation)',
      () async {
        final (fake, _, iface, inEp, _) = await _open(_bulkDevice());

        final future = inEp.submit(512);
        // Endpoint-in-hand (already established by _open's endpoint()) and
        // in-flight transfers are the two combined criteria — on the public
        // API in-flight always implies endpoint-in-hand (submission goes
        // through endpoint()); the message must name the in-flight clause.
        await expectLater(
          iface.setAltSetting(0),
          throwsA(
            isA<UsbBusyException>().having(
              (e) => e.message,
              'message',
              contains('1 in-flight transfer'),
            ),
          ),
        );
        fake.script([
          complete(1, data: [1]),
        ]);
        await future;
      },
    );
  });

  group('submitZlp (endpoint type boundary)', () {
    test(
      'bulk endpoint: zero-length OUT submission, normal completion',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final future = outEp.submitZlp();
        fake.script([complete(1, actualLength: 0)]);
        await future;
      },
    );

    test(
      'queuing semantics: queued after all previously in-flight writes, FIFO last position',
      () async {
        // "Queued after all writes already submitted on this endpoint" —
        // with a held write present, the ZLP's submission order must come
        // after it (the premise for the endpoint FIFO guaranteeing wire
        // order).
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final writeFuture = outEp.submit(Uint8List.fromList(List.filled(8, 1)));
        final zlpFuture = outEp.submitZlp();
        final ids = fake.submissions.map((s) => s.transferId).toList();
        expect(ids, [
          1,
          2,
        ], reason: 'the write goes first, the zero-length OUT last');
        expect(
          fake.submissions.last.length,
          0,
          reason: 'ZLP = zero-length OUT',
        );

        final done = <String>[];
        final w = writeFuture.then((_) => done.add('w'));
        final z = zlpFuture.then((_) => done.add('z'));
        fake.script([
          complete(1, actualLength: 8),
          complete(2, actualLength: 0),
        ]);
        await Future.wait([w, z]);
        expect(done, [
          'w',
          'z',
        ], reason: 'the ZLP completes last (terminator semantics)');
      },
    );

    test(
      'interrupt endpoint: InvalidTransfer settles on the completion side (ZLP is bulk terminator semantics)',
      () async {
        final (_, _, _, _, outEp) = await _open(_interruptDevice());

        await expectLater(
          outEp.submitZlp(),
          throwsA(isA<UsbInvalidTransferException>()),
        );
      },
    );
  });
}
