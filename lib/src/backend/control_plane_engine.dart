/// Control-plane helper queue engine shared by the macOS and Linux
/// backends: seq reconciliation, send-order-preserving outbox, in-flight
/// count quenching, on-idle eviction, and hard-teardown notExecuted
/// branching. Platform adapters keep the sealed result family, executor,
/// envelope messages and helper main (the isolate protocol does not cross
/// files — spawn targets must be top-level). [ControlHelperFace] is the
/// injection seam (platform helper or in-process fake); the failure
/// factory builds adapter-Result payloads; fd / service handle cleanup is
/// done by the device_handle consumer reading the notExecuted flag — the
/// engine itself does no cleanup.
library;

import 'dart:async';
import 'dart:collection';

import 'isolate_lifecycle.dart';

/// Control-plane helper member seam: real form = the platform helper
/// (`MacOsControlHelper` / `LinuxControlHelper`, isolate round trip);
/// test form = an in-process fake helper (scripted replies, zero FFI).
///
/// Death-signal contract:
/// - helper main must catch everything (no unexpected exception may
///   escape the isolate body);
/// - exactly one reply per accepted seq (the only exits for an in-flight
///   request are its reply and host dispose hard teardown);
/// - helper death after readiness has no channel fallback — the engine
///   has no death-signal face.
abstract interface class ControlHelperFace<Call, Result> {
  /// Readiness Future (spawn or body startup failure completes it with an error).
  Future<void> get ready;

  bool get isReady;

  /// Sends a request (once ready; the queue assigns the seq).
  void send(int seq, Call call);

  /// Quench (drain-to-zero and teardown share it; lands at the FIFO tail
  /// so earlier requests finish first).
  void stop();
}

/// Helper spawn seam: defaults to the platform helper's spawn (a real
/// isolate with the queue's debugName); tests inject an in-process fake.
typedef ControlHelperSpawner<Call, Result> =
    ControlHelperFace<Call, Result> Function(
      void Function(int seq, Result result) onResult,
      String debugName,
    );

/// Single-FIFO control-plane queue machinery: isolate lifecycle manager
/// + in-flight counting + seq reconciliation. Count protocol: [call]
/// retains (queued requests included), replies/failures release, zero
/// quenches the helper (natural exit), the next touch respawns. Reaching
/// zero also notifies the host via [onIdle] (shard eviction; resident
/// queues have no hook).
final class ControlPlaneQueue<Call, Result> {
  /// [spawner]: helper spawn seam (platform spawn by default, fake in
  /// tests); [failure]: channel-death / teardown failure factory —
  /// payloads belong to the adapter Result family.
  ControlPlaneQueue(
    ControlHelperSpawner<Call, Result> spawner,
    Result Function(String message, {required bool notExecuted}) failure, {
    required this.debugName,
    this.onIdle,
  }) : _spawner = spawner,
       _failure = failure;

  /// Isolate diagnostic name (per-queue, for observability attribution).
  final String debugName;

  /// Drain-to-zero callback (shard eviction hook; fires only with no
  /// in-flight, no queued, unfail, undead state — failure tombstones do
  /// not evict; teardown paths are cleaned wholesale by the host).
  final void Function()? onIdle;

  final Result Function(String message, {required bool notExecuted}) _failure;

  final ControlHelperSpawner<Call, Result> _spawner;

  late final IsolateLifecycleManager<ControlHelperFace<Call, Result>> _manager =
      IsolateLifecycleManager<ControlHelperFace<Call, Result>>(
        start: () => _spawner(_dispatchReply, debugName),
        shutdown: (helper) => helper.stop(),
      );

  /// seq → waiter (reply reconciliation; seqs are monotonic, never reused).
  final Map<int, Completer<Result>> _pending = {};

  /// Send-order preservation: pre-handshake requests queue in call
  /// order (call order = execution order = helper FIFO order — the
  /// mutual-exclusion face within one queue).
  final Queue<(int, Call)> _outbox = Queue();

  int _seq = 0;

  /// Spawn-failure marker (queued/new requests fail as Unknown —
  /// resource-exhaustion-class disaster; no automatic respawn retry).
  bool _failed = false;

  bool _disposed = false;

  /// The active helper (null = not spawned / quenched — same touch
  /// face as `IsolateLifecycleManager.instance`).
  ControlHelperFace<Call, Result>? get helper => _manager.instance;

  Future<Result> call(Call call) {
    final seq = ++_seq;
    final completer = Completer<Result>();
    if (_disposed || _failed) {
      completer.complete(_channelDeadFailure());
      return completer.future;
    }
    _pending[seq] = completer;
    _outbox.add((seq, call));
    try {
      _manager
          .retain(); // In-flight +1 (count before send — helper stays alive until the reply).
    } on Object catch (e) {
      // Spawn synchronous-throw guard: convert to the failure payload
      // (full completion, this entry included) so the caller gets an
      // async failure, not a synchronous throw; _failAll's trailing
      // shutdownNow hits the no-instance branch and zeroes the count.
      _failAll(e);
      return completer.future;
    }
    _flushOutbox();
    return completer.future;
  }

  /// Unified channel-death failure (no bare StateError). Request never
  /// sent → notExecuted: true — the cleanup criterion for callers
  /// holding yielded resources; the engine itself does no cleanup.
  Result _channelDeadFailure() {
    return _failure(
      _disposed
          ? 'dusb: control-plane helper torn down (resetBackend path); the request cannot be sent'
          : 'dusb: control-plane helper spawn failed; the request cannot be sent (resource-exhaustion disaster face)',
      notExecuted: true,
    );
  }

  void _flushOutbox() {
    final helper = _manager.instance;
    if (helper == null) return;
    // Ready watch (once per helper generation): flush on ready, fail
    // all on spawn failure; unexpected throws on the flush path itself
    // fall into the failure payload via the then-chain backstop
    // (unhandled-async-error defense for the discarded Future).
    if (!identical(_watchedHelper, helper)) {
      _watchedHelper = helper;
      helper.ready
          .then((_) => _flushOutbox(), onError: (Object e) => _failAll(e))
          .catchError((Object e) => _failAll(e));
    }
    if (!helper.isReady) return;
    while (_outbox.isNotEmpty) {
      final (seq, call) = _outbox.removeFirst();
      try {
        helper.send(seq, call);
      } on Object catch (e) {
        // Send-segment synchronous-throw guard: a dequeued-but-unsent
        // entry stranded in _pending would make dispose mislabel it
        // notExecuted: false (a native leak face) — the unsent
        // remainder ends notExecuted: true.
        _abortForward(e, unsentSeq: seq);
        return;
      }
    }
  }

  /// The helper generation currently watched for readiness (no double-watch).
  ControlHelperFace<Call, Result>? _watchedHelper;

  void _dispatchReply(int seq, Result result) {
    final completer = _pending.remove(seq);
    // Late/duplicate reply: a missing reconciliation entry means
    // silence for the whole block — release and onIdle are both gated
    // on a matched entry (a double release over-quenches and strands
    // in-flight requests; a spurious onIdle is a false eviction).
    if (completer == null) return;
    if (!completer.isCompleted) {
      completer.complete(result);
    }
    _manager
        .release(); // In-flight -1; zero quenches (helper exits naturally on stop).
    // Normal drain-to-zero (no in-flight, no queued, unfail, undead) →
    // shard eviction hook (resident queues have no hook).
    if (_pending.isEmpty && _outbox.isEmpty && !_failed && !_disposed) {
      onIdle?.call();
    }
  }

  /// Full completion on spawn failure (queued + in-flight — nothing
  /// hangs). Helper not alive → uniformly notExecuted: true (cleanup
  /// criterion for yielded resources).
  void _failAll(Object error) {
    // Idempotence guard: late ready-error re-entry — re-entering
    // _failAll would quench the helper kept alive for already-sent
    // in-flight requests (their waiters would hang).
    if (_disposed || _failed) return;
    _failed = true;
    _outbox.clear();
    for (final completer in List.of(_pending.values)) {
      if (!completer.isCompleted) {
        completer.complete(
          _failure(
            'dusb: control-plane helper spawn failed: $error',
            notExecuted: true,
          ),
        );
      }
    }
    _pending.clear();
    // The count is not rolled back one by one (manager shutdownNow zeroes it — see dispose).
    _manager.shutdownNow();
  }

  /// Completion of the unsent remainder after a forward-path send threw:
  /// the dequeued-but-unsent entry plus the remaining outbox fail with
  /// notExecuted: true, with a per-entry release. **Must not shutdownNow**
  /// — that would kill the reply channel for already-sent entries (their
  /// waiters would hang); the helper stays alive and the count drains
  /// naturally. Terminal posture (`_failed` set; no automatic retry).
  void _abortForward(Object error, {required int unsentSeq}) {
    _failed = true;
    _failUnsentEntry(unsentSeq, error);
    while (_outbox.isNotEmpty) {
      final (seq, _) = _outbox.removeFirst();
      _failUnsentEntry(seq, error);
    }
  }

  void _failUnsentEntry(int seq, Object error) {
    final completer = _pending.remove(seq);
    if (completer != null && !completer.isCompleted) {
      completer.complete(
        _failure(
          'dusb: control-plane helper send failed: $error',
          notExecuted: true,
        ),
      );
    }
    _manager
        .release(); // Repay per entry (zero quenches naturally — no shutdownNow).
  }

  /// Hard teardown (host dispose / resetBackend path): quench the
  /// helper and end queued/in-flight requests with failures.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    // Queued-but-unsent (helper not ready window): the request never
    // reached the helper — notExecuted: true (the caller cleans up
    // yielded native resources).
    for (final (seq, _) in List.of(_outbox)) {
      final completer = _pending.remove(seq);
      if (completer != null && !completer.isCompleted) {
        completer.complete(
          _failure(
            'dusb: control-plane helper torn down (resetBackend); queued requests never sent',
            notExecuted: true,
          ),
        );
      }
    }
    _outbox.clear();
    // Already-sent in-flight: stop lands at the helper FIFO tail —
    // earlier requests still execute (release/close still run in the
    // executor's finally), so notExecuted: false (no double-free).
    for (final completer in List.of(_pending.values)) {
      if (!completer.isCompleted) {
        completer.complete(
          _failure(
            'dusb: control-plane helper torn down (resetBackend)',
            notExecuted: false,
          ),
        );
      }
    }
    _pending.clear();
    _manager
        .shutdownNow(); // Quench regardless of count (stop lands at the FIFO tail — earlier requests land first).
  }
}
