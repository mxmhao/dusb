// Windows hotplug backend pure-logic regression: the diff-on-notification
// scan state machine (trigger coalescing, baseline, arrive/leave diff,
// probe-failure caching policy, idempotent stop).
//
// The unit under test is driven through dependency seams (listPaths /
// probe / idFor all faked, zero CM calls), so this file runs on every
// platform (win32_c is lazily bound, same as windows_pure_test). Real
// registration smoke lives in windows_backend_smoke_test (Windows only).
// Mechanism note: CM EventData is dangling/unparseable, so a notification
// acts only as a trigger and events are derived by scanning and diffing.
import 'dart:async';
import 'dart:isolate';

import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/windows/win32_c.dart'
    show
        cmNotifyActionDeviceInterfaceArrival,
        cmNotifyActionDeviceInterfaceRemoval;
import 'package:dusb/src/backend/windows/windows_hotplug.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

BackendDeviceId _id(int key, [List<int> chain = const [1]]) =>
    BackendDeviceId(portChain: chain, nativeKey: key);

BackendDeviceInfo _info(BackendDeviceId id, {int vid = 0x046d}) =>
    fakeLinuxInfo(
      id: id,
      deviceAddress: 3,
      vendorId: vid,
      productId: 0xc077,
      deviceClass: 0,
      deviceSubclass: 0,
      deviceProtocol: 0,
      usbVersion: 0x0200,
      deviceVersion: 0x4800,
      speed: UsbSpeed.full,
    );

const _pMouse = r'\\?\usb#vid_046d&pid_c077#5&2cf64626&0&6#{g1}';
const _pNic = r'\\?\usb#vid_0bda&pid_c811#123456#{g2}';
const _pHub = r'\\?\usb#vid_05e3&pid_0610#5&1&0#{g3}';

/// Poll-wait helper: the Isolate.run round-trip has unbounded duration
/// (isolate spawn latency is effectively unbounded on slow hosts), so a
/// fixed 200ms wall clock would flake; poll in 10ms steps within a cap
/// and fail explicitly with context on timeout.
Future<void> _pollUntil(
  bool Function() condition,
  String timeoutMessage,
) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed >= const Duration(seconds: 5)) fail(timeoutMessage);
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('WindowsHotplugWatch (dependency-seam scripts)', () {
    late List<BackendHotplugEvent> events;
    late List<String> paths;
    late int scanCount;
    BackendDeviceInfo? Function(String)? probeImpl;
    BackendDeviceId? Function(String)? idForImpl;

    WindowsHotplugWatch spawn() => WindowsHotplugWatch.forTesting(
      events.add,
      () {
        scanCount++;
        return List.of(paths);
      },
      (p) => probeImpl?.call(p),
      (p) => idForImpl?.call(p),
      // Debounce parameters injected: the legacy scripts keep all-zero
      // delays for deterministic timing (pumpEventQueue suffices); the
      // real 15/30ms values are asserted by the live-timing group below.
      scanDebounce: Duration.zero,
      removalRescanDelay: Duration.zero,
    );

    setUp(() {
      events = [];
      scanCount = 0;
      paths = [_pMouse, _pNic];
      probeImpl = (p) => switch (p) {
        _pMouse => _info(_id(101)),
        _pNic => _info(_id(102)),
        _pHub => _info(_id(103), vid: 0x05e3),
        _ => null,
      };
      idForImpl = (p) => switch (p) {
        _pMouse => _id(101),
        _pNic => _id(102),
        _pHub => _id(103),
        _ => null,
      };
    });

    test('baseline: no events, no scan-derived activity', () {
      // Group-wide addTearDown stop: an inline stop is unreachable when
      // an assertion throws — a leaked timer would bleed into later
      // tests' counts through the shared late slots (same discipline as
      // the B7 group).
      final w = spawn();
      addTearDown(w.stop);
      expect(events, isEmpty);
    });

    test(
      'arrival diff: Arrived carries the full view; same-set triggers yield no event',
      () async {
        final w = spawn();
        addTearDown(w.stop);
        paths = [_pMouse, _pNic, _pHub];
        w.debugTrigger();
        await pumpEventQueue();
        expect(events, hasLength(1));
        final arrived = events.single as BackendDeviceArrived;
        expect(arrived.info.id.nativeKey, 103);
        expect(arrived.info.vendorId, 0x05e3);

        events.clear();
        w.debugTrigger(); // set unchanged
        await pumpEventQueue();
        expect(events, isEmpty);
      },
    );

    test('departure diff: Left carries the baseline-side id', () async {
      final w = spawn();
      addTearDown(w.stop);
      paths = [_pNic]; // mouse unplugged
      w.debugTrigger();
      await pumpEventQueue();
      final left = events.single as BackendDeviceLeft;
      expect(left.id.nativeKey, 101);
    });

    test(
      'replug pair (remove+add within one scan): Left before Arrived — the strict alternation order',
      () async {
        final w = spawn();
        addTearDown(w.stop);
        paths = [_pNic, _pHub]; // mouse unplugged, hub plugged
        w.debugTrigger();
        await pumpEventQueue();
        expect(events, hasLength(2));
        expect((events[0] as BackendDeviceLeft).id.nativeKey, 101);
        expect((events[1] as BackendDeviceArrived).info.id.nativeKey, 103);
      },
    );

    test('trigger coalescing: two triggers in a row yield one scan', () async {
      final w = spawn();
      addTearDown(w.stop);
      scanCount = 0; // baseline call not counted (triggered scans only)
      paths = [_pMouse];
      w.debugTrigger();
      w.debugTrigger();
      await pumpEventQueue();
      // Exactly one real scan after baseline (two triggers coalesced;
      // the Left for the departed NIC was already delivered).
      expect(scanCount, 1);
    });

    test(
      'probe fails but id obtainable: no Arrived, id cached, unplug still Left (orphan semantics)',
      () async {
        probeImpl = (p) => p == _pHub ? null : _info(_id(103));
        final w = spawn();
        addTearDown(w.stop);
        paths = [_pMouse, _pNic, _pHub];
        w.debugTrigger();
        await pumpEventQueue();
        expect(
          events,
          isEmpty,
        ); // interface transient not ready — no arrival event yet
        paths = [_pMouse, _pNic]; // unplugged later
        w.debugTrigger();
        await pumpEventQueue();
        final left = events.single as BackendDeviceLeft;
        expect(left.id.nativeKey, 103);
      },
    );

    test(
      'ready on the next round after a transient failure: Arrived re-emitted (watch ≡ list window self-healing)',
      () async {
        var hubReady = false;
        probeImpl = (p) {
          if (p == _pHub) return hubReady ? _info(_id(103)) : null;
          return _info(_id(101));
        };
        final w = spawn();
        addTearDown(w.stop);
        paths = [_pMouse, _pNic, _pHub];
        w.debugTrigger();
        await pumpEventQueue();
        expect(
          events,
          isEmpty,
        ); // first round: interface not ready — no Arrived, id already cached

        hubReady =
            true; // driver/interface becomes ready within the next scan window
        w.debugTrigger();
        await pumpEventQueue();
        final arrived = events.single as BackendDeviceArrived;
        expect(arrived.info.id.nativeKey, 103);

        // The readied entry is not re-emitted (a rescan of the same set
        // stays silent).
        events.clear();
        w.debugTrigger();
        await pumpEventQueue();
        expect(events, isEmpty);
      },
    );

    test(
      'probe and idFor both fail (root-hub class): no caching, no event on unplug',
      () async {
        final w = spawn();
        addTearDown(w.stop);
        paths = [_pMouse, _pNic, _pHub];
        probeImpl = (p) => p == _pHub ? null : _info(_id(103));
        idForImpl = (p) => p == _pHub ? null : _id(103);
        w.debugTrigger();
        await pumpEventQueue();
        expect(events, isEmpty);
        paths = [_pMouse, _pNic];
        w.debugTrigger();
        await pumpEventQueue();
        expect(events, isEmpty);
      },
    );

    test(
      'second arrival (re-fire after driver install): the Removal+Arrival pair carries per-timepoint views',
      () async {
        var hubProbes = 0;
        probeImpl = (p) {
          if (p == _pHub) return _info(_id(103), vid: 0x0bda + (hubProbes++));
          return _info(_id(101));
        };
        final w = spawn();
        addTearDown(w.stop);
        paths = [_pMouse, _pNic, _pHub];
        w.debugTrigger();
        await pumpEventQueue();
        expect(((events.single as BackendDeviceArrived).info).vendorId, 0x0bda);

        // Driver rebind: the interface goes remove+arrive (not folded).
        events.clear();
        paths = [_pMouse, _pNic];
        w.debugTrigger();
        await pumpEventQueue();
        paths = [_pMouse, _pNic, _pHub];
        w.debugTrigger();
        await pumpEventQueue();
        expect(events, hasLength(2));
        expect(events[0], isA<BackendDeviceLeft>());
        final second = (events[1] as BackendDeviceArrived).info;
        expect(second.vendorId, 0x0bdb); // the fresh view (second probe)
      },
    );

    test('stop: idempotent; triggers after stopping do not scan', () async {
      final w = spawn();
      addTearDown(w.stop);
      scanCount = 0; // baseline call not counted (triggered scans only)
      w.stop();
      w.stop();
      paths = [_pMouse];
      w.debugTrigger();
      await pumpEventQueue();
      expect(scanCount, 0); // no scans outside the baseline
      expect(events, isEmpty);
    });

    test('stop with a scan already queued: not delivered', () async {
      final w = spawn();
      addTearDown(w.stop);
      paths = [_pMouse];
      w.debugTrigger();
      w.stop(); // the timer has not fired yet
      await pumpEventQueue();
      expect(events, isEmpty);
    });
  });

  group(
    'WindowsHotplugWatch · B7 scan timing (trailing debounce + REMOVAL second scan)',
    () {
      late List<BackendHotplugEvent> events;
      late List<String> paths;
      late int scanCount;

      WindowsHotplugWatch spawnReal({
        Duration? scanDebounce,
        Duration? removalRescanDelay,
      }) => WindowsHotplugWatch.forTesting(
        events.add,
        () {
          scanCount++;
          return List.of(paths);
        },
        (p) => p == _pHub ? _info(_id(103)) : null,
        (p) => p == _pHub ? _id(103) : null,
        scanDebounce: scanDebounce,
        removalRescanDelay: removalRescanDelay,
      );

      setUp(() {
        events = [];
        scanCount = 0;
        paths = [_pMouse, _pNic];
      });

      test('constant pins: debounce 15ms / second scan 30ms', () {
        expect(
          WindowsHotplugWatch.scanDebounceDefault,
          const Duration(milliseconds: 15),
        );
        expect(
          WindowsHotplugWatch.removalRescanDelayDefault,
          const Duration(milliseconds: 30),
        );
      });

      test(
        'trailing debounce: repeated triggers reset the timer; one scan at window end',
        () async {
          // Windows host timer granularity is ~15.6ms — in-window assertions
          // use only "zero scans right after the reset" (a structural
          // guarantee while the window is open), and the tail asserts only
          // the single-frame total.
          // Counting discipline: the baseline call is not counted
          // (construction primes the baseline), and an explicit stop is
          // unreachable when an assertion throws — a leaked timer would
          // bleed into later tests' counts (shared late slots), so
          // addTearDown is the backstop (stop is idempotent).
          // Margins: a 500ms window / 50ms midpoint — under the old
          // 100ms/30ms pair, an event-loop stall >70ms let the window close
          // first and flake; now a stall must exceed 450ms to flip.
          final w = spawnReal(scanDebounce: const Duration(milliseconds: 500));
          addTearDown(w.stop);
          scanCount = 0;
          paths = [_pMouse, _pNic, _pHub];
          w.debugTrigger();
          // Re-trigger inside the (500ms) window (resets the window tail).
          await Future<void>.delayed(const Duration(milliseconds: 50));
          w.debugTrigger();
          expect(
            scanCount,
            0,
            reason:
                'window not yet at its end after reset — zero scans (trailing shape)',
          );
          await Future<void>.delayed(const Duration(milliseconds: 600));
          expect(
            scanCount,
            1,
            reason: 'two triggers coalesce into one frame (trailing debounce)',
          );
          expect(events, hasLength(1));
        },
      );

      test(
        'REMOVAL → regular frame + 30ms second frame; ARRIVAL gets none',
        () async {
          final w = spawnReal(
            scanDebounce: const Duration(milliseconds: 15),
            removalRescanDelay: const Duration(milliseconds: 30),
          );
          addTearDown(w.stop);
          scanCount = 0;
          paths = [_pMouse];
          w.debugTrigger(action: cmNotifyActionDeviceInterfaceRemoval);
          // Assert totals, never mid-flight counts: the 15ms debounce frame
          // and the 30ms rescan frame share one ~15.6ms timer-granularity
          // bucket, so their interim ordering is unreliable (same stance as
          // the storm-suppression test).
          await Future<void>.delayed(const Duration(milliseconds: 80));
          expect(
            scanCount,
            2,
            reason:
                'regular debounce frame + second-scan frame (REMOVAL split into two diff frames)',
          );
          w.stop();

          // ARRIVAL contrast: no second frame.
          final w2 = spawnReal(
            scanDebounce: const Duration(milliseconds: 15),
            removalRescanDelay: const Duration(milliseconds: 30),
          );
          addTearDown(w2.stop);
          scanCount = 0;
          paths = [_pMouse];
          w2.debugTrigger(action: cmNotifyActionDeviceInterfaceArrival);
          await Future<void>.delayed(const Duration(milliseconds: 60));
          expect(scanCount, 1, reason: 'ARRIVAL stays single-frame as before');
        },
      );

      test(
        'REMOVAL second frame is stack-proof: a storm still yields one second frame',
        () async {
          final w = spawnReal(
            scanDebounce: const Duration(milliseconds: 15),
            removalRescanDelay: const Duration(milliseconds: 30),
          );
          addTearDown(w.stop);
          scanCount = 0;
          paths = [_pMouse];
          w.debugTrigger(action: cmNotifyActionDeviceInterfaceRemoval);
          w.debugTrigger(action: cmNotifyActionDeviceInterfaceRemoval);
          w.debugTrigger(action: cmNotifyActionDeviceInterfaceRemoval);
          await Future<void>.delayed(const Duration(milliseconds: 80));
          expect(
            scanCount,
            2,
            reason:
                'three REMOVALs coalesce into one regular + one second frame',
          );
        },
      );

      test(
        'stop beats both frames: stopping after REMOVAL armed — zero scans, zero events',
        () async {
          // Contract pin: every earlier case in this group is ARRIVAL (the
          // second frame is never armed) and stops after both frames land —
          // "stop racing ahead of an armed REMOVAL" had zero coverage. The
          // guard is belt-and-braces (stop's Timer.cancel plus the
          // in-body _stopped early return); this test pins the end-state
          // contract: it only goes red if both fail (the scan seam still
          // fires after the stop).
          final w = spawnReal(
            scanDebounce: const Duration(milliseconds: 15),
            removalRescanDelay: const Duration(milliseconds: 30),
          );
          addTearDown(w.stop);
          scanCount = 0;
          paths = [_pMouse];
          w.debugTrigger(action: cmNotifyActionDeviceInterfaceRemoval);
          w.stop(); // both the debounce and rescan timers armed, neither fired
          await Future<void>.delayed(const Duration(milliseconds: 80));
          expect(
            scanCount,
            0,
            reason:
                'zero scans after stopping (cancel + in-body guard, double insurance)',
          );
          expect(events, isEmpty);
        },
      );

      test(
        'mixed actions in one window: REMOVAL→ARRIVAL coalesce into one trailing frame, the second frame survives',
        () async {
          // The typical driver-rebind sequence: remove+add within one
          // window — ARRIVAL resets the window tail (both notifications
          // coalesce into one trailing regular scan), and REMOVAL's rescan
          // flag is not cleared by the ARRIVAL trigger (_scheduleScan only
          // resets _pendingScan) — so the rescan frame still fires after
          // the regular one.
          // Distances 40/150: the rescan deadline sits 110ms past the
          // window tail (stall tolerance band).
          // Seam built by hand (the group's spawnReal baseline only knows
          // the hub — diff events need the full key set).
          final mixedEvents = <BackendHotplugEvent>[];
          var mixedPaths = <String>[_pMouse, _pNic];
          var mixedScans = 0;
          final w = WindowsHotplugWatch.forTesting(
            mixedEvents.add,
            () {
              mixedScans++;
              return List.of(mixedPaths);
            },
            (p) => switch (p) {
              _pMouse => _info(_id(101)),
              _pNic => _info(_id(102)),
              _ => _info(_id(103)),
            },
            (p) => switch (p) {
              _pMouse => _id(101),
              _pNic => _id(102),
              _ => _id(103),
            },
            scanDebounce: const Duration(milliseconds: 40),
            removalRescanDelay: const Duration(milliseconds: 150),
          );
          addTearDown(w.stop);
          mixedScans = 0;
          mixedPaths = [_pMouse]; // NIC unplugged (first frame diffs a Left)
          w.debugTrigger(action: cmNotifyActionDeviceInterfaceRemoval);
          w.debugTrigger(action: cmNotifyActionDeviceInterfaceArrival);
          await Future<void>.delayed(const Duration(milliseconds: 300));
          expect(
            mixedScans,
            2,
            reason:
                'one trailing regular frame + one REMOVAL second frame (coalescing does not fold the flag)',
          );
          expect(
            mixedEvents,
            hasLength(1),
            reason:
                'both frames see the same set — diff events come from the first frame only',
          );
          expect((mixedEvents.single as BackendDeviceLeft).id.nativeKey, 102);
        },
      );
    },
  );

  group('WindowsHotplugWatch · B8 scan offloading (Isolate.run + sendability)', () {
    test(
      'scanDiff pure body: Isolate.run returns directly without rebuild (runtime sendability check)',
      () async {
        // The closure captures only sendable locals (path table /
        // counters) — run scanDiff across an isolate and return the
        // events + key set directly (a runtime proof that the
        // BackendDeviceInfo object graph is sendable; the real
        // registration seam is a top-level tear-off in the same domain).
        final paths = <String>[_pMouse, _pNic, _pHub];
        final known = <String, UsbKnownEntry>{};
        BackendDeviceInfo? probe(String p) =>
            p == _pHub ? _info(_id(103)) : null;
        BackendDeviceId? idFor(String p) => p == _pHub ? _id(103) : null;

        final diff = await Isolate.run(
          () => WindowsHotplugWatch.scanDiff(
            () => List.of(paths),
            known,
            probe,
            idFor,
          ),
        );
        expect(diff.events, hasLength(1));
        expect(
          (diff.events.single as BackendDeviceArrived).info.id.nativeKey,
          103,
        );
        expect(diff.known[_pHub]!.arrived, isTrue);
        expect(
          diff.known.containsKey(_pMouse),
          isFalse,
          reason: 'probe null and idFor null — not entered into the key set',
        );
      },
    );

    test(
      'offloadScans switch injection face: offloaded-scan events deliver as usual (reentry guard + whole-set key replacement)',
      () async {
        final events = <BackendHotplugEvent>[];
        var paths = <String>[_pMouse, _pNic];
        final w = WindowsHotplugWatch.forTesting(
          events.add,
          () => List.of(paths),
          (p) => p == _pHub ? _info(_id(103)) : null,
          (p) => p == _pHub ? _id(103) : null,
          scanDebounce: Duration.zero,
          offloadScans: true,
        );
        addTearDown(w.stop);
        paths = [_pMouse, _pNic, _pHub];
        w.debugTrigger();
        // The Isolate.run round-trip spans macro-tasks — poll instead of a
        // fixed wall clock (round-trip duration is unbounded; a fixed
        // 200ms flakes on slow hosts).
        await _pollUntil(
          () => events.isNotEmpty,
          'offloaded-scan events did not arrive (Isolate.run round-trip timeout)',
        );
        expect((events.single as BackendDeviceArrived).info.id.nativeKey, 103);

        // Re-trigger (key set already contains the hub) — silent (zero
        // arrivals within a fixed window settles it).
        events.clear();
        w.debugTrigger();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(events, isEmpty);
      },
    );

    test(
      're-trigger while offload in flight: the queued rerun loses no update (_scanRunning/_scanAgain)',
      () async {
        // The reentrancy guard's lost-update face: a notification landing
        // while a scan is in flight — the guard queues a rerun and the
        // second diff (new set) is delivered as usual. A busy-waiting
        // remote probe pins the first frame inside its in-flight window
        // (the closure captures state as a send-time snapshot — mid-flight
        // changes are only visible to the rerun's send).
        // Seam built by hand (this group's spawn only knows the hub and
        // has no busy-wait — a busy-waiting probe needs a full custom
        // seam).
        BackendDeviceInfo? probe(String p) {
          if (p == _pHub) {
            final sw = Stopwatch()..start();
            while (sw.elapsed < const Duration(milliseconds: 30)) {}
          }
          return switch (p) {
            _pMouse => _info(_id(101)),
            _pNic => _info(_id(102)),
            _ => _info(_id(103)),
          };
        }

        final events = <BackendHotplugEvent>[];
        var paths = <String>[_pMouse, _pNic];
        final w = WindowsHotplugWatch.forTesting(
          events.add,
          () => List.of(paths),
          probe,
          (p) => switch (p) {
            _pMouse => _id(101),
            _pNic => _id(102),
            _ => _id(103),
          },
          scanDebounce: Duration.zero,
          offloadScans: true,
        );
        addTearDown(w.stop);

        // First frame: hub arrives (probe busy-waits 30ms = in-flight
        // window).
        paths = [_pMouse, _pNic, _pHub];
        w.debugTrigger();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        // Mid-flight change + re-trigger: lands inside the _scanRunning
        // window (the guard queues a rerun).
        paths = [_pMouse]; // NIC and hub unplugged
        w.debugTrigger();
        await _pollUntil(
          () => events.length >= 3,
          'the queued rerun did not deliver the second diff frame (update lost)',
        );
        expect((events[0] as BackendDeviceArrived).info.id.nativeKey, 103);
        expect((events[1] as BackendDeviceLeft).id.nativeKey, 102);
        expect((events[2] as BackendDeviceLeft).id.nativeKey, 103);
      },
    );
  });

  group(
    'WindowsHotplugWatch · seam-exception swallowing (the _scanNow scan-segment guard)',
    () {
      // Before the fix, a seam exception (listPaths / probe / idFor
      // throwing — projections of real CM enumeration / device-open
      // errors; earlier tests only simulated failure as null, so the
      // exception surface had zero coverage) escaped the un-awaited
      // _scanNow Future as an unhandled async error (a test-zone fail or
      // an app root-zone isolate kill), with no _known staleness
      // guarantee. Contract after the fix: scan/diff-section exceptions
      // are swallowed, _known is preserved, and the next notification
      // rescans naturally; the event-delivery section (_onEvent) is not
      // guarded — user callback exceptions keep the error-propagation
      // contract.
      setUp(resetWindowsHotplugDebugCounters);
      tearDown(
        resetWindowsHotplugDebugCounters,
      ); // count isolation (same double-reset discipline as the hotplug_core family)

      test(
        'swallowed-frame counter observable: seam-exception frames increment, recovered frames do not',
        () async {
          final events = <BackendHotplugEvent>[];
          var paths = <String>[_pMouse];
          var throwOnList = false;
          final w = WindowsHotplugWatch.forTesting(
            events.add,
            () {
              if (throwOnList) {
                throwOnList = false;
                throw StateError(
                  'injected: listPaths seam exception (counter face)',
                );
              }
              return List.of(paths);
            },
            (p) => p == _pMouse ? _info(_id(101)) : null,
            (p) => p == _pMouse ? _id(101) : null,
            scanDebounce: Duration.zero,
          );
          addTearDown(w.stop);

          expect(
            debugScanFailureTotal,
            0,
            reason: 'group-level isolation start (setUp already reset)',
          );

          // Seam-exception frame: swallowed and counted (the observable
          // outlet — the only in-library trace on a silent-stall surface).
          final unhandled = <Object>[];
          await runZonedGuarded(() async {
            throwOnList = true;
            w.debugTrigger();
            await pumpEventQueue();
          }, (e, st) => unhandled.add(e));
          expect(unhandled, isEmpty);
          expect(events, isEmpty);
          expect(
            debugScanFailureTotal,
            1,
            reason: 'one swallowed frame = counter +1',
          );

          // Seam-recovered frame: a real diff (unplug) is delivered and the
          // count does not grow — triggered, zero swallowed frames (a
          // one-shot log lacks this discriminating power, which is why the
          // counter is the carrier).
          await runZonedGuarded(() async {
            paths = [];
            w.debugTrigger();
            await pumpEventQueue();
          }, (e, st) => unhandled.add(e));
          expect(unhandled, isEmpty);
          expect(events.whereType<BackendDeviceLeft>(), hasLength(1));
          expect(
            debugScanFailureTotal,
            1,
            reason:
                'normal frames do not increment — the counter distinguishes still-swallowing from recovered',
          );
        },
      );

      test(
        'listPaths seam throws once (direct-run mode): zero unhandled + _known held + re-trigger diffs normally',
        () async {
          final events = <BackendHotplugEvent>[];
          var paths = <String>[_pMouse, _pNic];
          var throwOnList = false;
          final w = WindowsHotplugWatch.forTesting(
            events.add,
            () {
              if (throwOnList) {
                throwOnList = false;
                throw StateError('injected: listPaths seam exception');
              }
              return List.of(paths);
            },
            (p) => switch (p) {
              _pMouse => _info(_id(101)),
              _pNic => _info(_id(102)),
              _pHub => _info(_id(103)),
              _ => null,
            },
            (p) => switch (p) {
              _pMouse => _id(101),
              _pNic => _id(102),
              _pHub => _id(103),
              _ => null,
            },
            scanDebounce: Duration.zero,
          );
          addTearDown(w.stop);

          final unhandled = <Object>[];
          final counts = <int>[];
          await runZonedGuarded(() async {
            // Phase 1: a single seam exception (throwOnList is still false
            // while the baseline is constructed — construction is unaffected
            // by the injection). Pre-fix red shape: an unhandled escape
            // (captured and counted by the handler).
            throwOnList = true;
            w.debugTrigger();
            await pumpEventQueue();
            counts.add(events.length);

            // Phase 2: seam recovered, set unchanged -> silence means _known
            // still holds its baseline (had the key set been cleared or
            // half-replaced, this frame would flood spurious Arrived — the
            // indirect assertion surface).
            w.debugTrigger();
            await pumpEventQueue();
            counts.add(events.length);

            // Phase 3: a real diff — NIC unplugged, hub arrived -> Left +
            // Arrived delivered normally (post-failure rescan capability,
            // same bucket as "probe transient failure -> ready next
            // round").
            paths = [_pMouse, _pHub];
            w.debugTrigger();
            await pumpEventQueue();
            counts.add(events.length);
          }, (e, st) => unhandled.add(e));

          expect(
            unhandled,
            isEmpty,
            reason:
                'seam exceptions must be swallowed — no unhandled async error may surface',
          );
          expect(
            counts,
            [0, 0, 2],
            reason:
                'failed frame delivers zero / key set held silent / re-trigger diffs normally',
          );
          expect((events[0] as BackendDeviceLeft).id.nativeKey, 102);
          expect((events[1] as BackendDeviceArrived).info.id.nativeKey, 103);
        },
      );

      test(
        'Isolate.run offload path guarded alike: remote seam exceptions pass through, then are swallowed (real-registration shape)',
        () async {
          final events = <BackendHotplugEvent>[];
          var throwOnList = false;
          final w = WindowsHotplugWatch.forTesting(
            events.add,
            () {
              if (throwOnList) {
                throwOnList = false;
                throw StateError('injected: offloaded-scan seam exception');
              }
              return const <String>[_pMouse];
            },
            (p) => p == _pMouse ? _info(_id(101)) : null,
            (p) => p == _pMouse ? _id(101) : null,
            scanDebounce: Duration.zero,
            offloadScans: true,
          );
          addTearDown(w.stop);

          final unhandled = <Object>[];
          await runZonedGuarded(() async {
            throwOnList = true;
            w.debugTrigger();
            // The Isolate.run round-trip spans macro-tasks (same 200ms
            // wait stance as the B8 group).
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }, (e, st) => unhandled.add(e));
          expect(
            unhandled,
            isEmpty,
            reason:
                'Isolate.run-passed seam exceptions are swallowed on the same face',
          );
          expect(events, isEmpty);
        },
      );
    },
  );
}
