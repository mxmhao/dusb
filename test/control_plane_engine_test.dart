// Direct unit tests for the ControlPlaneQueue mechanics through an
// injected ControlHelperFace: zero-drain shutdown and respawn, the
// notExecuted branches, the two channel-dead failure shapes, and _failAll
// on spawn failure. The fake helper answers in-process, so this runs
// without FFI on all platforms; real-helper coverage lives in the
// macos/linux control-plane tests.
//
// The failure-factory assertions pin the channel-dead message literals
// embedded in both adapters (any wording drift goes red).
import 'dart:async';

import 'package:dusb/src/backend/control_plane_engine.dart';
import 'package:test/test.dart';

// ----- Test vehicle (minimal sealed family; the engine is generic over Call/Result and needs no platform pieces) -----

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

/// Failure payload produced by the factory; message + notExecuted are the assertion surface.
final class _Failed extends _Result {
  const _Failed(this.message, {required this.notExecuted});

  final String message;
  final bool notExecuted;
}

/// In-process fake helper with scripted replies (the test form of ControlHelperFace).
final class _FakeFace implements ControlHelperFace<_Call, _Result> {
  _FakeFace(this.onResult, this.debugName);

  final void Function(int seq, _Result result) onResult;
  final String debugName;

  /// Arrivals recorded as (seq, call); with serial consumption the arrival order is the execution order.
  final List<(int, _Call)> sent = [];

  /// Auto-reply with a microtask _Ok by default; false = manual replies via [reply].
  bool autoReply = true;

  /// Make the Nth send throw synchronously (1-based; 0 = never). A throwing
  /// send is not recorded in [sent] — the request was never accepted.
  int throwOnSendCount = 0;
  int _sendCount = 0;

  /// Make the isReady getter itself throw (an unexpected throw in the flush path).
  bool throwInIsReady = false;

  int stopCount = 0;

  final Completer<void> _ready = Completer<void>();

  @override
  Future<void> get ready => _ready.future;

  @override
  bool get isReady {
    if (throwInIsReady) {
      throw StateError(
        'dusb: control-plane helper flush path threw unexpectedly (test script)',
      );
    }
    return _ready.isCompleted;
  }

  void markReady() {
    if (!_ready.isCompleted) _ready.complete();
  }

  void markFailed(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
  }

  @override
  void send(int seq, _Call call) {
    _sendCount++;
    if (throwOnSendCount > 0 && _sendCount == throwOnSendCount) {
      throw StateError('dusb: control-plane helper send failed (test script)');
    }
    sent.add((seq, call));
    if (autoReply) {
      scheduleMicrotask(() => onResult(seq, _Ok((call as _Ping).tag)));
    }
  }

  /// Manual reply, advanced in arrival order when autoReply is false.
  void reply(int seq, [_Result result = const _Ok(-1)]) {
    onResult(seq, result);
  }

  @override
  void stop() => stopCount++;
}

/// Test factory: records the spawn history (in spawn order) and every failure-factory call (both shapes asserted).
final class _Harness {
  final List<_FakeFace> helpers = [];

  /// Fail the next spawn through the ready error channel (the _failAll case).
  bool failNext = false;

  /// Make the next spawn throw synchronously: no helper object and no ready
  /// channel exist at all.
  bool throwNextSpawn = false;

  /// Failure-factory calls as (message, notExecuted) — the assertion surface for both shapes and branches.
  final List<(String, bool)> failures = [];

  _FakeFace spawn(
    void Function(int seq, _Result result) onResult,
    String debugName,
  ) {
    if (throwNextSpawn) {
      throwNextSpawn = false;
      throw StateError(
        'dusb: control-plane helper spawn threw synchronously (test script)',
      );
    }
    final helper = _FakeFace(onResult, debugName);
    helpers.add(helper);
    if (failNext) {
      failNext = false;
      helper.markFailed(
        StateError('dusb: control-plane helper spawn failed (test script)'),
      );
    }
    return helper;
  }

  /// The engine's failure factory: record and return a _Failed.
  _Result failure(String message, {required bool notExecuted}) {
    failures.add((message, notExecuted));
    return _Failed(message, notExecuted: notExecuted);
  }

  /// Mark all existing helpers ready (convenience).
  void readyAll() {
    for (final h in helpers) {
      h.markReady();
    }
  }

  ControlPlaneQueue<_Call, _Result> queue({
    String debugName = 'dusb-engine-test',
    void Function()? onIdle,
  }) {
    return ControlPlaneQueue<_Call, _Result>(
      spawn,
      failure,
      debugName: debugName,
      onIdle: onIdle,
    );
  }
}

void main() {
  late _Harness harness;

  setUp(() {
    harness = _Harness();
  });

  test(
    'zero-drain eviction (onIdle): no trigger while in flight, trigger on both-empty, failure tombstone does not trigger',
    () async {
      var idleCount = 0;
      final queue = harness.queue(onIdle: () => idleCount++);
      final pending = queue.call(const _Ping(1));
      final helper = harness.helpers.single;
      helper.autoReply =
          false; // Manual gate: onIdle must stay silent while a call is in flight.
      helper.markReady();
      await Future<void>.delayed(
        Duration.zero,
      ); // Let the ready callback flush (already sent, in flight).
      expect(
        helper.sent,
        hasLength(1),
        reason: 'sent and on its way (outbox flushed)',
      );
      expect(
        idleCount,
        0,
        reason:
            'in-flight count not at zero — the eviction hook does not trigger',
      );

      helper.reply(helper.sent.single.$1);
      await pending;
      expect(
        idleCount,
        1,
        reason:
            'in-flight/queued both empty — zero drain triggers the eviction hook synchronously',
      );
    },
  );

  test(
    'zero-drain shutdown and respawn: stop lands + a new-generation helper; FIFO send order preserved',
    () async {
      final queue = harness.queue();
      final p1 = queue.call(const _Ping(1));
      final h1 = harness.helpers.single;
      h1.markReady();
      await p1;
      expect(h1.stopCount, 1, reason: 'zero-drain shutdown — stop sent');
      expect(queue.helper, isNull, reason: 'shutdown evicts from the slot');

      // The next touch respawns: a new-generation helper, and the outbox flushes in call order.
      final pending = [
        queue.call(const _Ping(2)),
        queue.call(const _Ping(3)),
        queue.call(const _Ping(4)),
      ];
      final h2 = harness.helpers.last;
      expect(h2, isNot(same(h1)), reason: 'respawn = a new-generation member');
      expect(
        h2.debugName,
        'dusb-engine-test',
        reason: 'debugName passes from the queue through to the spawner',
      );
      h2.markReady();
      await Future.wait(pending);
      expect(
        h2.sent.map((e) => (e.$2 as _Ping).tag),
        [2, 3, 4],
        reason:
            'the outbox flushes in call order (call order = send order = helper FIFO order)',
      );
      expect(h2.stopCount, 1, reason: 'zero-drain shutdown again');
      expect(
        (await pending[1] as _Ok).tag,
        3,
        reason: 'seq reconciliation — each reply lands on its own request',
      );
    },
  );

  test('notExecuted branches: queued-never-sent true / sent-in-flight false', () async {
    // Branch one: queued and never sent (before the handshake) — the helper never saw the request.
    final queuedQueue = harness.queue();
    final queued = queuedQueue.call(const _Ping(1));
    expect(
      harness.helpers.single.isReady,
      isFalse,
      reason: 'precondition: not ready → the request sits in the outbox',
    );
    queuedQueue.dispose();
    final rQueued = await queued;
    expect(rQueued, isA<_Failed>());
    expect(
      (rQueued as _Failed).notExecuted,
      isTrue,
      reason: 'queued and never sent — the caller reaps the yielded resources',
    );
    expect(
      rQueued.message,
      'dusb: control-plane helper torn down (resetBackend); queued requests never sent',
      reason:
          'dispose queued-branch message (pinned verbatim, zero behavior change)',
    );

    // Branch two: sent and in flight — the stop command is FIFO-behind it, so the helper still executes it.
    final inflightQueue = harness.queue();
    final inflight = inflightQueue.call(const _Ping(2));
    final helper = harness.helpers.last;
    helper.autoReply = false;
    helper.markReady();
    await Future<void>.delayed(
      Duration.zero,
    ); // Let the ready callback flush (already sent, in flight).
    inflightQueue.dispose();
    final rInflight = await inflight;
    expect(rInflight, isA<_Failed>());
    expect(
      (rInflight as _Failed).notExecuted,
      isFalse,
      reason:
          'sent and in flight — the helper FIFO still executes it before stop, so the caller must not double-release',
    );
    expect(
      rInflight.message,
      'dusb: control-plane helper torn down (resetBackend)',
      reason:
          'dispose in-flight-branch message (pinned verbatim, zero behavior change)',
    );
    expect(
      helper.stopCount,
      1,
      reason: 'forced-teardown shutdown — stop enqueued at the tail',
    );
  });

  test(
    'failure factory, two shapes: the channel-dead message for new requests after teardown / after spawn failure',
    () async {
      // Shape one: a new request after dispose.
      final disposedQueue = harness.queue();
      disposedQueue.dispose();
      final rDisposed = await disposedQueue.call(const _Ping(1));
      expect(rDisposed, isA<_Failed>());
      expect(
        (rDisposed as _Failed).message,
        'dusb: control-plane helper torn down (resetBackend path); the request cannot be sent',
        reason:
            '_channelDeadFailure teardown-shape message (pinned verbatim, zero behavior change)',
      );
      expect((rDisposed).notExecuted, isTrue);

      // Shape two: a new request after a spawn failure (while the failure tombstone stays).
      harness.failNext = true;
      final failedQueue = harness.queue();
      await failedQueue.call(
        const _Ping(2),
      ); // Triggers _failAll (covered by the next test).
      final rFailed = await failedQueue.call(const _Ping(3));
      expect(rFailed, isA<_Failed>());
      expect(
        (rFailed as _Failed).message,
        'dusb: control-plane helper spawn failed; the request cannot be sent (resource-exhaustion disaster face)',
        reason:
            '_channelDeadFailure failure-shape message (pinned verbatim, zero behavior change)',
      );
      expect(rFailed.notExecuted, isTrue);

      // The failure factory is the only construction path: every failure in this group goes through it (call-ledger cross-check).
      expect(
        harness.failures,
        contains(
          predicate<(String, bool)>(
            (f) => f.$2 && f.$1.contains('cannot be sent'),
            'notExecuted: true carried through the factory',
          ),
        ),
      );
    },
  );

  test(
    'spawn failure _failAll: queued + in-flight all settled, shutdown fallback, tombstone does not evict',
    () async {
      var idleCount = 0;
      final queue = harness.queue(onIdle: () => idleCount++);
      harness.failNext = true;
      final pending = [
        queue.call(
          const _Ping(1),
        ), // Queued leg (ready failed, so the flush never happens).
        queue.call(const _Ping(2)),
      ];
      final helper = harness.helpers.single;
      // Note: the fake's synchronous markFailed flips isReady immediately, so
      // the outbox flushes into the fake before the _failAll microtask (a real
      // helper's spawn failure arrives asynchronously, without this overlap
      // window). We assert only that everything fails; sent is not asserted.
      final results = await Future.wait(pending);
      for (final r in results) {
        expect(r, isA<_Failed>());
        expect(
          (r as _Failed).notExecuted,
          isTrue,
          reason: 'helper never alive → never executed',
        );
        expect(
          r.message,
          'dusb: control-plane helper spawn failed: Bad state: dusb: control-plane helper spawn failed (test script)',
          reason:
              '_failAll message (error inlined — pinned verbatim, zero behavior change)',
        );
      }
      expect(
        helper.stopCount,
        1,
        reason:
            'shutdownNow fallback shutdown (counts not rolled back one by one)',
      );
      expect(
        idleCount,
        0,
        reason:
            'the failure tombstone does not evict (onIdle guards on !failed)',
      );
      expect(
        queue.helper,
        isNull,
        reason: 'forced teardown evicts from the slot',
      );
    },
  );

  // ----- Hardening: synchronous throws on the forward path, then-chain fallbacks, completion-count gating -----

  test(
    'synchronously throwing spawner: the failure is carried as payload, the queue is not wedged, later call() short-circuits',
    () async {
      harness.throwNextSpawn = true;
      final queue = harness.queue();
      // Old-code red face: the StateError escaped call() synchronously, wedging
      // the spawn count with no instance and leaving _failed unset, so every
      // later call() took the same throwing path.
      final r1 = await queue.call(const _Ping(1));
      expect(r1, isA<_Failed>());
      expect(
        (r1 as _Failed).notExecuted,
        isTrue,
        reason:
            'helper never alive → never executed (the caller reaps the yielded resources)',
      );
      expect(
        r1.message,
        'dusb: control-plane helper spawn failed: Bad state: dusb: control-plane helper spawn threw synchronously (test script)',
        reason: 'the same _failAll carrier (error inlined)',
      );
      expect(
        harness.helpers,
        isEmpty,
        reason: 'spawner throws synchronously → no helper object',
      );
      // Later touches short-circuit as channel-dead (no rethrow path, no respawn).
      final r2 = await queue.call(const _Ping(2));
      expect(r2, isA<_Failed>());
      expect(
        (r2 as _Failed).message,
        'dusb: control-plane helper spawn failed; the request cannot be sent (resource-exhaustion disaster face)',
        reason:
            'later touches while the failure tombstone stays (pinned verbatim, zero behavior change — same shape as async spawn failure)',
      );
      expect(r2.notExecuted, isTrue);
    },
  );

  test('send throws synchronously (ready-flush drain section): the unsent remainder settles with notExecuted:true,'
      ' the sent one unaffected, the helper stays alive', () async {
    final queue = harness.queue();
    final p1 = queue.call(const _Ping(1));
    final helper = harness.helpers.single;
    helper.autoReply = false;
    helper.throwOnSendCount =
        2; // The 2nd send in the flush throws (the 1st is already accepted and in flight).
    final p2 = queue.call(const _Ping(2));
    expect(
      helper.sent,
      isEmpty,
      reason: 'precondition: not ready → both requests in the outbox',
    );
    helper
        .markReady(); // ready.then flush: send#1 accepted, send#2 throws synchronously.
    final r2 = await p2;
    expect(r2, isA<_Failed>());
    expect(
      (r2 as _Failed).notExecuted,
      isTrue,
      reason:
          'dequeued but never sent → not executed (dispose mislabeling it false is the positive pin for the native-leak face)',
    );
    expect(
      r2.message,
      'dusb: control-plane helper send failed: Bad state: dusb: control-plane helper send failed (test script)',
      reason: 'forward-failure carrier (error inlined)',
    );
    // shutdownNow is forbidden here: p1's reply channel must stay alive (shutting it down would hang whoever still awaits the reply).
    expect(
      helper.sent,
      hasLength(1),
      reason:
          'send#1 sent and in flight (the acceptance surface is unaffected)',
    );
    expect(
      queue.helper,
      isNotNull,
      reason:
          'the helper stays alive — the in-flight count drains to zero naturally and shuts down',
    );
    expect(
      helper.stopCount,
      0,
      reason: 'not drained means no shutdown (shutdownNow forbidden)',
    );
    helper.reply(
      helper.sent.single.$1,
      _Ok(1),
    ); // The already-sent entry replies as usual.
    expect(
      (await p1 as _Ok).tag,
      1,
      reason: 'the sent entry completes normally (business as usual)',
    );
    expect(
      helper.stopCount,
      1,
      reason: 'a true zero drain shuts down naturally (exactly once)',
    );
    expect(queue.helper, isNull, reason: 'zero drain evicts from the slot');
    // End state: later call()s short-circuit (spawn/forward failure is final; no auto-retry).
    final r3 = await queue.call(const _Ping(3));
    expect(
      (r3 as _Failed).message,
      'dusb: control-plane helper spawn failed; the request cannot be sent (resource-exhaustion disaster face)',
      reason:
          '_failed tombstone short-circuit (pinned verbatim, zero behavior change — same shape as the spawn-failure tombstone)',
    );
  });

  test(
    'duplicate reply seq on a live generation: the count is not double-decremented — no premature shutdown while in flight',
    () async {
      final queue = harness.queue();
      final p1 = queue.call(const _Ping(1));
      final helper = harness.helpers.single;
      helper.autoReply = false;
      helper.markReady();
      await Future<void>.delayed(Duration.zero);
      final p2 = queue.call(
        const _Ping(2),
      ); // Already ready: flushed and sent synchronously.
      final seq1 = helper.sent[0].$1;
      final seq2 = helper.sent[1].$1;
      helper.reply(seq1, _Ok(1));
      helper.reply(
        seq1,
        _Ok(1),
      ); // Duplicate completion for the same seq (missing reconciliation).
      // Old-code red face: a null completer still released, double-decrementing
      // to zero and shutting down early (stop plus slot eviction killed p2's
      // reply channel, hanging the in-flight request).
      expect(
        queue.helper,
        isNotNull,
        reason: 'no premature shutdown/eviction while p2 is in flight',
      );
      expect(
        helper.stopCount,
        0,
        reason:
            'the count is not double-decremented — no shutdown before the true zero',
      );
      helper.reply(seq2, _Ok(2));
      expect((await p1 as _Ok).tag, 1);
      expect(
        (await p2 as _Ok).tag,
        2,
        reason:
            'the in-flight entry completes as usual (the positive pin for the hang face)',
      );
      expect(
        helper.stopCount,
        1,
        reason: 'true zero-drain shutdown (exactly once)',
      );
      expect(queue.helper, isNull);
    },
  );

  test(
    'late duplicate reply seq on a dead generation: onIdle does not misfire',
    () async {
      var idleCount = 0;
      final queue = harness.queue(onIdle: () => idleCount++);
      final p1 = queue.call(const _Ping(1));
      final helper = harness.helpers.single;
      helper.autoReply = false;
      helper.markReady();
      await Future<void>.delayed(Duration.zero);
      final seq1 = helper.sent.single.$1;
      helper.reply(seq1); // Normal drain: shutdown + eviction (exactly once).
      await p1;
      expect(idleCount, 1);
      helper.reply(
        seq1,
      ); // Late duplicate for a dead generation — old-code red face: a second onIdle (a phantom eviction event).
      expect(
        idleCount,
        1,
        reason:
            'a missing reconciliation stays entirely silent — onIdle does not misfire',
      );
      expect(helper.stopCount, 1, reason: 'no second shutdown');
    },
  );

  test(
    'late ready-error after dispose: _failAll is idempotent, no re-entry',
    () async {
      final queue = harness.queue();
      final p1 = queue.call(const _Ping(1));
      final helper =
          harness.helpers.single; // Not ready yet (the late-error window).
      queue.dispose();
      final r1 = await p1;
      expect(
        (r1 as _Failed).notExecuted,
        isTrue,
        reason: 'queued and never sent (existing pinned face)',
      );
      final failuresBefore = harness.failures.length;
      helper.markFailed(StateError('late ready-error (test script)'));
      await Future<void>.delayed(
        Duration.zero,
      ); // Let the ready.then onError microtask land.
      expect(
        harness.failures.length,
        failuresBefore,
        reason:
            'idempotent guard — re-entry produces no new failure carriers (a hygiene pin, externally harmless for the old code;'
            ' a second shutdownNow would extinguish the kept-alive helper)',
      );
      expect(helper.stopCount, 1, reason: 'no second forced teardown');
      final r2 = await queue.call(const _Ping(2));
      expect(
        (r2 as _Failed).message,
        'dusb: control-plane helper torn down (resetBackend path); the request cannot be sent',
        reason:
            'the torn-down state is retained (re-entry must not rewrite the channel-dead shape)',
      );
    },
  );

  test(
    'the ready-flush path itself throws unexpectedly: the then-chain fallback lands in the failure carrier',
    () async {
      final queue = harness.queue();
      final p1 = queue.call(const _Ping(1));
      final helper = harness.helpers.single;
      // An unexpected throw in the flush path outside send (a send throw is already contained): reading isReady throws.
      helper.throwInIsReady = true;
      helper.markReady();
      // Old-code red face: the Future returned by then was dropped, producing an unhandled async error (and a hung request).
      final r1 = await p1;
      expect(r1, isA<_Failed>());
      expect(
        (r1 as _Failed).notExecuted,
        isTrue,
        reason: 'never reached the helper → not executed',
      );
      expect(
        r1.message,
        'dusb: control-plane helper spawn failed: Bad state: dusb: control-plane helper flush path threw unexpectedly (test script)',
        reason:
            'the then-chain fallback lands in the carrier via _failAll (error inlined)',
      );
    },
  );
}
