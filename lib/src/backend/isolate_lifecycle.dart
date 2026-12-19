/// Isolate lifecycle manager with reference-counted quenching and
/// respawn, shared by the macOS and Linux backends. One manager = one
/// counting domain + one member slot, generic over the member type
/// (multi-member hosts keep one instance each).
///
/// Rationale: any live child isolate keeps the process from exiting
/// after the main isolate finishes naturally — a short-lived tool that
/// touches the pump once would hang. Members therefore quench when the
/// count reaches zero and respawn on the next touch.
///
/// Consumers: the macOS event pump (active-source counting) and the
/// control-plane helper queues (in-flight request counting). The Linux
/// usbfs event pump stays self-managed (lazy spawn, resident until
/// process exit, sole teardown via `LinuxEventPump.stop` — see the
/// linux_pump.dart header).
///
/// Lifecycle protocol (all calls on the owning isolate — single-threaded
/// serial, no real race on respawn):
/// - [retain]: count +1; 0→1 (or first count after a bare touch) spawns
///   the member;
/// - [release]: count -1; zero quenches via the injected shutdown
///   closure — NOT `Isolate.kill`: kill skips cleanup and leaks one CF
///   object per quench cycle on the macOS pump side; the control-plane
///   helper stop is a FIFO-tail command with a natural helper exit;
/// - [ensureActive]: uncounted touch (defensive ensure on submit /
///   register paths — the toucher is either already counted or will
///   [retain] right after);
/// - [shutdownNow]: hard teardown ignoring the count (`resetBackend`).
library;

import 'package:meta/meta.dart';

/// Reference-counted isolate lifecycle manager (count bookkeeping +
/// member-slot orchestration).
final class IsolateLifecycleManager<M> {
  IsolateLifecycleManager({required this._start, required this._shutdown});

  /// Respawn operation: spawn and wire a new member (idempotence
  /// precondition = empty slot — only called at 0→1 or on a bare touch,
  /// never with a live instance).
  final M Function() _start;

  /// Quench operation: tear down the active member (idempotent; only
  /// called at drain-to-zero or on hard teardown).
  final void Function(M member) _shutdown;

  /// The active member (null = not spawned / quenched).
  M? _instance;

  int _count = 0;

  /// The active member (submit/register paths read callback addresses /
  /// ports from it; null once quenched).
  M? get instance => _instance;

  /// Current count (test surface; host-level idempotence checks read
  /// their own tables, not this value).
  @visibleForTesting
  int get countForTesting => _count;

  /// Ensures the member is alive: spawns if the slot is empty (**no
  /// count** — see the touch protocol in the library doc).
  M ensureActive() {
    final existing = _instance;
    if (existing != null) return existing;
    final created = _start();
    _instance = created;
    return created;
  }

  /// Count +1 (with spawn — an instance created by an earlier bare
  /// touch is absorbed idempotently, no double spawn).
  void retain() {
    _count++;
    ensureActive();
  }

  /// Count -1; zero quenches (the member leaves the slot — later
  /// touches respawn). A late release at count 0 is a no-op (never goes
  /// negative, never double-quenches).
  void release() {
    if (_count == 0) return;
    _count--;
    if (_count == 0) _dropInstance();
  }

  /// Hard teardown (`resetBackend` / backend dispose): drops the member
  /// and zeroes the count regardless. [retain] may re-enter afterwards
  /// (the lifecycle starts over).
  void shutdownNow() {
    if (_instance == null) {
      _count = 0;
      return;
    }
    _count = 0;
    _dropInstance();
  }

  void _dropInstance() {
    final member = _instance;
    _instance = null;
    if (member != null) _shutdown(member);
  }
}
