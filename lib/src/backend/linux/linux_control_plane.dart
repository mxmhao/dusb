/// Linux control plane: a dedicated helper isolate executing the blocking
/// ioctl family (open / claim / release / reset / setConfiguration /
/// setAltSetting / clearHalt / detach·attach / close) off the owning
/// isolate.
///
/// The usbfs control-plane ioctls are synchronous with no kernel timeout
/// bound (reset takes tens of ms; setConfiguration and clearHalt do real
/// USB transfers), so running them on the owning isolate would freeze its
/// whole event loop. With the helper, blocking only hangs the helper.
///
/// Model: one isolate, request-response. Per-device orchestration is
/// naturally serialized (the FIFO port queue is the mutex); fds are
/// process-global and safe to pass across isolates as ints.
///
/// Lifecycle: in-flight counting — each call retains (queued included),
/// each response releases, zero parks the helper; the next call respawns.
///
/// Ordering:
/// - FIFO: requests run in call order; release and close enqueue the same
///   way, so `nativeReleased` completing means close landed and re-claim
///   is safe.
/// - Cancel scope: setConfiguration / setAltSetting are synthetically
///   finalized as Cancelled when close races in (first outcome wins).
/// - Invalidation window: reset / setConfiguration take effect while the
///   ioctl runs, so pump reaps usually arrive BEFORE the helper response
///   (structurally unlike macOS). The send section raises an in-flight
///   flag; reaps for that fd are deferred and flushed after the response
///   applies — killed reaps are reaped as abandoned (-ESHUTDOWN alone is
///   not classifiable; attribution is by initiator, not code value).
///
/// Stays on the owning isolate: sysfs reads, netlink socket setup,
/// SUBMITURB / DISCARDURB, mmap slot allocation, descriptor blob read(2),
/// the GET_CAPABILITIES confirm probe, ep0 control transfers (URB lane).
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../exceptions.dart';
import '../control_plane_engine.dart';
import 'linux_usbfs.dart';

// ---------------------------------------------------------------------------
// Pure data carriers (naturally cross-isolate)
// ---------------------------------------------------------------------------

/// Control-plane call (owning → helper; pure data). fd crosses isolates as
/// an int — a process-global resource.
sealed class LinuxControlCall {
  const LinuxControlCall();
}

/// Open chain: node open + the `GET_CAPABILITIES` assembly probe in one
/// round trip.
final class ControlOpen extends LinuxControlCall {
  const ControlOpen({required this.bus, required this.devnum});

  final int bus;
  final int devnum;
}

/// Claim (plain `CLAIMINTERFACE` / atomic `DISCONNECT_CLAIM`, selected by
/// [detachKernelDriver]).
final class ControlClaim extends LinuxControlCall {
  const ControlClaim({
    required this.fd,
    required this.interfaceNumber,
    required this.detachKernelDriver,
  });

  final int fd;
  final int interfaceNumber;
  final bool detachKernelDriver;
}

/// Interface teardown (`RELEASEINTERFACE`; errors ignored — close(fd)
/// releasing all claims kernel-side is the final backstop). Owner-side
/// bookkeeping happens first; the FFI half is fire-and-forget (the seam
/// keeps release synchronous).
final class ControlReleaseInterface extends LinuxControlCall {
  const ControlReleaseInterface({
    required this.fd,
    required this.interfaceNumber,
  });

  final int fd;
  final int interfaceNumber;
}

/// Alt-setting switch (`SETINTERFACE` — an ioctl on the device fd).
final class ControlSetInterface extends LinuxControlCall {
  const ControlSetInterface({
    required this.fd,
    required this.interfaceNumber,
    required this.alternateSetting,
  });

  final int fd;
  final int interfaceNumber;
  final int alternateSetting;
}

/// Clear endpoint STALL (`CLEAR_HALT` — performs a real control transfer).
final class ControlClearHalt extends LinuxControlCall {
  const ControlClearHalt({required this.fd, required this.endpointAddress});

  final int fd;

  /// CLEAR_HALT ioctl argument (`usbdevfs_clearhaltreq.ep`) — the real
  /// executed parameter here (the macOS counterpart's same-named field is
  /// display-only for exception messages).
  final int endpointAddress;
}

/// Reset (`USBDEVFS_RESET` — in-place port reset; devnum unchanged, fd
/// stays usable, unlike macOS ReEnumerate).
final class ControlReset extends LinuxControlCall {
  const ControlReset({required this.fd});

  final int fd;
}

/// setConfiguration (`USBDEVFS_SET_CONFIGURATION`).
final class ControlSetConfiguration extends LinuxControlCall {
  const ControlSetConfiguration({
    required this.fd,
    required this.configurationValue,
  });

  final int fd;
  final int configurationValue;
}

/// Detach kernel driver (`USBDEVFS_IOCTL` forwarding `USBFS_DISCONNECT`).
final class ControlDetachKernelDriver extends LinuxControlCall {
  const ControlDetachKernelDriver({
    required this.fd,
    required this.interfaceNumber,
  });

  final int fd;
  final int interfaceNumber;
}

/// Rebind kernel driver (`USBFS_CONNECT`).
final class ControlAttachKernelDriver extends LinuxControlCall {
  const ControlAttachKernelDriver({
    required this.fd,
    required this.interfaceNumber,
  });

  final int fd;
  final int interfaceNumber;
}

/// Device teardown (close(fd); the kernel's destroy_all_async kills all
/// URBs on the fd and releases all claims). Response arrival = the
/// `nativeReleased` completion face.
final class ControlClose extends LinuxControlCall {
  const ControlClose({required this.fd});

  final int fd;
}

/// Control-plane result (helper → owning; pure data — UsbException fields
/// are String/int, so exceptions cross isolates as copies).
sealed class LinuxControlResult {
  const LinuxControlResult();
}

/// [ControlOpen] success (fd + probed capabilities + descriptor blob).
final class ControlOpened extends LinuxControlResult {
  const ControlOpened({
    required this.fd,
    required this.capabilities,
    required this.descriptors,
  });

  final int fd;

  /// `GET_CAPABILITIES` bitmap (0 on probe failure — conservative).
  final int capabilities;

  /// Kernel-cached descriptor blob read via usbfs read(2); validation
  /// stays owner-side, the helper only carries it.
  final Uint8List descriptors;
}

/// Void-family success (claim / release / setAlt / clearHalt / reset /
/// setConfiguration / detach·attach / close).
final class ControlVoidDone extends LinuxControlResult {
  const ControlVoidDone();
}

/// Failure (error mapping already done helper-side; pure functions, zero
/// duplication owner-side).
final class ControlFailed extends LinuxControlResult {
  const ControlFailed({required this.error, this.notExecuted = false});

  /// Mapped exception (UsbException family — StateError never leaks).
  final UsbException error;

  /// The request was finalized **before reaching the helper** (channel
  /// teardown / spawn failure): the helper side never runs, so the caller
  /// that handed off an fd must reap it itself. False when an in-flight
  /// request is cut short by dispose — the helper FIFO still executes it,
  /// and the caller must not double-close.
  final bool notExecuted;
}

// ---------------------------------------------------------------------------
// Executors (run inside the helper isolate, error mapping included)
// ---------------------------------------------------------------------------

/// Execute one control-plane call (inside the helper; all exceptions
/// caught and mapped to [ControlFailed] — one request never kills the
/// helper).
LinuxControlResult executeLinuxControlCall(LinuxControlCall call) {
  try {
    return switch (call) {
      ControlOpen(:final bus, :final devnum) => _executeOpen(bus, devnum),
      ControlClaim(
        :final fd,
        :final interfaceNumber,
        :final detachKernelDriver,
      ) =>
        _executeClaim(fd, interfaceNumber, detachKernelDriver),
      ControlReleaseInterface(:final fd, :final interfaceNumber) =>
        _executeReleaseInterface(fd, interfaceNumber),
      ControlSetInterface(
        :final fd,
        :final interfaceNumber,
        :final alternateSetting,
      ) =>
        _executeSetInterface(fd, interfaceNumber, alternateSetting),
      ControlClearHalt(:final fd, :final endpointAddress) => _executeClearHalt(
        fd,
        endpointAddress,
      ),
      ControlReset(:final fd) => _executeReset(fd),
      ControlSetConfiguration(:final fd, :final configurationValue) =>
        _executeSetConfiguration(fd, configurationValue),
      ControlDetachKernelDriver(:final fd, :final interfaceNumber) =>
        _executeDriverIoctl(fd, interfaceNumber, usbdevfsDisconnect),
      ControlAttachKernelDriver(:final fd, :final interfaceNumber) =>
        _executeDriverIoctl(fd, interfaceNumber, usbdevfsConnect),
      ControlClose(:final fd) => _executeClose(fd),
    };
  } on UsbException catch (e) {
    return ControlFailed(error: e);
  } catch (e) {
    // FFI-level disaster (static defense): fold into Unknown — arbitrary
    // exception objects must not cross isolates.
    return ControlFailed(
      error: UsbUnknownException(
        'dusb: control-plane helper execution failed: $e',
      ),
    );
  }
}

/// Open chain. The node open is the existence check: after unplug or
/// re-enumeration the devtmpfs node is gone → ENOENT → Disconnected.
LinuxControlResult _executeOpen(int bus, int devnum) {
  final fd = usbfsOpenDeviceNode(bus, devnum); // Disconnected / Permission
  // One probe at assembly (fd fresh, constant afterwards): the MMAP bit
  // routes pool slots to mmap DMA. Probe failure (-ENODEV race) → 0.
  final caps = usbfsCapabilities(fd) ?? 0;
  // Descriptor blob piggyback read (kernel cache, zero device round trips).
  // Read failure (-ENODEV race) reaps the fd here then rethrows — no leak.
  try {
    return ControlOpened(
      fd: fd,
      capabilities: caps,
      descriptors: usbfsReadDescriptorBlob(fd),
    );
  } catch (_) {
    usbfsClose(fd);
    rethrow;
  }
}

/// Plain claim: `USBDEVFS_CLAIMINTERFACE`. The arg is a **pointer to the
/// u32 interface number** (the kernel copy_from_user's 4 bytes); passing
/// the number itself as the address = EFAULT.
LinuxControlResult _claimPlain(int fd, int interfaceNumber) {
  final arg = calloc<Uint32>();
  try {
    arg.value = interfaceNumber;
    final r = usbfsIoctl(fd, usbdevfsClaimInterface, arg.cast<Void>());
    if (r < 0) {
      throw mapClaimErrno(
        currentErrno(),
        'claim of interface $interfaceNumber (CLAIMINTERFACE)',
      );
    }
    return const ControlVoidDone();
  } finally {
    calloc.free(arg);
  }
}

/// Atomic claim: `USBDEVFS_DISCONNECT_CLAIM` (EXCEPT_DRIVER + "usbfs") —
/// one ioctl kicks the kernel driver and claims, with no gap window.
LinuxControlResult _claimAtomic(int fd, int interfaceNumber) {
  final dc = calloc<UsbdevfsDisconnectClaim>();
  try {
    dc.ref
      ..interfaceNumber = interfaceNumber
      ..flags = disconnectClaimExceptDriver;
    // The driver array (u8[256] @ offset 8) gets "usbfs\0" — dart:ffi Array
    // has no element access, write through a byte view.
    final view = dc.cast<Uint8>().asTypedList(
      sizeOf<UsbdevfsDisconnectClaim>(),
    );
    view.fillRange(8, 264, 0); // NUL-padded base
    view.setRange(8, 13, 'usbfs'.codeUnits);
    final r = usbfsIoctl(fd, usbdevfsDisconnectClaim, dc.cast<Void>());
    if (r < 0) {
      throw mapClaimErrno(
        currentErrno(),
        'detachAndClaim of interface $interfaceNumber (DISCONNECT_CLAIM)',
      );
    }
    return const ControlVoidDone();
  } finally {
    calloc.free(dc);
  }
}

LinuxControlResult _executeClaim(
  int fd,
  int interfaceNumber,
  bool detachKernelDriver,
) => detachKernelDriver
    ? _claimAtomic(fd, interfaceNumber)
    : _claimPlain(fd, interfaceNumber);

/// Interface teardown: `RELEASEINTERFACE` (arg form as claim — pointer to
/// the interface number). Errors ignored: close(fd) auto-releasing all
/// claims is the final backstop, and the fire-and-forget shape has nowhere
/// to throw anyway.
LinuxControlResult _executeReleaseInterface(int fd, int interfaceNumber) {
  final arg = calloc<Uint32>();
  try {
    arg.value = interfaceNumber;
    usbfsIoctl(fd, usbdevfsReleaseInterface, arg.cast<Void>());
    return const ControlVoidDone();
  } finally {
    calloc.free(arg);
  }
}

/// Alt-setting switch: `SETINTERFACE`.
LinuxControlResult _executeSetInterface(
  int fd,
  int interfaceNumber,
  int alternateSetting,
) {
  final si = calloc<UsbdevfsSetinterface>();
  try {
    si.ref
      ..interfaceNumber = interfaceNumber
      ..altsetting = alternateSetting;
    if (usbfsIoctl(fd, usbdevfsSetInterface, si.cast<Void>()) < 0) {
      throw mapSetInterfaceErrno(
        currentErrno(),
        'setAltSetting(interface $interfaceNumber → $alternateSetting)',
      );
    }
    return const ControlVoidDone();
  } finally {
    calloc.free(si);
  }
}

/// Clear endpoint STALL: `CLEAR_HALT` (arg form as the CLAIMINTERFACE
/// family — pointer to the u32 endpoint address; by value = EFAULT).
LinuxControlResult _executeClearHalt(int fd, int endpointAddress) {
  final arg = calloc<Uint32>();
  try {
    arg.value = endpointAddress;
    if (usbfsIoctl(fd, usbdevfsClearHalt, arg.cast<Void>()) < 0) {
      throw mapClearHaltErrno(
        currentErrno(),
        'clearHalt(endpoint 0x${endpointAddress.toRadixString(16)})',
      );
    }
    return const ControlVoidDone();
  } finally {
    calloc.free(arg);
  }
}

/// Reset: `USBDEVFS_RESET` (in-place — fd stays open, kernel object alive,
/// devnum unchanged; macOS ReEnumerate destroys and recreates instead).
LinuxControlResult _executeReset(int fd) {
  if (usbfsIoctl(fd, usbdevfsReset, nullptr) < 0) {
    throw mapResetErrno(currentErrno(), 'reset(USBDEVFS_RESET)');
  }
  return const ControlVoidDone();
}

/// setConfiguration: `SET_CONFIGURATION` (arg form as the claim family —
/// pointer to the u32 configuration value). Library-state prechecks run
/// owner-side; other-process / kernel holdings surface via errno mapping.
LinuxControlResult _executeSetConfiguration(int fd, int configurationValue) {
  final arg = calloc<Uint32>();
  try {
    arg.value = configurationValue;
    if (usbfsIoctl(fd, usbdevfsSetConfiguration, arg.cast<Void>()) < 0) {
      throw mapSetConfigErrno(
        currentErrno(),
        'setConfiguration($configurationValue)',
      );
    }
    return const ControlVoidDone();
  } finally {
    calloc.free(arg);
  }
}

/// Kernel-driver family: `USBDEVFS_IOCTL` forwarding `DISCONNECT` /
/// `CONNECT`. Null = success (including idempotent ENODATA / EBUSY).
LinuxControlResult _executeDriverIoctl(
  int fd,
  int interfaceNumber,
  int ioctlCode,
) {
  final msg = calloc<UsbdevfsIoctlMsg>();
  try {
    msg.ref
      ..interfaceNumber = interfaceNumber
      ..ioctlCode = ioctlCode
      ..data = nullptr;
    if (usbfsIoctl(fd, usbdevfsIoctl, msg.cast<Void>()) < 0) {
      final errno = currentErrno();
      final what =
          '${ioctlCode == usbdevfsDisconnect ? 'detach' : 'attach'}'
          'KernelDriver(interface $interfaceNumber)';
      final mapped = ioctlCode == usbdevfsDisconnect
          ? mapDetachErrno(errno, what)
          : mapAttachErrno(errno, what);
      if (mapped != null) throw mapped;
    }
    return const ControlVoidDone();
  } finally {
    calloc.free(msg);
  }
}

/// Device teardown: close(fd) (destroy_all_async kills the fd's URBs and
/// releases its claims — no reaper afterwards). close(2) failures are
/// ignorable (EBADF = already closed).
LinuxControlResult _executeClose(int fd) {
  usbfsClose(fd);
  return const ControlVoidDone();
}

// ---------------------------------------------------------------------------
// Helper isolate main and host
// ---------------------------------------------------------------------------

/// Handshake (helper → owning): the request port (first message).
final class _ControlHandshake {
  const _ControlHandshake(this.requestPort);
  final SendPort requestPort;
}

/// Park instruction (owning → helper; FIFO tail — earlier requests first).
final class _ControlStopCall {
  const _ControlStopCall();
}

/// Helper exit receipt (helper → owning; observability of the natural exit).
final class _ControlHelperExited {
  const _ControlHelperExited();
}

/// Sequenced reply envelope (the executor produces unsequenced results).
final class _ControlReply {
  const _ControlReply(this.seq, this.result);
  final int seq;
  final LinuxControlResult result;
}

/// Helper isolate main: a plain Dart message loop (contrast the poll-source
/// model of [linux_pump.dart]). Each request runs its FFI sequence
/// synchronously (blocking stays on this thread).
void _controlHelperMain(SendPort toOwner) {
  final fromOwner = ReceivePort();
  toOwner.send(_ControlHandshake(fromOwner.sendPort));
  fromOwner.listen((message) {
    if (message is _ControlStopCall) {
      fromOwner.close(); // event loop drains → the isolate exits
      toOwner.send(const _ControlHelperExited());
      return;
    }
    if (message is (int, LinuxControlCall)) {
      toOwner.send(
        _ControlReply(message.$1, executeLinuxControlCall(message.$2)),
      );
    }
  });
}

/// Response-dispatch callback signature (helper → host: seq + result).
typedef LinuxControlResultHandler =
    void Function(int seq, LinuxControlResult result);

// The helper-member and spawner seams are the engine generics
// `ControlHelperFace<Call, Result>` / `ControlHelperSpawner<Call, Result>`
// (control_plane_engine.dart); consumed here concretely typed.

/// Helper member (owning side; one lifecycle, spawn to park; counting
/// lives in the engine queue, assembled by [LinuxControlHost]).
final class LinuxControlHelper
    implements ControlHelperFace<LinuxControlCall, LinuxControlResult> {
  LinuxControlHelper._(this._onResult);

  final LinuxControlResultHandler _onResult;

  final Completer<void> _ready = Completer<void>();
  late final ReceivePort _fromHelper;
  SendPort? _toHelper;

  bool _failed = false;
  bool _exited = false;

  /// Readiness Future (error-completed on spawn / startup failure).
  @override
  Future<void> get ready => _ready.future;

  @override
  bool get isReady => _ready.isCompleted;

  /// Exit receipt already arrived (test surface — parking observation).
  @visibleForTesting
  bool get exitedForTesting => _exited;

  /// Spawn the helper and wire response dispatch (the spawner seam).
  static LinuxControlHelper spawn(
    LinuxControlResultHandler onResult,
    String debugName,
  ) {
    final helper = LinuxControlHelper._(onResult);
    final fromHelper = ReceivePort();
    helper._fromHelper = fromHelper;
    fromHelper.listen(helper._onMessage);
    Isolate.spawn(
      _controlHelperMain,
      fromHelper.sendPort,
      debugName: debugName,
    ).then(
      (_) {},
      onError: (Object e) {
        // Spawn itself failed (resource exhaustion): complete-unready with
        // an error — the host finalizes queued requests; no auto-respawn.
        helper._fail(StateError('dusb: control-plane helper spawn failed: $e'));
      },
    );
    return helper;
  }

  void _onMessage(Object? message) {
    if (message is _ControlHandshake) {
      _toHelper = message.requestPort;
      if (!_ready.isCompleted) _ready.complete();
      return;
    }
    if (message is _ControlReply) {
      _onResult(message.seq, message.result);
      return;
    }
    if (message is _ControlHelperExited) {
      _exited = true;
      _fromHelper.close();
      return;
    }
  }

  void _fail(Object error) {
    if (_failed) return;
    _failed = true;
    if (!_ready.isCompleted) _ready.completeError(error);
    _fromHelper.close();
  }

  /// Send a request (once ready; sequence numbers assigned by the host).
  @override
  void send(int seq, LinuxControlCall call) {
    _toHelper!.send((seq, call));
  }

  /// Park the helper (shared by count-to-zero and forced teardown; lands
  /// at the FIFO tail, after all earlier requests).
  @override
  void stop() {
    _toHelper?.send(const _ControlStopCall());
  }
}

/// Control-plane channel seam: backend handles ↔ executor. Real shape =
/// [LinuxControlHost] (helper round trips); test shape = an in-process
/// scripted channel injected via the [LinuxBackend] constructor.
abstract interface class LinuxControlPlane {
  /// Execute one control-plane call. The result always arrives (success or
  /// [ControlFailed]; channel death → ControlFailed(Unknown)).
  Future<LinuxControlResult> call(LinuxControlCall call);

  /// Forced teardown (resetBackend): park the helper + fail queued/in-flight.
  void dispose();
}

/// Control-plane queue: mechanics (seq reconciliation / outbox send-order
/// preservation / in-flight-count parking / idle eviction / teardown
/// notExecuted branches) live in the engine's `ControlPlaneQueue` — the
/// single source of truth. This class is a thin platform adapter (the
/// helper spawner seam, injectable for tests, plus the failure factory).
final class LinuxControlQueue {
  LinuxControlQueue({
    String debugName = 'dusb-linux-control',
    void Function()? onIdle,
    ControlHelperSpawner<LinuxControlCall, LinuxControlResult>? spawner,
  }) : _engine = ControlPlaneQueue<LinuxControlCall, LinuxControlResult>(
         spawner ?? LinuxControlHelper.spawn,
         _queueFailure,
         debugName: debugName,
         onIdle: onIdle,
       );

  final ControlPlaneQueue<LinuxControlCall, LinuxControlResult> _engine;

  /// Failure-carrier factory for channel death / forced teardown (the
  /// engine passes the message in; the carrier is this side's [ControlFailed]
  /// family). The notExecuted consumer decides fd reaping on the handle
  /// side — close did not happen, so the teardown enqueuer must not assume
  /// it did.
  static LinuxControlResult _queueFailure(
    String message, {
    required bool notExecuted,
  }) => ControlFailed(
    error: UsbUnknownException(message),
    notExecuted: notExecuted,
  );

  Future<LinuxControlResult> call(LinuxControlCall call) => _engine.call(call);

  /// Forced teardown (host dispose / resetBackend; semantics in the engine).
  void dispose() => _engine.dispose();

  /// Active helper (test surface — parking observation; only the real
  /// [LinuxControlHelper] generation exposes the exit face).
  @visibleForTesting
  LinuxControlHelper? get helperForTesting {
    final helper = _engine.helper;
    return helper is LinuxControlHelper ? helper : null;
  }
}

/// Control-plane host (real shape): one bootstrap queue + an fd-keyed
/// device-shard table. Routing:
/// - `ControlOpen` → always bootstrap (no fd; node open + blob read are
///   fast FS calls that must not queue behind a wedged device).
/// - Other calls carry an fd → **fd-keyed device shard** (lazy spawn, park
///   on zero, evict): a hanging face (clearHalt real transfer / slow
///   reset) blocks only that fd's helper — no cross-device head-of-line
///   blocking (cross-device order was never a depended-on invariant).
/// - `ControlClose` conditional: a shard exists ⇔ the helper issued an
///   ioctl for that fd → shard route (FIFO keeps release→attach→close
///   ordered); no shard (transient open→ep0→close) → bootstrap.
/// Companions: idle eviction bounds table growth; failed-spawn tombstones
/// stay (onIdle guards !failed); callers re-lookup per [call], caching
/// nothing. fd reuse after eviction opens a fresh shard (the old helper
/// has drained; no overlap).
final class LinuxControlHost implements LinuxControlPlane {
  /// Constructor (test injection seam: [spawnerForTesting]; the fake helper
  /// is only touched by tests).
  LinuxControlHost({
    ControlHelperSpawner<LinuxControlCall, LinuxControlResult>?
    spawnerForTesting,
  }) : _spawner = spawnerForTesting;

  final ControlHelperSpawner<LinuxControlCall, LinuxControlResult>? _spawner;

  /// Bootstrap queue (outside the shard table): ControlOpen + shardless
  /// ControlClose.
  late final LinuxControlQueue _bootstrapQueue = LinuxControlQueue(
    spawner: _spawner,
  );

  /// fd → device-shard table (idle eviction; failed tombstones persist).
  final Map<int, LinuxControlQueue> _deviceQueues = {};

  bool _disposed = false;

  /// Dead channel for post-teardown [call] (notExecuted failure — same
  /// ControlFailed carrier as any post-teardown request).
  late final LinuxControlQueue _deadQueue = _makeDeadQueue();

  static LinuxControlQueue _makeDeadQueue() {
    final queue = LinuxControlQueue(debugName: 'dusb-linux-control-dead');
    queue.dispose();
    return queue;
  }

  /// fd routing (lazy shard): looked up per call, never cached — the
  /// structural premise that concurrent calls on one device share a shard.
  LinuxControlQueue _forDevice(int fd) {
    if (_disposed) return _deadQueue;
    return _deviceQueues.putIfAbsent(fd, () {
      // Evict self on count-zero (onIdle fires only on normal drain —
      // tombstones persist): bounds hot-plug table growth. Eviction only
      // at fully-idle → concurrent calls on one fd share the shard.
      return LinuxControlQueue(
        debugName: 'dusb-linux-control-fd$fd',
        onIdle: () => _deviceQueues.remove(fd),
        spawner: _spawner,
      );
    });
  }

  @override
  Future<LinuxControlResult> call(LinuxControlCall call) {
    if (_disposed) return _deadQueue.call(call);
    return switch (call) {
      ControlOpen() => _bootstrapQueue.call(call),
      ControlClose(:final fd) => (_deviceQueues[fd] ?? _bootstrapQueue).call(
        call,
      ),
      ControlClaim(:final fd) ||
      ControlReleaseInterface(:final fd) ||
      ControlSetInterface(:final fd) ||
      ControlClearHalt(:final fd) ||
      ControlReset(:final fd) ||
      ControlSetConfiguration(:final fd) ||
      ControlDetachKernelDriver(:final fd) ||
      ControlAttachKernelDriver(:final fd) => _forDevice(fd).call(call),
    };
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _bootstrapQueue.dispose();
    for (final queue in List.of(_deviceQueues.values)) {
      queue.dispose();
    }
    _deviceQueues.clear();
  }

  /// Bootstrap queue (test surface — routing / parking assertions).
  @visibleForTesting
  LinuxControlQueue get bootstrapQueueForTesting => _bootstrapQueue;

  /// Shard-table view (test surface — routing / eviction / tombstones).
  @visibleForTesting
  Map<int, LinuxControlQueue> get deviceQueuesForTesting => _deviceQueues;
}
