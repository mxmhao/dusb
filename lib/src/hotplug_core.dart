/// Library core: hotplug normalization and event stream orchestration.
///
/// Platform-neutral piece: backends deliver only raw events (same-state
/// events unfiltered); the per-id two-state machine and the two-leg /
/// merge-mode orchestration live here:
/// - alternating normalization: same-state Detached is silently dropped
///   (no natural duplicate source — pure noise defense); same-state
///   Connected passes through, each carrying its arrival-time view
///   (dropping one discards the most informative event); a first event
///   in unknown state passes either way (an orphan Detached is not an
///   error);
/// - two-leg model (default): incremental stream + the caller builds the
///   baseline (subscribe first, snapshot second); overlap dedup is the caller's;
/// - merge mode (`includeExisting: true`): the baseline is built
///   in-library — real events inside the window are always delivered,
///   the freshest view wins; the synthetic Connected is emitted only
///   for snapshot ids with no window events; on snapshot-leg failure
///   the window events are delivered first, then the stream closes
///   with the error.
///
/// Disconnect ordering guarantee: on `BackendDeviceLeft`, all in-flight
/// transfers of that device are batch-finalized synchronously first
/// ([finalizeDisconnectedHandles]; whoever arrives first does the work),
/// then the public event is delivered.
library;

import 'dart:async';

import 'backend.dart';
import 'debug_hints.dart';
import 'device.dart';
import 'enumeration.dart';
import 'handle.dart' show finalizeDisconnectedHandles;
import 'hotplug.dart';

// ---------------------------------------------------------------------------
// Debug-observable counters (process-wide, cumulative across
// subscriptions). The dropped-Detached counter staying at 0 is what makes
// the "no natural Detached duplicate source" assertion falsifiable;
// watch-reset visibility surfaces event-loss risk immediately instead of
// by consequence archaeology. Package-public on purpose (consumed by test/
// and by in-package hardware-acceptance probes) but not exported through
// lib/dusb.dart — the public API carries zero debug concepts.
// ---------------------------------------------------------------------------

int _droppedDetachedTotal = 0;
int _watchResetTotal = 0;

/// Cumulative same-state Detached drops by the state machine.
///
/// The counter is what makes the "no natural duplicate Detached / disjoint
/// event sets" assertions falsifiable.
int get debugDroppedDetachedTotal => _droppedDetachedTotal;

/// Cumulative watch-channel invalidations (ENOBUFS full-table reset).
///
/// Visibility makes the event-loss risk surface immediately instead of
/// being inferred from consequences.
int get debugWatchResetTotal => _watchResetTotal;

/// Resets the assertion counters (test isolation).
void resetHotplugDebugCounters() {
  _droppedDetachedTotal = 0;
  _watchResetTotal = 0;
}

// ---------------------------------------------------------------------------
// Per-id normalization state machine
// ---------------------------------------------------------------------------

/// Normalization state for one id (absent from the table = unknown; a
/// first event in unknown state passes).
enum _IdState { attached, detached }

/// Per-id two-state machine (lives as long as the subscription — cancel
/// destroys it).
final class _HotplugMachine {
  final Map<UsbDeviceId, _IdState> _states = {};

  /// Adjudicates an arrival: same-state Connected passes (each carrying a
  /// fresh view); alternations pass; unknown passes. Connected is never
  /// dropped.
  UsbDeviceConnected feedArrived(UsbDeviceConnected event) {
    // Same-state passes and alternations normalize: the end state is
    // always attached (the output guarantee constrains Detached only).
    _states[event.device.id] = _IdState.attached;
    return event;
  }

  /// Adjudicates a departure: same-state Detached is silently dropped
  /// (counted); unknown state (orphan) and alternations pass.
  UsbDeviceDisconnected? feedLeft(UsbDeviceDisconnected event) {
    if (_states[event.id] == _IdState.detached) {
      _droppedDetachedTotal++;
      return null; // pure noise defense (no natural duplicate source)
    }
    _states[event.id] = _IdState.detached;
    return event;
  }

  /// Full-table reset (ENOBUFS — even a lost remove can no longer swallow
  /// the replug's add: every id's next event passes as unknown-state).
  void resetAll() {
    _watchResetTotal++;
    _states.clear();
  }

  /// Merge-mode snapshot initial state: baselined id = attached — set only
  /// for ids still unknown (ids that already had events in the window are
  /// not overwritten: the real event's view / state wins).
  void baselineAttached(UsbDeviceId id) {
    _states.putIfAbsent(id, () => _IdState.attached);
  }
}

// ---------------------------------------------------------------------------
// Session (one subscription = one session; single-subscription stream)
// ---------------------------------------------------------------------------

/// Implementation of the public `watchDevices()` (the hotplug.dart facade
/// delegates here).
///
/// Lazy registration: the backend is touched only at `listen()`;
/// registration failure is delivered as a stream error that closes the
/// stream (both backend channels — the synchronous throw and
/// [BackendWatchFailed]); `cancel()` stops watching and destroys the state
/// table.
Stream<UsbHotplugEvent> watchDevicesImpl({bool includeExisting = false}) {
  // Android host rejection: delivered as a stream error at listen time
  // (the same channel as backend registration failure). Disconnect
  // detection does not depend on watch (URB -ENODEV on the transfer face),
  // so a fromFd handle stays fully usable on Android with zero hotplug
  // face.
  if (isAndroidHost()) {
    hintAndroidFaceRejected();
    return Stream.error(
      UnsupportedError(androidUnsupportedFaceMessage('watchDevices()')),
    );
  }
  late final _WatchSession session;
  final controller = StreamController<UsbHotplugEvent>(
    onListen: () => session.start(),
    onCancel: () => session.dispose(),
  );
  session = _WatchSession(controller, includeExisting: includeExisting);
  return controller.stream;
}

final class _WatchSession {
  _WatchSession(this._controller, {required this.includeExisting});

  final StreamController<UsbHotplugEvent> _controller;
  final bool includeExisting;

  /// Normalization state machine (lives as long as this subscription).
  final _HotplugMachine _machine = _HotplugMachine();

  UsbBackend? _backend;
  BackendWatchHandle? _handle;

  /// Stream finished (registration / snapshot-leg failure closed it) — all
  /// later backend events are dropped.
  bool _done = false;

  /// Merge-mode window: from `listen()` until the snapshot completes —
  /// real events inside the window are buffered (flushed first, then the
  /// synthetic baseline).
  bool _windowOpen = false;
  final List<UsbHotplugEvent> _windowEvents = [];
  final Set<UsbDeviceId> _windowTouched = {};

  // ----- Lifecycle -----

  void start() {
    final backend = ensureBackend();
    _backend = backend;
    try {
      _handle = backend.watchDevices(onEvent: _onBackendEvent);
    } catch (e, st) {
      _fail(e, st); // registration failure (sync-throw channel)
      return;
    }
    if (includeExisting) {
      _windowOpen = true;
      _takeSnapshot(backend);
    }
  }

  void dispose() {
    _done = true;
    try {
      _handle?.stop(); // idempotent (contract)
    } catch (_) {}
    _handle = null;
  }

  // ----- Backend event → normalization → public event -----

  void _onBackendEvent(BackendHotplugEvent event) {
    if (_done) return; // after cancel / close (race window) — drop
    switch (event) {
      case BackendWatchFailed(:final error):
        _fail(error, StackTrace.current); // async-channel failure → close
      case BackendWatchInvalidated():
        _machine.resetAll(); // full-table reset — no public event produced
      case BackendDeviceArrived(:final info):
        final connected = UsbDeviceConnected(deviceViewFor(_backend!, info));
        _deliver(_machine.feedArrived(connected), connected.device.id);
      case BackendDeviceLeft(:final id):
        // Disconnect ordering guarantee: batch-finalize in-flight
        // synchronously → then deliver the event.
        finalizeDisconnectedHandles(id);
        final disconnected = UsbDeviceDisconnected(deviceIdView(id));
        final out = _machine.feedLeft(disconnected);
        if (out != null) _deliver(out, out.id);
    }
  }

  void _deliver(UsbHotplugEvent event, UsbDeviceId touchedId) {
    if (_windowOpen) {
      _windowEvents.add(event);
      _windowTouched.add(touchedId);
    } else {
      _controller.add(event);
    }
  }

  // ----- Merge mode -----

  Future<void> _takeSnapshot(UsbBackend backend) async {
    try {
      // Async seam signature: the "snapshot decided in the sync section"
      // semantics is owned by each implementation (the Windows offloaded
      // body returns a complete snapshot at the await point — equivalent).
      final infos = await backend.listDevices();
      // The window closes with a one-turn yield: on macOS / Linux / fake
      // the seam completes via a microtask chain (no real suspension
      // point), so without this yield the merge could precede every
      // macrotask real event (Timer / pump messages) — "window events"
      // would be unreachable in that shape and tombstone suppression
      // would never engage. The yield keeps the platform-independent
      // lower bound of "at least one event turn": real events already in
      // flight enter the window buffer first (touched accounting), then
      // the merge runs; the synthetic delivery is merely one turn later
      // (harmless).
      await Future<void>.delayed(Duration.zero);
      _mergeBaseline(infos);
    } catch (e, st) {
      _snapshotFailed(e, st);
    }
  }

  /// Snapshot merge: seed the machine's initial states → flush (window
  /// real events first, synthetic after — event handling precedes the
  /// snapshot merge; putIfAbsent synthesizes only the missing) → close the
  /// window and switch to plain passthrough.
  void _mergeBaseline(List<BackendDeviceInfo> infos) {
    if (_done) return; // cancel raced ahead of the snapshot return
    final backend = _backend!;
    final devices = [for (final info in infos) deviceViewFor(backend, info)];
    for (final device in devices) {
      _machine.baselineAttached(device.id);
    }
    final events = List.of(_windowEvents);
    _windowEvents.clear();
    final touched = Set.of(_windowTouched);
    _windowTouched.clear();
    for (final event in events) {
      _controller.add(event); // real events always delivered (view wins)
    }
    // Synthetic Connected (snapshot view) is emitted only for snapshot ids
    // with no window events — the internalized window tombstone (a
    // departure arriving before the snapshot returns must not resurrect
    // an already-removed device).
    for (final device in devices) {
      if (!touched.contains(device.id)) {
        _controller.add(UsbDeviceConnected(device));
      }
    }
    _windowOpen = false;
  }

  /// Snapshot-leg failure: buffered window events are delivered first,
  /// then the stream closes with the error (real hotplug events must not
  /// evaporate with the stream).
  void _snapshotFailed(Object e, StackTrace st) {
    if (_done) return;
    for (final event in List.of(_windowEvents)) {
      _controller.add(event);
    }
    _windowEvents.clear();
    _windowTouched.clear();
    _windowOpen = false;
    _fail(e, st);
  }

  // ----- Stream close -----

  void _fail(Object e, StackTrace st) {
    if (_done) return;
    _done = true;
    try {
      _handle?.stop();
    } catch (_) {}
    _handle = null;
    _controller.addError(e, st);
    _controller.close();
  }
}
