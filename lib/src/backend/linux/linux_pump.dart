/// Linux event pump: a dedicated helper isolate blocking in `poll(2)`.
///
/// While blocked in FFI `poll` the pump isolate's event loop does not run,
/// so control commands travel over a wake pipe (self-pipe trick; the 8-byte
/// frame is opcode u32 LE + fd u32 LE, atomic within PIPE_BUF). Completions
/// are always delivered as events on the owning isolate.
///
/// A device fd requests POLLOUT when a completed URB is ready to reap (do
/// NOT copy libusb's old POLLIN), and only if the fd is open for writing
/// (hence O_RDWR). POLLHUP / POLLERR / POLLNVAL are always reported. Unlike
/// macOS there is no readiness gate: SUBMITURB does not depend on the pump
/// — completions wait in the kernel's completed queue, so submissions may
/// proceed before the pump finishes spawning.
///
/// Lifecycle: lazy spawn (first submit), resident until process exit; the
/// only teardown is [LinuxEventPump.stop] (resetBackend). The pump never
/// closes device fds; both wake-pipe ends are closed on its exit.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'linux_hotplug.dart';
import 'linux_usbfs.dart';

/// Command-frame opcodes: register / unregister device fd, stop the pump.
const int _cmdRegister = 1;
const int _cmdUnregister = 2;
const int _cmdShutdown = 3;

/// Register / unregister a netlink uevent fd in the pump's poll set
/// (POLLIN event bit).
const int _cmdWatchNetlink = 4;
const int _cmdUnwatchNetlink = 5;

/// Uevent message buffer capacity (8KB, above the kernel env cap of 2048
/// + header); shared with the [_drainUevents] recvfrom read length.
const int ueventBufCapacity = 8192;

/// Pump → owning isolate readiness handshake (pure data — fd numbers
/// cross isolates freely: the process shares one fd table).
final class _PumpReady {
  const _PumpReady(this.wakeWriteFd);

  /// Wake-pipe write end (owner-held command channel entry; closed by the
  /// pump on exit — a later owner write fails EBADF, revealing pump death).
  final int wakeWriteFd;
}

/// Pump → owning isolate reap message (one completed URB; URB memory is
/// owner-owned — the pump reads usercontext / status / actualLength only).
final class _PumpReap {
  const _PumpReap(
    this.fd,
    this.urbAddress,
    this.transferId,
    this.status,
    this.actualLength,
  );

  /// Reaping device fd — owner-side reconciliation (a record with a
  /// mismatched fd is dropped: guards fd-number reuse).
  final int fd;

  /// URB struct address (owner reaps and frees it — kernel handed it back).
  final int urbAddress;

  /// `urb.usercontext` (transferId filled at submit — reconciliation key).
  final int transferId;

  /// `urb.status` (0 = success; negative errno — mapped owner-side).
  final int status;

  /// `urb.actualLength` (bytes received on IN / ACKed on OUT).
  final int actualLength;
}

/// Pump → owner: one filtered device-level uevent (netlink fd + structured
/// payload; parsing and filtering already done pump-side).
final class _PumpUevent {
  const _PumpUevent(this.fd, this.uevent);

  /// Source netlink fd — the owner routes to the matching watch (each
  /// subscription holds its own socket; resets and stops address by fd).
  final int fd;
  final KobjectUevent uevent;
}

/// Pump → owner: ENOBUFS detected on the uevent channel (socket buffer
/// overflow; the kernel dropped uevents, no retransmit). The owner reports
/// [BackendWatchInvalidated] for that watch; the socket stays alive.
final class _PumpWatchReset {
  const _PumpWatchReset(this.fd);
  final int fd;
}

/// Pump → owner: device fd removal notice (POLLERR/POLLHUP once reaps are
/// drained, or -ENODEV on reap) — the fd leg of the disconnect fan-in; the
/// owner confirms (fd-reuse defense) before emitting [BackendDeviceLeft].
final class _PumpDeviceGone {
  const _PumpDeviceGone(this.fd);
  final int fd;
}

/// Pump isolate main: build the wake pipe → report ready (with the write
/// end) → bounded-slice poll loop over wake + device fds, handling
/// register / unregister / shutdown commands and reaping URBs on POLLOUT.
void _pumpMain(SendPort toOwner) {
  // calloc blocks are freed in try/finally; pipe fds are closed by the pump
  // on exit (normal and failure paths both reach the finally).
  final pipeFds = calloc<Int32>(2);
  Pointer<Pollfd> pollArray = nullptr;
  Pointer<Uint8> cmdBuf = nullptr;
  Pointer<Pointer<Void>> reapSlot = nullptr;
  Pointer<Uint8> ueventBuf = nullptr;
  Pointer<SockaddrNl> ueventSrc = nullptr;
  Pointer<Uint32> ueventSrcLen = nullptr;
  var wakeRead = -1;
  var wakeWrite = -1;
  try {
    if (usbfsPipe2(pipeFds, pipeCloexec) != 0) {
      toOwner.send('dusb-pump-failed: pipe2 errno ${currentErrno()}');
      return;
    }
    wakeRead = pipeFds[0];
    wakeWrite = pipeFds[1];

    // Poll set: wake read end (POLLIN) + device fds (POLLOUT) + netlink
    // fds (POLLIN). Initial capacity 9 (wake + 8), doubling when full.
    var capacity = 9;
    pollArray = calloc<Pollfd>(capacity);
    cmdBuf = calloc<Uint8>(8);
    reapSlot = calloc<Pointer<Void>>();
    // Uevent buffer (length = [ueventBufCapacity], the single constant both
    // the allocation and the recvfrom read length use) plus the recvfrom
    // source slot consumed by peer validation.
    ueventBuf = calloc<Uint8>(ueventBufCapacity);
    ueventSrc = calloc<SockaddrNl>();
    ueventSrcLen = calloc<Uint32>();
    final deviceFds = <int>[];
    final netlinkFds = <int>[];

    toOwner.send(_PumpReady(wakeWrite));

    while (true) {
      if (deviceFds.length + netlinkFds.length + 1 > capacity) {
        // The poll array is rebuilt every iteration — growth needs no copy
        // of old contents.
        calloc.free(pollArray);
        capacity *= 2;
        pollArray = calloc<Pollfd>(capacity);
      }
      pollArray[0]
        ..fd = wakeRead
        ..events = pollIn
        ..revents = 0;
      for (var i = 0; i < deviceFds.length; i++) {
        pollArray[i + 1]
          ..fd = deviceFds[i]
          ..events = pollOut
          ..revents = 0;
      }
      final netlinkBase = deviceFds.length + 1;
      for (var i = 0; i < netlinkFds.length; i++) {
        pollArray[netlinkBase + i]
          ..fd = netlinkFds[i]
          ..events = pollIn
          ..revents = 0;
      }
      // Bounded poll timeout instead of -1: parking forever in blocking FFI
      // wedges VM shutdown — a bounded-slice loop is the only working shape
      // (same family as the macOS RunInMode slices). Events wake
      // immediately; the slice only yields back to Dart periodically.
      final ready = usbfsPoll(
        pollArray,
        deviceFds.length + netlinkFds.length + 1,
        100,
      );
      if (ready < 0) {
        final errno = currentErrno();
        if (errno == eintr) continue;
        toOwner.send('dusb-pump-failed: poll errno $errno');
        return;
      }

      // Wake pipe: one command frame per read (8B frame, always whole).
      if (pollArray[0].revents & (pollIn | pollHup) != 0) {
        final n = usbfsRead(wakeRead, cmdBuf, 8);
        if (n == 0) return; // EOF: the owner closed its write end = stop
        if (n < 0) {
          final errno = currentErrno();
          if (errno == eintr) continue;
          toOwner.send('dusb-pump-failed: read errno $errno');
          return;
        }
        final opcode =
            cmdBuf[0] |
            (cmdBuf[1] << 8) |
            (cmdBuf[2] << 16) |
            (cmdBuf[3] << 24);
        final fd =
            cmdBuf[4] |
            (cmdBuf[5] << 8) |
            (cmdBuf[6] << 16) |
            (cmdBuf[7] << 24);
        switch (opcode) {
          case _cmdRegister:
            deviceFds.add(fd);
          case _cmdUnregister:
            deviceFds.remove(fd);
          case _cmdWatchNetlink:
            if (!netlinkFds.contains(fd)) netlinkFds.add(fd);
          case _cmdUnwatchNetlink:
            netlinkFds.remove(fd);
          case _cmdShutdown:
            return;
        }
        continue; // re-poll after a command (the fd set changed)
      }

      // Device fds: reap on POLLOUT; remove after draining on HUP/ERR/NVAL
      // (in-flight IO on disconnect completes with -ENODEV first — POLLHUP
      // must not skip reaping; removal stops poll spinning). Removal emits
      // the gone notice (the fd signal of the disconnect fan-in).
      for (var i = deviceFds.length - 1; i >= 0; i--) {
        final revents = pollArray[i + 1].revents;
        if (revents == 0) continue;
        final fd = deviceFds[i];
        final gone =
            _reapDry(fd, toOwner, reapSlot) ||
            revents & (pollHup | pollErr | pollNval) != 0;
        if (gone) {
          deviceFds.removeAt(i);
          toOwner.send(_PumpDeviceGone(fd));
        }
      }

      // Netlink fds: drain uevents on POLLIN (ENOBUFS → reset notice);
      // HUP/ERR removal is defensive (never reached on a healthy socket).
      for (var i = netlinkFds.length - 1; i >= 0; i--) {
        final revents = pollArray[netlinkBase + i].revents;
        if (revents == 0) continue;
        if (revents & (pollHup | pollErr | pollNval) != 0) {
          netlinkFds.removeAt(i);
          continue;
        }
        if (revents & pollIn != 0) {
          _drainUevents(
            netlinkFds[i],
            toOwner,
            ueventBuf,
            ueventSrc,
            ueventSrcLen,
          );
        }
      }
    }
  } catch (e) {
    toOwner.send('dusb-pump-failed: $e');
  } finally {
    calloc.free(pipeFds);
    if (pollArray != nullptr) calloc.free(pollArray);
    if (cmdBuf != nullptr) calloc.free(cmdBuf);
    if (reapSlot != nullptr) calloc.free(reapSlot);
    if (ueventBuf != nullptr) calloc.free(ueventBuf);
    if (ueventSrc != nullptr) calloc.free(ueventSrc);
    if (ueventSrcLen != nullptr) calloc.free(ueventSrcLen);
    // Both wake ends are closed by the pump on exit; a not-yet-stopped
    // owner writing afterwards fails — the pump-dead defense.
    if (wakeRead >= 0) usbfsClose(wakeRead);
    if (wakeWrite >= 0) usbfsClose(wakeWrite);
  }
}

/// Reap via REAPURBNDELAY until dry, reporting one `_PumpReap` each.
/// Returns true = device gone and queue drained (-ENODEV — triggers
/// removal); normal dry (-EAGAIN) returns false. Other errnos (EFAULT
/// etc.) are treated as dry, avoiding an infinite pump loop.
bool _reapDry(int fd, SendPort toOwner, Pointer<Pointer<Void>> reapSlot) {
  while (true) {
    final r = usbfsIoctl(fd, usbdevfsReapUrbNdelay, reapSlot.cast());
    if (r < 0) {
      final errno = currentErrno();
      if (errno == enodev) return true;
      if (errno == eagain) return false; // dry: completed queue empty
      return false; // other errno (EFAULT etc.): treat as dry, avoid a loop
    }
    final urb = reapSlot.value.cast<UsbdevfsUrb>();
    toOwner.send(
      _PumpReap(
        fd,
        urb.address,
        urb.ref.usercontext.address,
        urb.ref.status,
        urb.ref.actualLength,
      ),
    );
  }
}

/// Drain a netlink fd (recvfrom until EAGAIN): peer validation (reject
/// user-space unicast) + group-1 parsing/filtering → one `_PumpUevent`
/// each. ENOBUFS = the kernel dropped uevents without retransmitting —
/// report `_PumpWatchReset` and keep reading (drop-and-resync).
void _drainUevents(
  int fd,
  SendPort toOwner,
  Pointer<Uint8> buf,
  Pointer<SockaddrNl> src,
  Pointer<Uint32> srcLen,
) {
  while (true) {
    srcLen.value = sizeOf<SockaddrNl>();
    final n = netlinkRecvfrom(fd, buf, ueventBufCapacity, src, srcLen);
    if (n < 0) {
      final errno = currentErrno();
      if (errno == eagain) return; // drained
      if (errno == eintr) continue;
      if (errno == enobufs) {
        // Full-reset signal — the socket stays alive, keep draining.
        toOwner.send(_PumpWatchReset(fd));
        continue;
      }
      // EBADF etc. (a POLLIN racing with stop): leave quietly.
      return;
    }
    if (!isKernelUeventSource(src.ref.pid, src.ref.groups)) continue; // forged
    final ue = parseKobjectUeventBytes(buf.asTypedList(n));
    if (ue != null) toOwner.send(_PumpUevent(fd, ue));
  }
}

/// Event pump handle (owning-isolate side; unique per active backend).
final class LinuxEventPump {
  LinuxEventPump._(
    this._onReap,
    this._onUevent,
    this._onWatchReset,
    this._onDeviceGone,
    this.onPumpDead,
  );

  /// Reap dispatch (called on the owning event loop; reconciliation and
  /// URB reaping belong to the backend).
  final void Function(
    int fd,
    int urbAddress,
    int transferId,
    int status,
    int actualLength,
  )
  _onReap;

  /// Uevent dispatch (routed by netlink fd to the matching watch; injected).
  final void Function(int fd, KobjectUevent uevent) _onUevent;

  /// Watch-channel reset dispatch (ENOBUFS; routed by fd; injected).
  final void Function(int fd) _onWatchReset;

  /// Device-fd removal dispatch (fd signal of disconnect fan-in; injected).
  final void Function(int fd) _onDeviceGone;

  final Completer<void> _ready = Completer<void>();
  late final ReceivePort _fromPump;

  /// Commands queued before readiness (owner-side list, flushed on ready).
  /// Unlike macOS there is no submission gate: queueing only covers the
  /// spawn handshake window, then the kernel pipe buffer takes over.
  final List<(int, int)> _pendingCommands = [];

  /// Wake-pipe write end (non-null once ready).
  int? _wakeWriteFd;

  bool _stopped = false;

  /// Pump-dead flag (spawn failure / crash — basis of the submit defense).
  bool _dead = false;

  /// Pump-death notice (spawn failure / crash / unexpected isolate exit —
  /// backend-injected: with no reaper left, in-flight IO is batch-finalized).
  final void Function() onPumpDead;

  /// Readiness Future (completes with an error if spawn fails).
  Future<void> get ready => _ready.future;

  bool get isReady => _ready.isCompleted;

  bool get isDead => _dead;

  /// Spawn the pump and wire the reap dispatch. Idempotence is the
  /// caller's job (LinuxBackend holds the single instance). [onPumpDead]:
  /// one-shot death notice (not a stop teardown) triggering the never-hang
  /// fallback.
  static LinuxEventPump spawn(
    void Function(
      int fd,
      int urbAddress,
      int transferId,
      int status,
      int actualLength,
    )
    onReap, {
    required void Function(int fd, KobjectUevent uevent) onUevent,
    required void Function(int fd) onWatchReset,
    required void Function(int fd) onDeviceGone,
    required void Function() onPumpDead,
  }) {
    final pump = LinuxEventPump._(
      onReap,
      onUevent,
      onWatchReset,
      onDeviceGone,
      onPumpDead,
    );
    final fromPump = ReceivePort();
    pump._fromPump = fromPump;
    fromPump.listen(
      (message) {
        pump._onMessage(message);
      },
      // Unexpected isolate exit (crashed before sending a failed message)
      // — the port-closed onDone is the last death signal (the stop path
      // has already closed this port, never reaching here).
      onDone: pump._markDead,
    );
    Isolate.spawn(_pumpMain, fromPump.sendPort, debugName: 'dusb-usbfs').then(
      (_) {},
      onError: (Object e) {
        pump._markDead();
        if (!pump._ready.isCompleted) {
          pump._ready.completeError(
            StateError('dusb: usbfs pump spawn failed: $e'),
          );
        }
        fromPump.close();
      },
    );
    return pump;
  }

  /// One-shot pump-death flag + notice (idempotent; a stop teardown is
  /// not death). Disaster fallback: no reaper remains, in-flight IO
  /// batch-fails as other — never hangs.
  void _markDead() {
    if (_stopped || _dead) return;
    _dead = true;
    onPumpDead();
  }

  void _onMessage(Object? message) {
    switch (message) {
      case _PumpReady ready:
        _wakeWriteFd = ready.wakeWriteFd;
        if (!_ready.isCompleted) _ready.complete();
        final pending = List.of(_pendingCommands);
        _pendingCommands.clear();
        for (final (opcode, fd) in pending) {
          _writeCommand(opcode, fd);
        }
      case _PumpReap reap:
        if (!_stopped) {
          _onReap(
            reap.fd,
            reap.urbAddress,
            reap.transferId,
            reap.status,
            reap.actualLength,
          );
        }
      case _PumpUevent event:
        if (!_stopped) _onUevent(event.fd, event.uevent);
      case _PumpWatchReset reset:
        if (!_stopped) _onWatchReset(reset.fd);
      case _PumpDeviceGone gone:
        if (!_stopped) _onDeviceGone(gone.fd);
      case String text:
        // 'dusb-pump-failed: …' = the pump main failed to start or
        // crashed — complete-unready with an error, or mark dead if
        // already ready (no reaper remains for in-flight URBs).
        if (text.startsWith('dusb-pump-failed')) {
          _markDead();
          if (!_ready.isCompleted) {
            _ready.completeError(
              StateError('dusb: usbfs pump startup failed: $text'),
            );
          }
        }
    }
  }

  /// Register a device fd (queued until ready — see [_pendingCommands]).
  void registerFd(int fd) => _writeCommand(_cmdRegister, fd);

  /// Unregister a device fd (before close — guards fd-number reuse; any
  /// queued register for it is dropped too).
  void unregisterFd(int fd) {
    _pendingCommands.removeWhere(
      (cmd) => cmd.$1 == _cmdRegister && cmd.$2 == fd,
    );
    _writeCommand(_cmdUnregister, fd);
  }

  /// Register a netlink uevent fd in the pump's poll set (idempotent
  /// pump-side — re-registering the same fd takes no extra slot). The fd
  /// belongs to the watch registrar (stop unregisters before close; the
  /// pump never closes it).
  void watchNetlink(int fd) => _writeCommand(_cmdWatchNetlink, fd);

  /// Unregister a netlink fd (watch teardown; in-flight uevents still
  /// arrive and are ignored via the missing fd-table entry).
  void unwatchNetlink(int fd) {
    _pendingCommands.removeWhere(
      (cmd) => cmd.$1 == _cmdWatchNetlink && cmd.$2 == fd,
    );
    _writeCommand(_cmdUnwatchNetlink, fd);
  }

  /// Stop the pump (resetBackend only; production stays resident). No
  /// commands after (the write end may be dead); late reaps are swallowed.
  void stop() {
    if (_stopped) return;
    _stopped = true;
    _pendingCommands.clear();
    final wake = _wakeWriteFd;
    if (wake != null) {
      final buf = calloc<Uint8>(8);
      try {
        _frame(buf, _cmdShutdown, 0);
        usbfsWrite(wake, buf, 8); // failure ignored (pump already gone)
      } finally {
        calloc.free(buf);
      }
    }
    _fromPump.close();
  }

  void _writeCommand(int opcode, int fd) {
    if (_stopped) return;
    final wake = _wakeWriteFd;
    if (wake == null) {
      _pendingCommands.add((opcode, fd));
      return;
    }
    final buf = calloc<Uint8>(8);
    try {
      _frame(buf, opcode, fd);
      if (usbfsWrite(wake, buf, 8) < 0) {
        // Write failure = the pump's read end is already closed (exit /
        // death). Mark dead + notify — the never-hang fallback (a failed
        // unregister command is harmless).
        _markDead();
      }
    } finally {
      calloc.free(buf);
    }
  }
}

/// Command frame: opcode u32 LE + fd u32 LE ([cmdBuf] needs 8 bytes).
void _frame(Pointer<Uint8> cmdBuf, int opcode, int fd) {
  cmdBuf[0] = opcode & 0xff;
  cmdBuf[1] = (opcode >> 8) & 0xff;
  cmdBuf[2] = (opcode >> 16) & 0xff;
  cmdBuf[3] = (opcode >> 24) & 0xff;
  cmdBuf[4] = fd & 0xff;
  cmdBuf[5] = (fd >> 8) & 0xff;
  cmdBuf[6] = (fd >> 16) & 0xff;
  cmdBuf[7] = (fd >> 24) & 0xff;
}
