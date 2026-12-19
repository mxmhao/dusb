// Control-plane shard state-machine CI regression (spawn injection seam:
// an in-process fake helper, zero FFI, runnable on all platforms). The
// real-isolate smoke test lives in test/linux_control_plane_test.dart
// (Linux-gated); quantitative hardware concurrency A/B belongs to
// hardware-verification records.
//
// Fake-helper reply semantics: with autoReply (the default) each call is
// answered with ControlVoidDone in a microtask (count release drives
// eviction / extinguishing); manual-gate cases flip it to false and
// advance replies in order via reply — the arrival record (sent) is the
// FIFO assertion surface.
import 'dart:async';

import 'package:dusb/src/backend/control_plane_engine.dart';
import 'package:dusb/src/backend/linux/linux_control_plane.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

/// In-process fake helper with scripted replies — the test shape of the
/// engine's `ControlHelperFace` seam.
final class _FakeHelper
    implements ControlHelperFace<LinuxControlCall, LinuxControlResult> {
  _FakeHelper(this.onResult, this.debugName);

  /// Result callback (carried by the spawner parameter, outside the face
  /// contract — used for instant replies).
  final LinuxControlResultHandler onResult;

  /// Queue diagnostic name (carried by the spawner parameter, outside the
  /// face contract — for test disambiguation).
  final String debugName;

  /// Arrival record of (seq, call) pairs — the FIFO assertion surface
  /// (serial consumption: arrival order is execution order).
  final List<(int, LinuxControlCall)> sent = [];

  /// Default: answer with ControlVoidDone in a microtask; false = manual
  /// answering via [reply].
  bool autoReply = true;

  int stopCount = 0;

  final Completer<void> _ready = Completer<void>();

  @override
  Future<void> get ready => _ready.future;

  @override
  bool get isReady => _ready.isCompleted;

  void markReady() {
    if (!_ready.isCompleted) _ready.complete();
  }

  void markFailed(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
  }

  @override
  void send(int seq, LinuxControlCall call) {
    sent.add((seq, call));
    if (autoReply) {
      scheduleMicrotask(() => onResult(seq, const ControlVoidDone()));
    }
  }

  /// Manual reply (advance in arrival order when autoReply is false).
  void reply(int seq, [LinuxControlResult result = const ControlVoidDone()]) {
    onResult(seq, result);
  }

  @override
  void stop() => stopCount++;
}

/// Test factory: records the spawn history (list order = spawn order;
/// debugName disambiguates queues).
final class _Harness {
  final List<_FakeHelper> helpers = [];

  /// Make the next spawn fail immediately (tombstone case).
  bool failNext = false;

  ControlHelperFace<LinuxControlCall, LinuxControlResult> spawn(
    LinuxControlResultHandler onResult,
    String debugName,
  ) {
    final helper = _FakeHelper(onResult, debugName);
    helpers.add(helper);
    if (failNext) {
      failNext = false;
      helper.markFailed(
        StateError('dusb: control-plane helper spawn failed (test script)'),
      );
    }
    return helper;
  }

  /// Mark all currently existing helpers ready (convenience; helpers
  /// spawned afterwards are readied by the test itself).
  void readyAll() {
    for (final h in helpers) {
      h.markReady();
    }
  }
}

void main() {
  late _Harness harness;
  late LinuxControlHost host;

  setUp(() {
    harness = _Harness();
    host = LinuxControlHost(spawnerForTesting: harness.spawn);
  });

  tearDown(() {
    host.dispose();
  });

  ControlClaim claim(int fd, int iface) =>
      ControlClaim(fd: fd, interfaceNumber: iface, detachKernelDriver: false);

  test(
    'routing: open always bootstrap, fd members lazily spawn shards, distinct fds get distinct shards',
    () async {
      final open = host.call(const ControlOpen(bus: 1, devnum: 2));
      expect(
        host.deviceQueuesForTesting,
        isEmpty,
        reason: 'open spawns no shard',
      );
      final bootstrapHelper = harness.helpers.single;
      expect(bootstrapHelper.debugName, 'dusb-linux-control');
      bootstrapHelper.markReady();
      await open;

      final c7 = host.call(claim(7, 0));
      final c8 = host.call(claim(8, 0));
      expect(host.deviceQueuesForTesting.keys, {
        7,
        8,
      }, reason: 'fd-keyed lazy spawn');
      final h7 = harness.helpers[1];
      final h8 = harness.helpers[2];
      expect(h7.debugName, 'dusb-linux-control-fd7');
      expect(h8.debugName, 'dusb-linux-control-fd8');
      h7.markReady();
      h8.markReady();
      await Future.wait([c7, c8]);
    },
  );

  test(
    'in-shard FIFO: three calls on one fd reach that shard helper in call order',
    () async {
      final pending = [
        host.call(claim(7, 0)),
        host.call(claim(7, 1)),
        host.call(claim(7, 2)),
      ];
      final h7 = harness.helpers.single;
      h7.autoReply =
          false; // manual gate — arrival order is the assertion surface
      h7.markReady();
      await Future<void>.delayed(Duration.zero); // flush the ready callbacks
      expect(h7.sent.map((e) => (e.$2 as ControlClaim).interfaceNumber), [
        0,
        1,
        2,
      ], reason: 'in-shard FIFO (call order = arrival order)');
      for (final (seq, _) in List.of(h7.sent)) {
        h7.reply(seq);
      }
      await Future.wait(pending);
    },
  );

  test(
    'zero-count eviction + respawn on re-touch (a fresh helper generation) + the extinguishing stop lands',
    () async {
      final c = host.call(claim(7, 0));
      final h1 = harness.helpers.single;
      h1.markReady();
      await c;
      expect(
        host.deviceQueuesForTesting.containsKey(7),
        isFalse,
        reason: 'zero count synchronously evicts from the shard table',
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        h1.stopCount,
        1,
        reason: 'zero count extinguishes — stop already sent',
      );

      // Re-touch: the shard for the same fd is rebuilt with a fresh helper
      // generation.
      final c2 = host.call(claim(7, 1));
      expect(host.deviceQueuesForTesting.containsKey(7), isTrue);
      final h2 = harness.helpers.last;
      expect(h2, isNot(same(h1)), reason: 'respawn = a new-generation member');
      h2.markReady();
      await c2;
      expect(host.deviceQueuesForTesting.containsKey(7), isFalse);
    },
  );

  test(
    'close conditional routing: with a shard it goes to the shard (same FIFO queue), without one to bootstrap',
    () async {
      // With a shard: claim in flight (manual gate) + close on the same fd
      // → both queue on the same shard in order.
      final claimPending = host.call(claim(7, 0));
      final closePending = host.call(const ControlClose(fd: 7));
      final h7 = harness.helpers.single;
      h7.autoReply = false;
      h7.markReady();
      await Future<void>.delayed(Duration.zero);
      expect(h7.sent.map((e) => e.$2), everyElement(isA<LinuxControlCall>()));
      expect(h7.sent[0].$2, isA<ControlClaim>());
      expect(
        h7.sent[1].$2,
        isA<ControlClose>(),
        reason: 'close enters the shard queue (claim in flight)',
      );
      for (final (seq, _) in List.of(h7.sent)) {
        h7.reply(seq);
      }
      await Future.wait([claimPending, closePending]);
      expect(
        host.deviceQueuesForTesting.containsKey(7),
        isFalse,
        reason: 'zero count evicts after close',
      );

      // Without a shard: close → bootstrap (the temporary-query path shape —
      // zero shard spawn).
      final close2 = host.call(const ControlClose(fd: 9));
      expect(
        host.deviceQueuesForTesting,
        isEmpty,
        reason: 'close spawns no shard',
      );
      final bootstrapHelper = harness.helpers.last;
      expect(bootstrapHelper.debugName, 'dusb-linux-control');
      bootstrapHelper.markReady();
      await close2;
    },
  );

  test(
    'spawn-failure tombstone: the shard stays resident without eviction, later requests fail as notExecuted',
    () async {
      harness.failNext = true;
      final pending = host.call(claim(7, 0));
      final r = await pending;
      expect(r, isA<ControlFailed>());
      expect((r as ControlFailed).notExecuted, isTrue);
      expect(
        host.deviceQueuesForTesting.containsKey(7),
        isTrue,
        reason:
            'the tombstone stays resident (onIdle guards on !failed — no automatic retry on failure)',
      );
      // Later requests on the same fd: channel death uniformly fails as
      // notExecuted.
      final r2 = await host.call(claim(7, 1));
      expect(r2, isA<ControlFailed>());
      expect((r2 as ControlFailed).notExecuted, isTrue);
    },
  );

  test(
    'dispose whole-table force teardown: shard and bootstrap in-flight transfers all settle without hanging',
    () async {
      final cOpen = host.call(const ControlOpen(bus: 1, devnum: 2));
      final c7 = host.call(claim(7, 0));
      host.dispose();
      final results = await Future.wait([cOpen, c7]);
      for (final r in results) {
        expect(r, isA<ControlFailed>());
        expect((r as ControlFailed).error, isA<UsbUnknownException>());
      }
      // New request after teardown: dead channel → notExecuted.
      final after = await host.call(claim(7, 2));
      expect((after as ControlFailed).notExecuted, isTrue);
    },
  );
}
