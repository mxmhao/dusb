// macOS event pump lifecycle regressions: lazy spawn / ready handshake /
// residency, the resetBackend teardown path (including re-spawn after
// teardown), and reference-counted shutdown plus respawn (drain-to-zero
// shutdown, the exited final signal, mid-spawn shutdown with the
// follow-up stop, and queued-watch cleanup).
//
// macOS only (IOKit / CoreFoundation bindings; the CI matrix skips the
// whole group on other platforms without touching dylib symbols).
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/macos/iokit_c.dart';
import 'package:dusb/src/backend/macos/macos_backend.dart';
import 'package:dusb/src/backend/macos/macos_pump.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

/// Creates a test CFRunLoopSource that never fires (all-zero context:
/// perform is null too — a source that is never signaled never fires its
/// callout, and CF does not validate this at creation). Deliberately
/// creates no NativeCallable in the owning isolate: one that exists would
/// keep the process from exiting naturally, polluting process-level
/// "exited after shutdown" assertions. The +1 reference belongs to the
/// test and is released via cfRelease at the end; attach/detach is
/// reached through the real CFRunLoop AddSource/RemoveSource paths.
int _makeTestSource() {
  final context = calloc<CFRunLoopSourceContext>();
  try {
    final source = cfRunLoopSourceCreate(nullptr, 0, context);
    expect(
      source,
      isNot(nullptr),
      reason: 'CFRunLoopSourceCreate (all-zero context)',
    );
    return source.address;
  } finally {
    calloc.free(context);
  }
}

/// Polls until shutdown lands (the exited message is the final proof that
/// the pump isolate finished).
Future<void> _waitForExit(MacOsEventPump pump) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!pump.exitedForTesting) {
    if (DateTime.now().isAfter(deadline)) {
      fail('pump exit did not land within 5s (exited never arrived)');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  if (!Platform.isMacOS) return; // CI matrix: Linux / Windows have no IOKit

  setUp(resetBackend);
  tearDown(resetBackend);

  test(
    'source attached and ready → detach to zero → pump extinguished (exited as final proof) → re-attach respawns',
    () async {
      final backend = createMacOsBackend() as MacOsBackend;
      final src = _makeTestSource();
      try {
        backend.addEventSource(src);
        final pump1 = backend.ensureEventPumpForTesting();
        await pump1.ready.timeout(const Duration(seconds: 5));
        expect(backend.pumpForTesting, same(pump1));

        backend.removeEventSource(
          src,
        ); // count to zero — shutdown (host drops the slot synchronously)
        expect(
          backend.pumpForTesting,
          isNull,
          reason:
              'extinguishing evicts the slot (isomorphic to nusb runloop.take)',
        );
        await _waitForExit(pump1); // run loop exit + CF cleanup land

        backend.addEventSource(src); // respawn = a fresh new-generation spawn
        final pump2 = backend.ensureEventPumpForTesting();
        expect(
          pump2,
          isNot(same(pump1)),
          reason: 'respawn = a fresh instance (spawn at ~ms scale)',
        );
        await pump2.ready.timeout(const Duration(seconds: 5));
        expect(
          pump2.ioCallbackAddress,
          isNonZero,
          reason: 'new-generation callback address available',
        );

        backend.removeEventSource(src);
        await _waitForExit(pump2);
      } finally {
        cfRelease(Pointer<Void>.fromAddress(src));
        backend.dispose();
      }
    },
  );

  test(
    'drain to zero while spawning (pre-ready window) → follow-up stop, exited → respawn usable',
    () async {
      final backend = createMacOsBackend() as MacOsBackend;
      final src = _makeTestSource();
      try {
        backend.addEventSource(
          src,
        ); // spawn initiated, not waiting for readiness
        final pump1 = backend.ensureEventPumpForTesting();
        expect(pump1.isReady, isFalse);

        backend.removeEventSource(
          src,
        ); // drain before readiness — shutdown intent pends
        expect(
          backend.pumpForTesting,
          isNull,
          reason:
              'slot eviction first (the follow-up stop lands asynchronously)',
        );
        // Follow-up stop path (_PumpReady arrives -> Signal fallback + Stop)
        // -> pump exits. This assertion is the final proof that a mid-spawn
        // shutdown leaves no orphan isolate.
        await _waitForExit(pump1);

        backend.addEventSource(src); // respawn
        final pump2 = backend.ensureEventPumpForTesting();
        expect(pump2, isNot(same(pump1)));
        await pump2.ready.timeout(const Duration(seconds: 5));
        backend.removeEventSource(src);
        await _waitForExit(pump2);
      } finally {
        cfRelease(Pointer<Void>.fromAddress(src));
        backend.dispose();
      }
    },
  );

  test(
    'extinguished while spawning → the queued watch settles as a registration failure',
    () async {
      final backend = createMacOsBackend() as MacOsBackend;
      final src = _makeTestSource();
      final failures = <Object>[];
      try {
        backend.addEventSource(src); // pump spawning
        backend.watchDevices(
          onEvent: (event) {
            if (event is BackendWatchFailed) failures.add(event.error);
          },
        ); // pump not ready yet -> registration queues (_watchQueue)
        backend.removeEventSource(
          src,
        ); // drain-to-zero shutdown -> queued registration fails
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          failures,
          hasLength(1),
          reason:
              'extinguishment cleanup delivers the registration failure (stream-error carrier)',
        );
      } finally {
        cfRelease(Pointer<Void>.fromAddress(src));
        backend.dispose();
      }
    },
  );

  test(
    'pump spawn → ready (run loop + completion callback address) → stop teardown → second spawn',
    () async {
      final backend1 = createMacOsBackend() as MacOsBackend;
      final pump1 = backend1.ensureEventPumpForTesting();
      await pump1.ready.timeout(const Duration(seconds: 5));
      expect(pump1.isReady, isTrue);
      expect(
        pump1.ioCallbackAddress,
        isNonZero,
        reason:
            'completion callback function-pointer address ready (isolateLocal lives with the pump)',
      );

      backend1
          .dispose(); // the resetBackend teardown path (CFRunLoopStop + port close)
      // Teardown landing window: the pump isolate's blocking CFRunLoopRun
      // returns and the isolate exits.
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Second spawn: teardown leaves no global residue (new pump = new
      // isolate + new run loop).
      final backend2 = createMacOsBackend() as MacOsBackend;
      final pump2 = backend2.ensureEventPumpForTesting();
      await pump2.ready.timeout(const Duration(seconds: 5));
      expect(pump2.ioCallbackAddress, isNonZero);
      backend2.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    },
  );

  test(
    'listener completion delivery — the FFI-triggered trampoline → onCompletion arrives; late delivery after stop is swallowed; exit closes it',
    () async {
      final delivered = <(int, int, int)>[];
      final pump = MacOsEventPump.spawn(
        (transferId, kr, bytes) => delivered.add((transferId, kr, bytes)),
        (_) {}, // hotplug probe relay — not exercised here
      );
      try {
        await pump.ready.timeout(const Duration(seconds: 5));
        expect(
          pump.ioCallbackAddress,
          isNonZero,
          reason: 'the listener address is available right after construction',
        );

        // Trigger the listener trampoline directly from the owning isolate
        // (the listener is callable from any thread — the testability
        // payoff of the migrated form: the same call through an
        // isolateLocal form would be a foreign-thread call and abort the
        // process, so this very test is evidence the migration took
        // effect). Delivery is asynchronous via the event loop.
        final invoke =
            Pointer<NativeFunction<IoAsyncCallback1Native>>.fromAddress(
              pump.ioCallbackAddress!,
            ).asFunction<void Function(Pointer<Void>, int, Pointer<Void>)>();
        invoke(nullptr, 5, nullptr);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          delivered,
          hasLength(1),
          reason:
              'the completion is delivered straight to the owning event loop via the listener',
        );
        expect(delivered.single, (0, 5, 0));

        // After stop, a late delivery is swallowed by the _stopped guard
        // (late callbacks are silently dropped). The second invoke is
        // issued in the same synchronous section as stop() — the callable
        // is not closed yet (close hangs off exited-message handling), so
        // the message is merely dropped once _stopped is set; no UB.
        pump.stop();
        invoke(nullptr, 6, nullptr);
        await _waitForExit(pump);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          delivered,
          hasLength(1),
          reason: '_stopped swallows late deliveries (no second delivery)',
        );
        expect(
          pump.ioListenerClosedForTesting,
          isTrue,
          reason:
              'the listener closes on the pump exit message (trampoline lifetime = one pump generation)',
        );
      } finally {
        pump.stop();
      }
    },
  );

  test(
    'resetBackend: inject the real backend → pump spawn → teardown → re-inject the fake, usable',
    () async {
      debugBackend = createMacOsBackend();
      await listDevices(); // lazy start (enumeration path — pump not spawned)
      final macBackend = ensureBackend() as MacOsBackend;
      final pump = macBackend.ensureEventPumpForTesting();
      await pump.ready.timeout(const Duration(seconds: 5));

      resetBackend(); // tear down the already-spawned pump
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Back to a virgin state: after re-injecting the fake, the public
      // surface works as usual.
      debugBackend = FakeUsbBackend(devices: [demoAnchor()]);
      final devices = await listDevices();
      expect(devices, hasLength(1));
      expect(devices.single.vendorId, 0x0951);
    },
  );
}
