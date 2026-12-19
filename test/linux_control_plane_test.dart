// Linux control-plane helper host-protocol regression, plus a smoke-level
// check of the real-isolate per-fd shard routing (fd=-1 no-op carrier; the
// full shard state-machine regression lives in test/linux_control_shard_
// test.dart with a fake helper, runnable on all platforms).
//
// Linux-gated: the real helper executor touches libc FFI, and the
// no-device no-op carrier is `ControlClose(fd: -1)` (close(2) → EBADF,
// error ignored → ControlVoidDone). Linux has no FFI-free members the way
// macOS has (detach/attach are real ioctls), so the host-protocol group
// cannot run cross-platform. The owning-side state machine regression
// lives in test/linux_control_backend_test.dart (scripted channel, all
// platforms); the full hardware chain (open/claim/reset/setConfig/
// clearHalt FFI sequences) belongs to hardware-verification runs.
import 'dart:io' show Platform;

import 'package:dusb/src/backend/linux/linux_control_plane.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  if (!Platform.isLinux) {
    return; // See file header: the real helper touches libc FFI.
  }

  group('host protocol (real helper isolate + close(-1) no-op carrier)', () {
    test(
      'request-response round trip: the no-op carrier executes via the helper, the reply always arrives',
      () async {
        final host = LinuxControlHost();
        addTearDown(host.dispose);
        final r = await host.call(const ControlClose(fd: -1));
        expect(r, isA<ControlVoidDone>());
      },
    );

    test(
      'FIFO ordering + sequence reconciliation: 20 concurrent request-replies return sealed in send order',
      () async {
        final host = LinuxControlHost();
        addTearDown(host.dispose);
        final replies = <int>[];
        final futures = [
          for (var i = 0; i < 20; i++)
            host.call(ControlClose(fd: -1 - i)).then((_) => replies.add(i)),
        ];
        await Future.wait(futures);
        expect(replies, [
          for (var i = 0; i < 20; i++) i,
        ], reason: 'replies in request order (serial helper)');
      },
    );

    test(
      'the in-flight count reaching zero extinguishes the helper (natural exit) → a re-touch respawns',
      () async {
        final host = LinuxControlHost();
        addTearDown(host.dispose);
        final pending = host.call(const ControlClose(fd: -1));
        final helper = host
            .bootstrapQueueForTesting
            .helperForTesting!; // grab the member reference while in flight (count > 0)
        await pending;
        // Count reaches zero: the host drops the slot synchronously and
        // enqueues the stop command; the exited proof lands asynchronously.
        expect(
          host.bootstrapQueueForTesting.helperForTesting,
          isNull,
          reason: 'zero count evicts the slot (synchronous)',
        );
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!helper.exitedForTesting) {
          if (DateTime.now().isAfter(deadline)) {
            fail('helper exit did not land within 5s (exited never arrived)');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        // Rebirth: a new request spawns a fresh helper generation — the slot
        // is non-empty inside the in-flight window (new member) and drops
        // again once the count returns to zero.
        final pending2 = host.call(const ControlClose(fd: -2));
        final helper2 = host.bootstrapQueueForTesting.helperForTesting!;
        final r = await pending2;
        expect(r, isA<ControlVoidDone>());
        expect(
          helper2,
          isNot(same(helper)),
          reason: 'respawn = a fresh instance (spawn at ~ms scale)',
        );
        expect(
          host.bootstrapQueueForTesting.helperForTesting,
          isNull,
          reason: 'zero count evicts the slot again',
        );
      },
    );

    test(
      'dispose force teardown: in-flight requests settle as ControlFailed (Unknown) without hanging',
      () async {
        final host = LinuxControlHost();
        final pending = host.call(const ControlClose(fd: -1));
        host.dispose();
        final r = await pending;
        expect(r, isA<ControlFailed>());
        expect((r as ControlFailed).error, isA<UsbUnknownException>());
        // New request after teardown: fails without throwing (channel death
        // is uniformly carried as ControlFailed).
        final after = await host.call(const ControlClose(fd: -1));
        expect(after, isA<ControlFailed>());
      },
    );

    test(
      'notExecuted criterion — queued but never sent is true (fd reaping belongs to the caller)',
      () async {
        // Queued but never sent: dispose runs in the synchronous section
        // right after call (the helper spawn is not yet ready, so the request
        // is still in the outbox) — the helper never sees it (no close
        // happens).
        final host1 = LinuxControlHost();
        final queued = host1.call(const ControlClose(fd: -1));
        host1.dispose();
        final rQueued = await queued;
        expect(rQueued, isA<ControlFailed>());
        expect(
          (rQueued as ControlFailed).notExecuted,
          isTrue,
          reason:
              'queued but never sent — the helper-side close never happens, the fd is reaped by the caller',
        );

        // Note: the "already-sent in-flight → notExecuted: false" half cannot
        // be constructed deterministically here — the no-op carrier executes
        // in microseconds and the in-flight count hits zero between awaits,
        // extinguishing the helper, so dispose can never catch a
        // "sent-but-unanswered" window. That surface is carried structurally
        // by dispose's outbox/pending split (for sent requests the stop
        // command is FIFO-ordered after them, so the helper still executes
        // and closes); asserting on it belongs to hardware runs.
      },
    );

    test(
      'dead channel (new request after teardown) → notExecuted: true',
      () async {
        final host = LinuxControlHost();
        host.dispose();
        final r = await host.call(const ControlClose(fd: -1));
        expect(r, isA<ControlFailed>());
        expect((r as ControlFailed).notExecuted, isTrue);
      },
    );
  });

  // ----- Real-isolate shard-routing smoke (full state-machine regression lives in the fake-helper file) -----
  group('shard-routing smoke (real helper + close(-1) carrier)', () {
    test(
      'fd-carrying calls lazily spawn shards; open/close spawn none',
      () async {
        final host = LinuxControlHost();
        addTearDown(host.dispose);
        // ControlOpen routes to the bootstrap queue (no shard spawn; the
        // fd=-1 open is a no-device carrier whose executor fails at the node
        // open — routing only, not execution: it ends as ControlFailed and
        // the shard table must still be empty).
        await host.call(const ControlOpen(bus: 99, devnum: 99));
        expect(
          host.deviceQueuesForTesting,
          isEmpty,
          reason: 'open goes to bootstrap',
        );
        // close without a shard → bootstrap (the temporary-query path shape).
        await host.call(const ControlClose(fd: -1));
        expect(
          host.deviceQueuesForTesting,
          isEmpty,
          reason: 'close without a shard goes to bootstrap',
        );
      },
    );

    test(
      'fd-carrying members (detach is a real ioctl — the fd=-1 failure face) spawn a shard and evict it at zero count',
      () async {
        final host = LinuxControlHost();
        addTearDown(host.dispose);
        // detach(fd: -1) = USBDEVFS_IOCTL on a bad fd → ControlFailed
        // (routing is unaffected by execution outcome); the shard spawns at
        // the instant of the call.
        final pending = host.call(
          const ControlDetachKernelDriver(fd: -1, interfaceNumber: 0),
        );
        expect(
          host.deviceQueuesForTesting.containsKey(-1),
          isTrue,
          reason: 'fd-keyed lazy spawn',
        );
        await pending;
        // Count back to zero (reply delivered) → synchronous eviction.
        expect(
          host.deviceQueuesForTesting.containsKey(-1),
          isFalse,
          reason: 'zero count evicts from the shard table',
        );
      },
    );
  });
}
