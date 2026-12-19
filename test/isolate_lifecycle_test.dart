// Pure-logic unit tests for the isolate lifecycle manager: the
// reference-counted shutdown-and-respawn state machine. Members are fake
// closures, no platform behavior touched — real-platform shutdown/respawn
// regression lives in test/macos_pump_test.dart, and natural-exit
// verification in the on-device probe batches.
//
// Not platform-gated (a pure Dart state machine, runs on the CI matrix
// of all three OSes — isolate_lifecycle.dart imports no FFI).
import 'package:dusb/src/backend/isolate_lifecycle.dart';
import 'package:test/test.dart';

void main() {
  test('retain 0→1 spawns exactly once; multiple retains share one instance', () {
    var spawns = 0;
    var stops = 0;
    final manager = IsolateLifecycleManager<int>(
      start: () => ++spawns,
      shutdown: (_) => stops++,
    );
    expect(manager.instance, isNull);
    manager.retain();
    manager.retain();
    manager.retain();
    expect(
      spawns,
      1,
      reason:
          'a single instance while the count is > 0 (isomorphic to the nusb single event thread)',
    );
    expect(manager.instance, 1);
    expect(stops, 0);
    expect(manager.countForTesting, 3);
  });

  test(
    'release reaching zero extinguishes; a later retain respawns a fresh instance',
    () {
      var spawns = 0;
      var stopped = <int>[];
      final manager = IsolateLifecycleManager<int>(
        start: () => ++spawns,
        shutdown: stopped.add,
      );
      manager.retain();
      manager.release();
      expect(stopped, [
        1,
      ], reason: 'zero extinguishes (nusb count==0 → runloop.stop)');
      expect(
        manager.instance,
        isNull,
        reason:
            'extinguishing evicts the slot — later touches go through respawn',
      );

      manager.retain();
      expect(
        spawns,
        2,
        reason:
            'respawn = spawn anew (~ms scale, not rekindling the old instance)',
      );
      expect(manager.instance, 2);
      expect(manager.countForTesting, 1);
    },
  );

  test(
    'an ensureActive bare touch spawns; a later retain absorbs it idempotently without a second spawn',
    () {
      var spawns = 0;
      final manager = IsolateLifecycleManager<int>(
        start: () => ++spawns,
        shutdown: (_) {},
      );
      // Bare touch: the defensive ensure on paths that presume a count
      // (the watch queuing window is this shape — spawn first, the count
      // arrives right after).
      expect(manager.ensureActive(), 1);
      manager.retain();
      expect(
        spawns,
        1,
        reason:
            'the bare-spawned instance is absorbed by the first count, no duplicate spawn',
      );
      expect(manager.countForTesting, 1);
    },
  );

  test(
    'a late release at count 0 is a no-op (no negative roll, no double extinguishment)',
    () {
      var stops = 0;
      final manager = IsolateLifecycleManager<int>(
        start: () => 1,
        shutdown: (_) => stops++,
      );
      manager.retain();
      manager.release();
      manager
          .release(); // late/double teardown — the defensive floor beyond the active-table idempotency check
      expect(stops, 1);
      expect(manager.countForTesting, 0);
    },
  );

  test(
    'shutdownNow force-tears-down regardless of the count; retain afterwards respawns usable',
    () {
      var stops = <int>[];
      final manager = IsolateLifecycleManager<int>(
        start: () => 42,
        shutdown: stops.add,
      );
      manager.retain();
      manager.retain();
      manager.shutdownNow();
      expect(stops, [42]);
      expect(manager.instance, isNull);
      expect(
        manager.countForTesting,
        0,
        reason:
            'force teardown clears the count — leftover releases no longer reach extinguishment',
      );

      manager.retain();
      expect(
        manager.instance,
        42,
        reason:
            'the lifecycle is re-entrant after force teardown (the same shape as re-injecting after resetBackend)',
      );
    },
  );

  test(
    'ensureActive after extinguishment = a count-less respawn (the watch queuing-window shape)',
    () {
      var spawns = 0;
      var stops = 0;
      final manager = IsolateLifecycleManager<int>(
        start: () => ++spawns,
        shutdown: (_) => stops++,
      );
      manager.retain();
      manager.release();
      expect(
        manager.ensureActive(),
        2,
        reason: 'a touch after extinguishment respawns',
      );
      manager
          .release(); // no count to decrement — no-op; the instance lives until the next count pair or a forced shutdown
      expect(stops, 1);
      expect(manager.instance, isNotNull);
    },
  );
}
