// Direct unit tests for ControlFlightLedger (the dispose-mutex protocol
// skeleton shared by the macOS/Linux control planes), driven through an
// injectable channel with scripted replies. Covers four groups: swept
// synthetic Cancelled, lateSideEffects swallowing (the defensive path),
// the settled wait face, and invalidation-window open/close ordering with
// a guaranteed close on both branches. Fully in-process, no FFI.
//
// The swept Cancelled message and exception type are pinned to the exact
// literals embedded in both handle implementations, and the window-close
// position is pinned to a single order: close after apply.
import 'dart:async';

import 'package:dusb/src/backend/control_flight.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

// ----- Test vehicle (minimal sealed family; the ledger is generic over Call/Result and needs no platform pieces) -----

sealed class _Call {
  const _Call();
}

final class _Ping extends _Call {
  const _Ping(this.tag);

  final int tag;
}

sealed class _Result {
  const _Result();
}

final class _Ok extends _Result {
  const _Ok(this.tag);

  final int tag;
}

/// Scripted channel: records arrivals and exposes a manual reply face.
final class _Harness {
  /// Calls that arrived so far (asserted in arrival order).
  final List<_Call> calls = [];

  /// Reply completer per call; completing one stands in for the real reply arriving.
  final List<Completer<_Result>> waiters = [];

  Future<_Result> channel(_Call call) {
    calls.add(call);
    final completer = Completer<_Result>();
    waiters.add(completer);
    return completer.future;
  }

  ControlFlightLedger<_Call, _Result> ledger({
    ControlInvalidationWindow? invalidationWindow,
  }) => ControlFlightLedger<_Call, _Result>(
    channel,
    invalidationWindow: invalidationWindow,
  );
}

/// The swept synthetic Cancelled message, pinned verbatim as a zero-drift contract.
final _cancelledMessage =
    'dusb: handle closed — in-flight control-class device-level '
    'operations settle as Cancelled';

Matcher _cancelledMatcher() => isA<UsbTransferCancelledException>().having(
  (e) => e.message,
  'message',
  _cancelledMessage,
);

void main() {
  group('flight ledger: swept synthetic Cancelled (sweep)', () {
    test(
      'cancelScope members in flight settle as synthetic Cancelled (message pinned verbatim)',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        var applied = false;
        final future = ledger.roundTrip<void>(
          const _Ping(1),
          cancelScope: true,
          apply: (_) {
            applied =
                true; // A late real reply only runs lateSideEffects; apply must stay unreachable.
          },
        );
        // No reply yet means the real response is in flight; sweeping synthesizes the outcome synchronously (dispose initiation side).
        ledger.sweepCancelScope();
        await expectLater(future, throwsA(_cancelledMatcher()));
        expect(applied, isFalse);
        expect(h.calls.single, isA<_Ping>());
      },
    );

    test(
      'non-cancelScope members are not swept (natural settlement — reset/claim family)',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        final future = ledger.roundTrip<int>(
          const _Ping(2),
          cancelScope: false,
          apply: (reply) => (reply as _Ok).tag,
        );
        ledger.sweepCancelScope();
        h.waiters.single.complete(const _Ok(2));
        expect(await future, 2);
      },
    );

    test(
      'sweep is idempotent (a second sweep is a no-op — first established wins)',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        final future = ledger.roundTrip<void>(
          const _Ping(3),
          cancelScope: true,
          apply: (_) {},
        );
        ledger.sweepCancelScope();
        ledger
            .sweepCancelScope(); // Idempotent: a repeated sweep must not complete the future twice.
        await expectLater(future, throwsA(_cancelledMatcher()));
      },
    );

    test(
      'late real reply after swept: user face not rewritten, the late reply runs lateSideEffects',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        final lateTags = <int>[];
        final future = ledger.roundTrip<void>(
          const _Ping(4),
          cancelScope: true,
          apply: (_) => fail('apply unreachable after swept'),
          lateSideEffects: (reply) => lateTags.add((reply as _Ok).tag),
        );
        ledger.sweepCancelScope();
        await expectLater(future, throwsA(_cancelledMatcher()));
        h.waiters.single.complete(const _Ok(4)); // The late real reply.
        await ledger.awaitInFlight();
        expect(lateTags, [4]);
      },
    );
  });

  group(
    'flight ledger: lateSideEffects swallow (defensive path first testable)',
    () {
      test(
        'swallow — a late apply throwing causes no zone crash, settled still completes (the dispose wait face never hangs)',
        () async {
          final h = _Harness();
          final ledger = h.ledger();
          var lateRan = false;
          final future = ledger.roundTrip<void>(
            const _Ping(5),
            cancelScope: true,
            apply: (_) => fail('apply unreachable after swept'),
            lateSideEffects: (_) {
              lateRan = true;
              throw StateError(
                'dusb: lateSideEffects threw unexpectedly (test script)',
              );
            },
          );
          ledger.sweepCancelScope();
          await expectLater(future, throwsA(_cancelledMatcher()));
          h.waiters.single.complete(const _Ok(5));
          // Without the swallow, the throw would escape into an unlistened future
          // (a zone-level crash) and the settled wait would hang; the test
          // timeout catches that failure mode.
          await ledger.awaitInFlight();
          expect(lateRan, isTrue);
        },
      );
    },
  );

  group('flight ledger: settled wait face (dispose wait)', () {
    test(
      'empty table answers immediately (dispose wait resolves directly with nothing in flight)',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        await ledger.awaitInFlight();
      },
    );

    test(
      'completes once the real reply arrives; table emptied (later waits answer immediately)',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        final future = ledger.roundTrip<int>(
          const _Ping(6),
          cancelScope: false,
          apply: (reply) => (reply as _Ok).tag,
        );
        var settled = false;
        final waiting = ledger.awaitInFlight().then((_) => settled = true);
        expect(
          settled,
          isFalse,
        ); // Reply not yet arrived: the wait face stays pending.
        h.waiters.single.complete(const _Ok(6));
        expect(await future, 6);
        await waiting;
        expect(settled, isTrue);
        await ledger.awaitInFlight(); // Table now empty: resolves immediately.
      },
    );

    test(
      'channel failure also completes (onError branch covered alike)',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        final future = ledger.roundTrip<void>(
          const _Ping(7),
          cancelScope: false,
          apply: (_) {},
        );
        h.waiters.single.completeError(
          StateError('dusb: channel failure (test script)'),
        );
        await expectLater(future, throwsStateError);
        await ledger.awaitInFlight();
      },
    );

    test(
      'apply throw routes to the user face, settled still completes',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        final future = ledger.roundTrip<void>(
          const _Ping(8),
          cancelScope: false,
          apply: (_) => throw StateError('dusb: apply threw (test script)'),
        );
        h.waiters.single.complete(const _Ok(8));
        await expectLater(future, throwsStateError);
        await ledger.awaitInFlight();
      },
    );

    test(
      'swept + channel failure: user face stays Cancelled (first established wins), settled completes',
      () async {
        final h = _Harness();
        final ledger = h.ledger();
        final future = ledger.roundTrip<void>(
          const _Ping(9),
          cancelScope: true,
          apply: (_) {},
        );
        ledger.sweepCancelScope();
        h.waiters.single.completeError(
          StateError('dusb: channel failure (test script)'),
        );
        await expectLater(future, throwsA(_cancelledMatcher()));
        await ledger.awaitInFlight();
      },
    );
  });

  group(
    'flight ledger: invalidation window open/close ordering and guaranteed close on both branches',
    () {
      test(
        'success branch: the window opens in the synchronous send section and closes after apply',
        () async {
          final h = _Harness();
          final events = <String>[];
          final ledger = h.ledger(
            invalidationWindow: (
              open: () => events.add('open'),
              close: () => events.add('close'),
            ),
          );
          final future = ledger.roundTrip<void>(
            const _Ping(10),
            cancelScope: true,
            invalidating: true,
            apply: (_) => events.add('apply'),
          );
          // The window opens in the synchronous send section (before the channel Future exists), so the busy-gate guard takes effect immediately.
          expect(events, ['open']);
          h.waiters.single.complete(const _Ok(10));
          await future;
          expect(events, ['open', 'apply', 'close']);
        },
      );

      test(
        'failure branch: onError closes the window without fail (close precedes user-face error delivery)',
        () async {
          final h = _Harness();
          final events = <String>[];
          final ledger = h.ledger(
            invalidationWindow: (
              open: () => events.add('open'),
              close: () => events.add('close'),
            ),
          );
          final future = ledger.roundTrip<void>(
            const _Ping(11),
            cancelScope: false,
            invalidating: true,
            apply: (_) => fail('apply unreachable on the failure branch'),
          );
          expect(events, ['open']);
          h.waiters.single.completeError(
            StateError('dusb: channel failure (test script)'),
          );
          await expectLater(future, throwsStateError);
          expect(events, ['open', 'close']);
        },
      );

      test(
        'swept late-apply branch: the window closes without fail after lateSideEffects',
        () async {
          final h = _Harness();
          final events = <String>[];
          final ledger = h.ledger(
            invalidationWindow: (
              open: () => events.add('open'),
              close: () => events.add('close'),
            ),
          );
          final future = ledger.roundTrip<void>(
            const _Ping(12),
            cancelScope: true,
            invalidating: true,
            apply: (_) => fail('apply unreachable after swept'),
            lateSideEffects: (_) => events.add('late'),
          );
          ledger.sweepCancelScope();
          await expectLater(future, throwsA(_cancelledMatcher()));
          h.waiters.single.complete(const _Ok(12));
          await ledger.awaitInFlight();
          expect(events, ['open', 'late', 'close']);
        },
      );

      test('non-invalidating round trips touch zero hooks', () async {
        final h = _Harness();
        final events = <String>[];
        final ledger = h.ledger(
          invalidationWindow: (
            open: () => events.add('open'),
            close: () => events.add('close'),
          ),
        );
        final future = ledger.roundTrip<void>(
          const _Ping(13),
          cancelScope: true,
          apply: (_) {},
        );
        h.waiters.single.complete(const _Ok(13));
        await future;
        expect(events, isEmpty);
      });

      test(
        'default no-op window pair: an invalidating round trip without hooks also zero crashes',
        () async {
          final h = _Harness();
          final ledger = h
              .ledger(); // No invalidationWindow: the default is a no-op pair.
          final future = ledger.roundTrip<int>(
            const _Ping(14),
            cancelScope: false,
            invalidating: true,
            apply: (reply) => (reply as _Ok).tag,
          );
          h.waiters.single.complete(const _Ok(14));
          expect(await future, 14);
          await ledger.awaitInFlight();
        },
      );
    },
  );
}
