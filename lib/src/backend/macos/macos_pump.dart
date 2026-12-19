/// macOS event pump: a dedicated helper isolate hosting the IOKit run
/// loop. **Bounded-slice loop invariant**: the pump body must never park
/// in an unbounded blocking FFI call (`CFRunLoopRun`) — it would wedge
/// VM shutdown; the only working shape is a `CFRunLoopRunInMode` 0.1s
/// slice loop.
///
/// Completion callbacks are `NativeCallable.listener`s created on the
/// owning side (any-thread callable; the trampoline posts straight into
/// the owning isolate's message loop — zero Dart re-entry on the pump
/// thread). Hotplug notification callbacks stay `isolateLocal` on
/// purpose: iterator draining must happen on the callback thread
/// (cross-thread `IOIteratorNext` has a re-arm race) and keep only
/// µs-scale handle work; probing and key reads run on the control-plane
/// helper queue ([_PumpHotplugProbeRequest]).
///
/// Lifecycle: lazy spawn, reference-counted quenching at zero, respawn
/// on the next touch (any live child isolate keeps the process from
/// exiting); teardown is graceful, never `Isolate.kill` (kill leaks one
/// CF object per cycle). Pre-readiness attaches/submissions queue
/// behind the ready gate and flush in order.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'iokit_c.dart';
import '../isolate_lifecycle.dart';
import 'macos_probe.dart';

/// Pump → owning-isolate ready handshake message (pure data; addresses
/// cross isolates as ints).
final class _PumpReady {
  const _PumpReady(
    this.runLoopAddress,
    this.hotplugCallbackAddress,
    this.stopSourceAddress,
  );
  final int runLoopAddress;

  /// Hotplug notification callback pointer address.
  final int hotplugCallbackAddress;

  /// Stop source address (quench backstop; 0 = creation failed →
  /// degraded to the `CFRunLoopStop` single channel).
  final int stopSourceAddress;
}

/// Pump → owning-isolate hotplug probe request (pure data; the service
/// handle address crosses as an int).
///
/// **Handle ownership**: iteratorNext's +1 is handed off with this
/// message — the arrived side releases it after the helper probe, the
/// left side after the helper key read; requests arriving after quench
/// are reaped by the owning side; requests that never reach the helper
/// are marked `ControlFailed.notExecuted` and reaped by the owner.
///
/// **Order preservation**: arrived probes and left key reads share one
/// FIFO — per registry entry id, delivery order always matches the
/// pump callback trigger order.
final class PumpHotplugProbeRequest {
  const PumpHotplugProbeRequest.arrived(this.service) : arrived = true;
  const PumpHotplugProbeRequest.left(this.service) : arrived = false;

  /// Service handle (io_object_t; +1 handed off with the message).
  final int service;

  /// Notification path: true = FirstMatch (arrived probe), false =
  /// Terminate (left key read).
  final bool arrived;
}

/// Pump isolate body: run loop → isolateLocal hotplug callback → stop
/// source → report ready → bounded-slice event loop (returns on quench;
/// the isolate then exits, releasing its CF creations).
void _pumpMain(SendPort toOwner) {
  Pointer<Void>? stopSource;
  try {
    final runLoop = cfRunLoopGetCurrent();

    // No completion callback is created on the pump side (it is an
    // owning-side listener; see spawn).
    // Hotplug callback: refcon encodes the path — 1 = FirstMatch
    // (arrived), 2 = Terminate (left). µs-scale work only: drain the
    // iterator (the +1 is a handed-off reference), an early
    // registryEntryId read on the arrived side (already-terminated
    // entries skip a wasted helper round), a service-address send.
    // Per-entry failures are skipped silently (an uncaught exception
    // would kill the pump isolate); un-handed references reaped here.
    final hotplugCallback =
        NativeCallable<IoServiceMatchingCallbackNative>.isolateLocal((
          Pointer<Void> refcon,
          int iterator,
        ) {
          int service;
          while ((service = iteratorNext(iterator)) != 0) {
            var handedOff = false;
            try {
              if (refcon.address == 1) {
                if (registryEntryIdOf(service) != null) {
                  toOwner.send(PumpHotplugProbeRequest.arrived(service));
                  handedOff = true; // +1 handed off (released after the probe)
                }
              } else {
                toOwner.send(PumpHotplugProbeRequest.left(service));
                handedOff = true; // +1 handed off (released after the key read)
              }
            } catch (_) {
              // Per-entry failure, skipped silently — an uncaught
              // exception here would kill the pump isolate (all later
              // completions undispatched); per-service backstop.
            } finally {
              if (!handedOff) {
                objectRelease(service); // not handed off → reaped by the pump
              }
            }
          }
        });
    // Stop source: quench backstop + pump keep-alive —
    // ① the fired flag set by [cfRunLoopSourceSignal] lives on the
    //    source object and is **not** reset when a run starts (unlike
    //    `CFRunLoopStop`'s per-run flag, swallowed by
    //    `CFRunLoopRunSpecific` at run start): covers the incubation
    //    window where a pre-run Stop is lost;
    // ② a live source keeps the loop non-empty (replaces the retired
    //    keep-alive timer); attached before the ready report.
    // The callout stops this thread's run loop (a Stop inside a callout
    // always works on a running loop).
    final stopCallout =
        NativeCallable<Void Function(Pointer<Void>)>.isolateLocal((
          Pointer<Void> info,
        ) {
          cfRunLoopStop(cfRunLoopGetCurrent());
        });
    final context = calloc<CFRunLoopSourceContext>();
    try {
      context.ref
        ..version = 0
        ..info = nullptr
        ..perform = stopCallout.nativeFunction;
      final created = cfRunLoopSourceCreate(nullptr, 0, context);
      if (created != nullptr) {
        cfRunLoopAddSource(runLoop, created, kCFRunLoopCommonModes);
        stopSource = created;
      }
      // created == nullptr (OOM-class disaster): degraded to the single
      // Stop channel — the incubation-window quench becomes
      // probabilistic. Not constructible on real hardware.
    } finally {
      calloc.free(context);
    }
    toOwner.send(
      _PumpReady(
        runLoop.address,
        hotplugCallback.nativeFunction.address,
        stopSource?.address ?? 0,
      ),
    );
    // Bounded-slice loop (see the library-doc invariant). Quench: a
    // Stop stops a running slice ([kCFRunLoopRunStopped]); a Stop
    // landing between slices is caught by the stop source's fired flag
    // (survives slice start — the next slice self-stops). Exit is
    // graceful, never Isolate.kill (leaks one CF object per cycle).
    while (true) {
      final result = cfRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, 0);
      if (result == kCFRunLoopRunStopped) break; // quench (either channel)
      if (result == kCFRunLoopRunFinished) {
        // Source table empty (unreachable while the keep-alive source
        // is present; exit with CFRunLoopRun semantics, no busy spin).
        break;
      }
      // TimedOut (slice elapsed, the norm) / HandledSource (not
      // produced in the false form) → next slice.
    }
    final source = stopSource;
    if (source != null) {
      cfRunLoopRemoveSource(runLoop, source, kCFRunLoopCommonModes);
      cfRelease(source);
    }
    toOwner.send('dusb-pump-exited');
  } catch (e) {
    final source = stopSource;
    if (source != null) {
      // Startup failure (OOM-class disaster backstop): release the
      // self-held +1; the loop's own reference dies with this thread.
      cfRelease(source);
    }
    toOwner.send('dusb-pump-failed: $e');
  }
}

/// Event pump handle (owning-isolate side; single lifetime — spawn to
/// quench; counting lives in [MacOsEventPumpHost]).
final class MacOsEventPump {
  MacOsEventPump._(this._onCompletion, this._onHotplugProbe);

  /// Completion dispatch (called on the owning isolate's event loop).
  final void Function(int transferId, int kr, int bytes) _onCompletion;

  /// Hotplug probe request dispatch (owning event loop; the relay face
  /// — the backend routes requests into the control plane and posts
  /// results back as hotplug events).
  final void Function(PumpHotplugProbeRequest request) _onHotplugProbe;

  final Completer<void> _ready = Completer<void>();
  late final ReceivePort _fromPump;

  /// Sources pending attachment (queued before readiness).
  final List<int> _pendingSources = [];

  /// Pump run loop address (non-null after ready; source attach /
  /// cross-thread stop).
  int? _runLoopAddress;

  /// Stop source address (non-null / non-zero after ready; quench
  /// backstop channel).
  int? _stopSourceAddress;

  /// `IOAsyncCallback1` pointer address (submit argument): the
  /// owning-side listener trampoline — **non-null from construction**
  /// (no ready handshake; submissions still gated by [ready]); null
  /// after listener close (pump death).
  int? get ioCallbackAddress => _ioListener?.nativeFunction.address;
  NativeCallable<IoAsyncCallback1Native>? _ioListener;

  /// Listener-close terminal evidence (test surface; the trampoline's
  /// lifetime is one pump generation).
  @visibleForTesting
  bool get ioListenerClosedForTesting => _ioListenerClosed;
  bool _ioListenerClosed = false;

  /// Hotplug notification callback pointer address (non-null after
  /// ready; registration argument).
  int? get hotplugCallbackAddress => _hotplugCallbackAddress;
  int? _hotplugCallbackAddress;

  bool _stopped = false;

  /// The pump-exit message has arrived (teardown-complete evidence;
  /// test-facing observation point).
  bool _exited = false;

  /// The pump isolate has exited (run loop exited + CF cleanup done).
  @visibleForTesting
  bool get exitedForTesting => _exited;

  /// Readiness Future (spawn failure completes it with an error).
  Future<void> get ready => _ready.future;

  bool get isReady => _ready.isCompleted;

  /// Spawns the pump and wires completion dispatch. Idempotence
  /// precondition: the caller spawns only when the slot is empty.
  static MacOsEventPump spawn(
    void Function(int transferId, int kr, int bytes) onCompletion,
    void Function(PumpHotplugProbeRequest request) onHotplugProbe,
  ) {
    final pump = MacOsEventPump._(onCompletion, onHotplugProbe);
    final fromPump = ReceivePort();
    pump._fromPump = fromPump;
    fromPump.listen((message) {
      pump._onMessage(message);
    });
    // Completion callback = owning-side `NativeCallable.listener`
    // (any-thread callable; posts straight into this isolate's message
    // loop — zero Dart re-entry on the pump thread).
    // keepIsolateAlive = false: a live owning-side NativeCallable
    // blocks natural process exit; lifetime = one pump generation,
    // closed on 'dusb-pump-exited' (see [_closeIoListener]).
    pump._ioListener = NativeCallable<IoAsyncCallback1Native>.listener((
      Pointer<Void> refcon,
      int result,
      Pointer<Void> arg0,
    ) {
      // The `_stopped` guard swallows late deliveries (first-wins;
      // quench presupposes in-flight transfers are already settled).
      if (!pump._stopped) {
        pump._onCompletion(refcon.address, result, arg0.address);
      }
    })..keepIsolateAlive = false;
    Isolate.spawn(_pumpMain, fromPump.sendPort, debugName: 'dusb-events').then(
      (_) {},
      // Spawn itself failed (resource exhaustion): ready completes
      // with an error — gated submissions fail with an other-class
      // error (completion-side delivery).
      onError: (Object e) {
        if (!pump._ready.isCompleted) {
          pump._ready.completeError(
            StateError('dusb: event pump spawn failed: $e'),
          );
        }
        pump._closeIoListener(); // no pump → no trampoline calls — close
        fromPump.close();
      },
    );
    return pump;
  }

  void _onMessage(Object? message) {
    if (message is _PumpReady) {
      _runLoopAddress = message.runLoopAddress;
      _hotplugCallbackAddress = message.hotplugCallbackAddress;
      _stopSourceAddress = message.stopSourceAddress;
      if (_stopped) {
        // Quench requested during incubation (the run loop address was
        // unknown at stop time — the intent pended): stop now. A
        // `CFRunLoopStop` issued before the run starts is ineffective
        // (the per-run flag resets at run start), but the stop source's
        // fired flag survives — the first round self-stops. The ready
        // Future stays incomplete: "ready" is not true of an exiting
        // pump.
        _stopRunLoop(message.runLoopAddress);
        return;
      }
      if (!_ready.isCompleted) _ready.complete();
      // Ready: flush the gated pending sources.
      _flushPendingSources();
      return;
    }
    // (No completion-record branch: completions bypass this port —
    // see spawn.)
    if (message is PumpHotplugProbeRequest) {
      if (_stopped) {
        // Arrived after quench: the pump→owner port closes only after
        // the exit message (FIFO guarantees processing); the helper
        // never saw the request — reap the handed-off +1 here.
        objectRelease(message.service);
        return;
      }
      _onHotplugProbe(message);
      return;
    }
    if (message is String) {
      // 'dusb-pump-exited': teardown complete — close the port (its
      // lifetime is the pump message stream; a dangling port implies a
      // larger orphan-isolate problem — no separate defense).
      // 'dusb-pump-failed: …': startup failure — ready completes with
      // an error (same port close).
      if (message.startsWith('dusb-pump-failed')) {
        if (!_ready.isCompleted) {
          _ready.completeError(
            StateError('dusb: event pump startup failed: $message'),
          );
        }
      } else {
        _exited = true;
      }
      // The pump thread is dead — no further trampoline calls; close
      // the listener.
      _closeIoListener();
      _fromPump.close();
      return;
    }
  }

  /// Single-point listener close: once the pump thread is dead the
  /// trampoline has no further callers — close reclaims it.
  void _closeIoListener() {
    _ioListener?.close();
    _ioListener = null;
    _ioListenerClosed = true;
  }

  /// Attaches a run loop source (claim side; queued before ready,
  /// flushed on readiness via [ready]).
  void addSource(int sourceAddress) {
    final rl = _runLoopAddress;
    if (rl == null) {
      _pendingSources.add(sourceAddress);
      return;
    }
    cfRunLoopAddSource(
      Pointer<Void>.fromAddress(rl),
      Pointer<Void>.fromAddress(sourceAddress),
      kCFRunLoopCommonModes,
    );
  }

  /// Detaches a run loop source (release side; queued-but-unattached
  /// entries are cleared too).
  void removeSource(int sourceAddress) {
    _pendingSources.remove(sourceAddress);
    final rl = _runLoopAddress;
    if (rl == null) return;
    cfRunLoopRemoveSource(
      Pointer<Void>.fromAddress(rl),
      Pointer<Void>.fromAddress(sourceAddress),
      kCFRunLoopCommonModes,
    );
  }

  /// Flushes the gated pending sources after readiness.
  void _flushPendingSources() {
    final pending = List.of(_pendingSources);
    _pendingSources.clear();
    for (final source in pending) {
      addSource(source);
    }
  }

  /// Teardown (drain-to-zero quench / resetBackend hard teardown;
  /// idempotent). After quench the pump isolate exits (the exit message
  /// closes the port). Cross-thread `CFRunLoopStop` is legal; late
  /// completion messages are swallowed by [_stopped] (quench
  /// presupposes in-flight transfers are already settled — release/
  /// close cancelAll first; first-wins silent drop).
  void stop() {
    if (_stopped) return;
    _stopped = true;
    _pendingSources.clear();
    final rl = _runLoopAddress;
    if (rl == null) {
      // Quench during incubation: no run loop address yet, no Stop can
      // be sent — the intent pends until the ready message (see
      // [_onMessage]).
      return;
    }
    _stopRunLoop(rl);
  }

  /// Quench, two channels:
  /// 1. Backstop — Signal sets the stop source's fired flag (object
  ///    state, survives run start) + WakeUp forces a rescan: covers the
  ///    incubation window where a Stop is swallowed by the per-run flag
  ///    reset;
  /// 2. Main — `CFRunLoopStop` stops a running loop (cross-thread
  ///    legal).
  void _stopRunLoop(int runLoopAddress) {
    final rl = Pointer<Void>.fromAddress(runLoopAddress);
    final stopSource = _stopSourceAddress;
    if (stopSource != null && stopSource != 0) {
      cfRunLoopSourceSignal(Pointer<Void>.fromAddress(stopSource));
      cfRunLoopWakeUp(rl);
    }
    cfRunLoopStop(rl);
  }
}

/// Event pump host: active-source counting + pump lifecycle
/// orchestration (survives pump generations; held by [MacOsBackend]).
///
/// Counting model: [addSource] +1 (0→1 spawns), [removeSource] -1
/// (zero quenches); [ensurePump] is an uncounted touch (the touch
/// protocol of [IsolateLifecycleManager.ensureActive]). The
/// active-source table is the idempotence criterion: duplicate attaches
/// don't double-count (a skewed count would quench early), late/double
/// detaches don't under-count. Source objects are held +1 by the handle
/// side — re-attachable across pump generations. **Re-attach
/// invariant**: quench only at zero ⇔ the table is empty at quench.
final class MacOsEventPumpHost {
  MacOsEventPumpHost({
    required void Function(int transferId, int kr, int bytes) onCompletion,
    required void Function(PumpHotplugProbeRequest request) onProbeRequest,
    required void Function(MacOsEventPump pump) onReady,
    required void Function(Object error) onPumpFailed,
    required void Function() onIdleShutdown,
  }) : _manager = IsolateLifecycleManager<MacOsEventPump>(
         start: () {
           final pump = MacOsEventPump.spawn(onCompletion, onProbeRequest);
           pump.ready.then(
             (_) => onReady(pump),
             onError: (Object e) => onPumpFailed(e),
           );
           return pump;
         },
         shutdown: (pump) {
           pump.stop();
           onIdleShutdown(); // shared aftercare for quench and hard teardown
         },
       );

  final IsolateLifecycleManager<MacOsEventPump> _manager;

  /// Active-source table (source addresses; survives generations).
  final Set<int> _activeSources = {};

  /// The active pump (null = not spawned / quenched).
  MacOsEventPump? get pump => _manager.instance;

  /// Pump touch (ensure semantics; uncounted — submit/register paths).
  MacOsEventPump ensurePump() => _manager.ensureActive();

  /// Source attach (+1; 0→1 or first count after a bare touch spawns
  /// the pump).
  void addSource(int address) {
    if (!_activeSources.add(address)) return; // idempotent: no double count
    _manager.retain();
    _manager.instance!.addSource(address);
  }

  /// Source detach (-1; zero quenches). Late/double detaches are
  /// no-ops (table criterion).
  void removeSource(int address) {
    if (!_activeSources.remove(address)) return;
    _manager.instance?.removeSource(address);
    _manager.release();
  }

  /// Hard teardown (backend dispose: clears the table + drops the pump
  /// regardless of count; re-enterable).
  void dispose() {
    _activeSources.clear();
    _manager.shutdownNow();
  }
}
