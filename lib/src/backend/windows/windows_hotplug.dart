/// Windows hotplug — CM_Register_Notification dual filters as triggers +
/// scan-diff derivation (diff-on-notification).
///
/// The notification's `CM_NOTIFY_EVENT_DATA` (inline symbolic link) is
/// valid **only inside the native callback**; by the time a
/// `NativeCallable.listener` marshal reaches the owning isolate the
/// callback has returned and the event data is dangling and unreadable.
/// So notifications serve only as **trigger signals** (record a value,
/// return fast): on wake, scan the dual-GUID key set and diff against the
/// last snapshot — additions probe fully and carry the arrival view
/// ([BackendDeviceArrived]), removals emit [BackendDeviceLeft] using the
/// baseline-cached id. Entries whose probe failed transiently keep their
/// cached id without an event — a later scan delivers the missed Arrived
/// (self-healing). Known granularity: a remove+add of the same path
/// inside one (millisecond-scale) scan window nets to zero and the event
/// pair is invisible. Normalization (homomorphic filtering / alternation)
/// belongs entirely to the library core's platform-agnostic state machine —
/// this file delivers raw events only.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../backend.dart';
import 'win32_c.dart';
import 'windows_probe.dart';

/// Dependency-seam types (@visibleForTesting injection surface).
typedef UsbInterfacePathLister = List<String> Function();
typedef UsbDeviceProber = BackendDeviceInfo? Function(String interfacePath);
typedef UsbIdProber = BackendDeviceId? Function(String interfacePath);

/// Known-interface-path entry (sendable record): id (identity source for
/// removal events) + whether the arrival event was delivered.
/// `arrived == false` caches a transiently failed probe for later retry.
typedef UsbKnownEntry = ({BackendDeviceId id, bool arrived});

/// Scan-diff result (output of [WindowsHotplugWatch.scanDiff], fully
/// sendable: event object graph + new key set).
typedef UsbScanDiff = ({
  List<BackendHotplugEvent> events,
  Map<String, UsbKnownEntry> known,
});

// ---------------------------------------------------------------------------
// Debug observability counter: swallowed scan-seam failures. A
// persistent seam failure stalls the event stream silently; a growing
// count means frames are still being swallowed, while a stopped count
// alone does not prove recovery (trigger one scan, then read again).
// ---------------------------------------------------------------------------

int _scanFailureTotal = 0;

/// Cumulative swallowed scan-seam failures (process-wide, across registrations).
int get debugScanFailureTotal => _scanFailureTotal;

/// Counter reset (test isolation).
void resetWindowsHotplugDebugCounters() {
  _scanFailureTotal = 0;
}

/// One hotplug registration: dual filters (USB_DEVICE + USB_HUB, whose
/// event sets are disjoint — hubs only trigger the HUB filter, function
/// devices only the DEVICE filter) + scan-diff state.
final class WindowsHotplugWatch implements BackendWatchHandle {
  WindowsHotplugWatch._(
    this._onEvent,
    this._listPaths,
    this._probe,
    this._idFor, {
    required bool offloadScan,
    Duration? scanDebounce,
    Duration? removalRescanDelay,
  }) : _offloadScans = offloadScan,
       _scanDebounce = scanDebounce ?? scanDebounceDefault,
       _removalRescanDelay = removalRescanDelay ?? removalRescanDelayDefault {
    _primeBaseline();
  }

  /// Dependency-seam testing entry (fake injection; construction primes
  /// the baseline just like real registration). [scanDebounce] /
  /// [removalRescanDelay] inject timing; [offloadScans] toggles
  /// Isolate.run offloading (test closures are unsendable — default
  /// false; the real registration face uses true).
  WindowsHotplugWatch.forTesting(
    void Function(BackendHotplugEvent) onEvent,
    UsbInterfacePathLister listPaths,
    UsbDeviceProber probe,
    UsbIdProber idFor, {
    Duration? scanDebounce,
    Duration? removalRescanDelay,
    bool offloadScans = false,
  }) : this._(
         onEvent,
         listPaths,
         probe,
         idFor,
         scanDebounce: scanDebounce,
         removalRescanDelay: removalRescanDelay,
         offloadScan: offloadScans,
       );

  /// Real registration entry (backend.watchDevices): dual CM
  /// registrations + synchronous baseline.
  ///
  /// Registration failures throw synchronously; a failed second filter
  /// rolls back the first. The baseline shares the registration's
  /// synchronous section (listener messages enqueue only afterwards),
  /// ruling out a trigger-before-baseline window that would report
  /// pre-existing devices as Arrived; it derives ids only, full views
  /// are left to the arrival diff.
  factory WindowsHotplugWatch.register({
    required void Function(BackendHotplugEvent) onEvent,
    void Function(WindowsHotplugWatch)? onStopped,
  }) {
    final watch = WindowsHotplugWatch._(
      onEvent,
      usbInterfacePaths,
      probeUsbDevice,
      usbIdForInterfacePath,
      // Real-registration scans run offloaded (seams are top-level
      // tear-offs, sendable).
      offloadScan: true,
    ).._onStopped = onStopped;
    watch._registerNative();
    return watch;
  }

  final void Function(BackendHotplugEvent) _onEvent;
  final UsbInterfacePathLister _listPaths;
  final UsbDeviceProber _probe;
  final UsbIdProber _idFor;
  void Function(WindowsHotplugWatch)? _onStopped;

  /// Trailing debounce window.
  final Duration _scanDebounce;

  /// REMOVAL second-scan delay.
  final Duration _removalRescanDelay;

  /// Whether the scan body runs under Isolate.run.
  final bool _offloadScans;

  /// Known interface paths → entries (identity source for removals;
  /// transiently failed arrivals await redelivery).
  final Map<String, UsbKnownEntry> _known = {};

  NativeCallable<CmNotifyCallbackNative>? _callable;
  final List<Pointer<Void>> _registrations = [];

  Timer? _pendingScan;

  /// REMOVAL second-scan timer (non-reentrant: new REMOVALs don't stack while one is pending).
  Timer? _pendingRescan;

  /// Scan re-entrancy guard: a trigger while offloaded → queued rerun
  /// with a fresh _known snapshot (no lost updates, no interleaving).
  bool _scanRunning = false;
  bool _scanAgain = false;

  bool _stopped = false;

  // ----- native registration and callback (real path; test seams don't reach) -----

  void _registerNative() {
    final callable = NativeCallable<CmNotifyCallbackNative>.listener(
      _onNativeNotify,
    );
    _callable = callable;
    final out = calloc<Pointer<Void>>();
    try {
      // Dual filters: function devices + hubs. context carries the
      // filter index (passed through as a tagging surface).
      for (final (i, guid) in [
        (1, guidDevInterfaceUsbDevice),
        (2, guidDevInterfaceUsbHub),
      ]) {
        final filter = calloc<Uint8>(sizeofCmNotifyFilter);
        try {
          _writeFilter(filter, guid.cast<Uint8>());
          final cr = cmRegisterNotification(
            filter,
            Pointer<Void>.fromAddress(i),
            callable.nativeFunction,
            out,
          );
          if (cr != crSuccess) {
            throw StateError(
              'dusb: CM_Register_Notification failed (filter #$i, '
              'CR 0x${cr.toRadixString(16)}) — hotplug registration '
              'unavailable',
            );
          }
          _registrations.add(out.value);
        } finally {
          calloc.free(filter);
        }
      }
    } catch (_) {
      _teardownNative();
      rethrow;
    } finally {
      calloc.free(out);
    }
    // Synchronous baseline: key set built after registration, before any trigger can be delivered.
    _primeBaseline();
  }

  /// CM_NOTIFY_FILTER layout: cbSize / Flags=0 / FilterType
  /// DEVICEINTERFACE (=0) / Reserved=0 / ClassGuid written at union@16.
  void _writeFilter(Pointer<Uint8> filter, Pointer<Uint8> guid) {
    filter.cast<Uint32>().asTypedList(4).setAll(0, [
      sizeofCmNotifyFilter,
      0,
      cmNotifyFilterTypeDeviceInterface,
      0,
    ]);
    filter
        .asTypedList(sizeofCmNotifyFilter)
        .setAll(cmNotifyFilterOffsetUnion, guid.asTypedList(16));
  }

  /// Native callback (cfgmgr32 thread → listener marshal to this
  /// isolate). eventData is never dereferenced (dangling); context /
  /// hNotify values are not consumed. The action is consumed as an
  /// integer: REMOVAL adds a second scan after the regular one. Enqueue
  /// and return fast.
  void _onNativeNotify(
    int hNotify,
    Pointer<Void> context,
    int action,
    Pointer<Uint8> eventData,
    int eventDataSize,
  ) {
    _scheduleScan(action: action);
  }

  // ----- scan diff (baseline / trigger shared) -----

  /// Default trailing debounce: 15ms — bursts reset the timer and one
  /// frame scans at the window tail (every scan is delayed 15ms).
  static const Duration scanDebounceDefault = Duration(milliseconds: 15);

  /// Default REMOVAL second-scan delay: 30ms — splits same-window
  /// remove+add sequences (driver rebinds etc.) into two diff frames,
  /// improving event-pair visibility.
  static const Duration removalRescanDelayDefault = Duration(milliseconds: 30);

  /// Trigger face: trailing debounce (each notification postpones the
  /// window tail; one frame scans at the tail); REMOVAL appends a second
  /// scan (non-reentrant while one is pending).
  void _scheduleScan({int action = cmNotifyActionDeviceInterfaceArrival}) {
    if (_stopped) return;
    _pendingScan?.cancel();
    _pendingScan = Timer(_scanDebounce, () {
      _pendingScan = null;
      _scanNow();
    });
    if (action == cmNotifyActionDeviceInterfaceRemoval &&
        _pendingRescan == null) {
      _pendingRescan = Timer(_removalRescanDelay, () {
        _pendingRescan = null;
        // Yield to a queued debounce window (its scan covers the same
        // face); a running scan queues a rerun via the re-entrancy guard.
        if (_stopped || _pendingScan != null) return;
        _scanNow();
      });
    }
  }

  /// Testing trigger face (same entry semantics as the native callback;
  /// [action] injects the REMOVAL second-scan face).
  @visibleForTesting
  void debugTrigger({int action = cmNotifyActionDeviceInterfaceArrival}) =>
      _scheduleScan(action: action);

  /// Baseline: rebuild the key set wholesale, emit no events (incremental
  /// semantics — only changes after registration enter the stream).
  ///
  /// Called twice on the real path: once in the constructor, once after
  /// registration completes — the post-registration rebuild shares the
  /// registration's synchronous section, leaving a zero notification
  /// window.
  void _primeBaseline() {
    final fresh = <String, UsbKnownEntry>{};
    for (final path in _listPaths()) {
      final id = _idFor(path);
      // Pre-existing entries are marked delivered — they never emit a
      // late Arrived under incremental semantics.
      if (id != null) fresh[path] = (id: id, arrived: true);
    }
    _known
      ..clear()
      ..addAll(fresh);
  }

  /// Scan-diff body (pure function, fully sendable): dependency seams +
  /// old key snapshot in; event list (leaves before arrivals — replug
  /// pairs stay in time order) + new key set out. The real registration
  /// face runs it under [Isolate.run].
  ///
  /// Orphan Detached entries (once failed transiently, Connected never
  /// delivered) are emitted as-is — homomorphic filtering belongs to the
  /// core. Transiently failed ids enter the cache; a later scan delivers
  /// the missed Arrived.
  @visibleForTesting
  static UsbScanDiff scanDiff(
    UsbInterfacePathLister listPaths,
    Map<String, UsbKnownEntry> known,
    UsbDeviceProber probe,
    UsbIdProber idFor,
  ) {
    final events = <BackendHotplugEvent>[];
    final fresh = Map.of(known);
    final paths = listPaths();
    final present = paths.toSet();

    for (final entry in fresh.entries.toList()) {
      if (present.contains(entry.key)) continue;
      fresh.remove(entry.key);
      events.add(BackendDeviceLeft(entry.value.id));
    }

    for (final path in paths) {
      final knownEntry = fresh[path];
      if (knownEntry != null && knownEntry.arrived) continue;
      // New path; or one that failed transiently and was never delivered
      // — retry the probe and deliver the Arrived when ready.
      final info = probe(path);
      if (info != null) {
        fresh[path] = (id: info.id, arrived: true);
        events.add(BackendDeviceArrived(info));
      } else if (knownEntry == null) {
        // First sight not ready yet: no arrival event, but the id enters
        // the cache — a later removal still passes as an orphan Detached.
        final id = idFor(path);
        if (id != null) fresh[path] = (id: id, arrived: false);
      }
    }
    return (events: events, known: fresh);
  }

  /// Diff-scan orchestration: snapshot → offload-or-run [scanDiff] →
  /// apply (key-set swap + events in order). Re-entrancy guard queues a
  /// rerun while offloaded. Seam exceptions are swallowed — the key set
  /// stays and the next notification rescans; swallowed frames count
  /// into [debugScanFailureTotal].
  Future<void> _scanNow() async {
    if (_stopped) return;
    if (_scanRunning) {
      _scanAgain = true;
      return;
    }
    _scanRunning = true;
    try {
      while (!_stopped) {
        _scanAgain = false;
        // Capture seams into locals first — the Isolate.run closure must
        // not capture this (NativeCallable is unsendable).
        final listPaths = _listPaths;
        final probe = _probe;
        final idFor = _idFor;
        final known = Map.of(_known);
        // Seam exceptions are swallowed: this Future is awaited by no one
        // (Timer / notification paths), so an escape would surface as an
        // unhandled async error. _known keeps this frame's snapshot
        // (stale is correct — the next notification rescans). The
        // _onEvent delivery section deliberately stays outside the guard:
        // user-callback exceptions are not seam exceptions and keep their
        // error-propagation contract.
        final UsbScanDiff diff;
        try {
          diff = _offloadScans
              ? await Isolate.run(
                  () => scanDiff(listPaths, known, probe, idFor),
                )
              : scanDiff(listPaths, known, probe, idFor);
        } catch (_) {
          _scanFailureTotal++; // observable swallow — the only in-library trace on a silent stall
          return;
        }
        if (_stopped) return; // stop race: result discarded
        _known
          ..clear()
          ..addAll(diff.known);
        for (final event in diff.events) {
          _onEvent(event);
        }
        if (!_scanAgain) break;
      }
    } finally {
      _scanRunning = false;
    }
  }

  // ----- teardown (stop is idempotent) -----

  @override
  void stop() {
    if (_stopped) return;
    _stopped = true;
    _pendingScan?.cancel();
    _pendingScan = null;
    _pendingRescan?.cancel();
    _pendingRescan = null;
    _teardownNative();
    _onStopped?.call(this);
  }

  /// Unregister order: CM_Unregister first (blocks until in-flight
  /// callbacks return — no new calls after), then close the callable.
  /// Already-enqueued listener messages may still arrive — the _stopped
  /// guard drops them.
  void _teardownNative() {
    final callable = _callable;
    _callable = null;
    for (final h in _registrations) {
      cmUnregisterNotification(h);
    }
    _registrations.clear();
    callable?.close();
  }
}
