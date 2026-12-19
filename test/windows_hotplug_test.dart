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
  group('WindowsHotplugWatch（依赖缝剧本）', () {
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

    test('基线：无事件、不扫描派生', () {
      // Group-wide addTearDown stop: an inline stop is unreachable when
      // an assertion throws — a leaked timer would bleed into later
      // tests' counts through the shared late slots (same discipline as
      // the B7 group).
      final w = spawn();
      addTearDown(w.stop);
      expect(events, isEmpty);
    });

    test('到达 diff：Arrived 携完整视图；同集合触发无事件', () async {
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
    });

    test('离开 diff：Left 携基线侧 id', () async {
      final w = spawn();
      addTearDown(w.stop);
      paths = [_pNic]; // mouse unplugged
      w.debugTrigger();
      await pumpEventQueue();
      final left = events.single as BackendDeviceLeft;
      expect(left.id.nativeKey, 101);
    });

    test('重插对（一次扫描内 remove+add）：先 Left 后 Arrived——§4.2 交替对序', () async {
      final w = spawn();
      addTearDown(w.stop);
      paths = [_pNic, _pHub]; // mouse unplugged, hub plugged
      w.debugTrigger();
      await pumpEventQueue();
      expect(events, hasLength(2));
      expect((events[0] as BackendDeviceLeft).id.nativeKey, 101);
      expect((events[1] as BackendDeviceArrived).info.id.nativeKey, 103);
    });

    test('触发合并：连发两触发一扫描', () async {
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

    test('probe 失败但 id 可得：不产 Arrived、缓存 id、拔出仍 Left（孤儿语义）', () async {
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
    });

    test('瞬态失败后次轮就绪：补发 Arrived（watch ≡ list 破窗自愈，§1.2/§5.2）', () async {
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
    });

    test('probe 与 idFor 双失败（root hub 类）：不缓存、拔出无事件', () async {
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
    });

    test('二次到达（驱动安装后重发）：Removal+Arrival 对各携时点视图', () async {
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
    });

    test('stop：幂等、停后触发不扫描', () async {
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

    test('stop 在途扫描已排：不交付', () async {
      final w = spawn();
      addTearDown(w.stop);
      paths = [_pMouse];
      w.debugTrigger();
      w.stop(); // the timer has not fired yet
      await pumpEventQueue();
      expect(events, isEmpty);
    });
  });

  group('WindowsHotplugWatch · B7 扫描时序（0151：尾随去抖 + REMOVAL 二次扫描）', () {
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

    test('常量钉：去抖 15ms / 二次扫描 30ms（票面值）', () {
      expect(
        WindowsHotplugWatch.scanDebounceDefault,
        const Duration(milliseconds: 15),
      );
      expect(
        WindowsHotplugWatch.removalRescanDelayDefault,
        const Duration(milliseconds: 30),
      );
    });

    test('尾随去抖：连发重置定时器、窗尾单帧扫描', () async {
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
      expect(scanCount, 0, reason: '重置后窗未到尾——零扫描（尾随形态）');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(scanCount, 1, reason: '两触发并一帧（尾随去抖）');
      expect(events, hasLength(1));
    });

    test('REMOVAL → 常规帧 + 30ms 二次帧；ARRIVAL 无二次', () async {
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
      expect(scanCount, 2, reason: '常规去抖帧 + 二次扫描帧（REMOVAL 拆两帧差分）');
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
      expect(scanCount, 1, reason: 'ARRIVAL 照旧单帧');
    });

    test('REMOVAL 二次帧防叠加：风暴只一帧二次', () async {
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
      expect(scanCount, 2, reason: '三条 REMOVAL 并一帧常规 + 一帧二次');
    });

    test('stop 抢在两帧前（0182）：REMOVAL 武装后停表——零扫描零事件', () async {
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
      expect(scanCount, 0, reason: '停表后零扫描（cancel + 体内守卫双保险）');
      expect(events, isEmpty);
    });

    test('混合动作单窗（0182）：REMOVAL→ARRIVAL 并一帧尾随 + 二次帧存活', () async {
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
      expect(mixedScans, 2, reason: '一帧尾随常规 + 一帧 REMOVAL 二次（合并不折叠旗标）');
      expect(mixedEvents, hasLength(1), reason: '两帧对同一集合——差分事件只出自首帧');
      expect((mixedEvents.single as BackendDeviceLeft).id.nativeKey, 102);
    });
  });

  group('WindowsHotplugWatch · B8 扫描体外移（0151：Isolate.run + 可发送性）', () {
    test('scanDiff 纯体：Isolate.run 直返免重建（可发送性运行时验证点）', () async {
      // The closure captures only sendable locals (path table /
      // counters) — run scanDiff across an isolate and return the
      // events + key set directly (a runtime proof that the
      // BackendDeviceInfo object graph is sendable; the real
      // registration seam is a top-level tear-off in the same domain).
      final paths = <String>[_pMouse, _pNic, _pHub];
      final known = <String, UsbKnownEntry>{};
      BackendDeviceInfo? probe(String p) => p == _pHub ? _info(_id(103)) : null;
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
        reason: 'probe null 且 idFor null——不入键集',
      );
    });

    test('offloadScans 开关注入面：外移扫描事件照常交付（重入守卫 + 键集整替）', () async {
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
      await _pollUntil(() => events.isNotEmpty, '外移扫描事件未到达（Isolate.run 往返超时）');
      expect((events.single as BackendDeviceArrived).info.id.nativeKey, 103);

      // Re-trigger (key set already contains the hub) — silent (zero
      // arrivals within a fixed window settles it).
      events.clear();
      w.debugTrigger();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(events, isEmpty);
    });

    test('外移在途重触发（0182）：排队重跑不丢更新（_scanRunning/_scanAgain）', () async {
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
      await _pollUntil(() => events.length >= 3, '排队重跑未交付第二帧差分（更新丢失）');
      expect((events[0] as BackendDeviceArrived).info.id.nativeKey, 103);
      expect((events[1] as BackendDeviceLeft).id.nativeKey, 102);
      expect((events[2] as BackendDeviceLeft).id.nativeKey, 103);
    });
  });

  group('WindowsHotplugWatch · 缝异常吞除（0180 #60：_scanNow 扫描段守卫）', () {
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

    test('吞帧计数可观测（0184，hotplug §8.8）：缝异常帧递增、恢复帧不增', () async {
      final events = <BackendHotplugEvent>[];
      var paths = <String>[_pMouse];
      var throwOnList = false;
      final w = WindowsHotplugWatch.forTesting(
        events.add,
        () {
          if (throwOnList) {
            throwOnList = false;
            throw StateError('注入：listPaths 缝异常（0184 计数面）');
          }
          return List.of(paths);
        },
        (p) => p == _pMouse ? _info(_id(101)) : null,
        (p) => p == _pMouse ? _id(101) : null,
        scanDebounce: Duration.zero,
      );
      addTearDown(w.stop);

      expect(debugScanFailureTotal, 0, reason: '组级隔离起点（setUp 已复位）');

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
      expect(debugScanFailureTotal, 1, reason: '吞帧一帧 = 计数 +1');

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
      expect(debugScanFailureTotal, 1, reason: '正常帧不增——计数区分「仍在吞」与「已恢复」');
    });

    test('listPaths 缝抛一次（直跑模式）：零 unhandled + _known 维持 + 再触发正常差分', () async {
      final events = <BackendHotplugEvent>[];
      var paths = <String>[_pMouse, _pNic];
      var throwOnList = false;
      final w = WindowsHotplugWatch.forTesting(
        events.add,
        () {
          if (throwOnList) {
            throwOnList = false;
            throw StateError('注入：listPaths 缝异常（0180 #60）');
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

      expect(unhandled, isEmpty, reason: '缝异常必须吞除——不得冒 unhandled async error');
      expect(counts, [0, 0, 2], reason: '失败帧零交付 / 键集维持静默 / 再触发正常差分');
      expect((events[0] as BackendDeviceLeft).id.nativeKey, 102);
      expect((events[1] as BackendDeviceArrived).info.id.nativeKey, 103);
    });

    test('Isolate.run 外移路径同护：远端缝异常透传后吞除（真注册面形态）', () async {
      final events = <BackendHotplugEvent>[];
      var throwOnList = false;
      final w = WindowsHotplugWatch.forTesting(
        events.add,
        () {
          if (throwOnList) {
            throwOnList = false;
            throw StateError('注入：外移扫描缝异常（0180 #60）');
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
      expect(unhandled, isEmpty, reason: 'Isolate.run 透传的缝异常同面吞除');
      expect(events, isEmpty);
    });
  });
}
