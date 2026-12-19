/// Linux real backend: sysfs enumeration + usbfs node open, the URB
/// transfer lane (poll pump + in-flight reconciliation), hotplug (netlink
/// group 1 + the fd-side disconnect signal), and the control-plane helper
/// host with the invalidation deferred-reap queue.
///
/// Enumeration has no permission gate (sysfs attributes are world-
/// readable); permission denial surfaces at open (the root-owned
/// `/dev/bus/usb` nodes — ordinary users need a udev rule or root).
///
/// In-flight reconciliation: keyed by transferId (the library core's
/// registry key, monotonically unique per process — reconciling by address
/// would break under calloc reuse). URB structs are allocated and freed by
/// this layer:
/// - normal reap finalization → freed;
/// - finalizeIo synthetic finalization → moved to the abandoned set
///   **not freed** (the kernel still holds the raw pointer — URBs killed
///   by close/release still surface from REAP; the DISCARDURB race); the
///   late real reap collects them;
/// - handle dispose (after close(fd)'s destroy_all_async) → abandoned
///   remnants reaped at once (no reaper afterwards).
library;

import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../../backend.dart';
import '../../descriptors.dart';
import '../../exceptions.dart';
import '../../transfer.dart';
import 'linux_control_plane.dart';
import 'linux_device_handle.dart';
import 'linux_hotplug.dart';
import 'linux_pump.dart';
import 'linux_sysfs.dart';
import 'linux_usbfs.dart';

/// Linux hook of backend.dart's `_createPlatformBackend`.
UsbBackend createLinuxBackend() => LinuxBackend();

/// In-flight URB record (owner side; URB memory owned here — see library doc).
final class _PendingUrb {
  _PendingUrb({
    required this.fd,
    required this.interface,
    required this.urb,
    required this.onCompleted,
  });

  final int fd;
  final LinuxInterfaceHandle interface;
  final Pointer<UsbdevfsUrb> urb;
  final void Function(BackendTransferCompletion) onCompleted;
}

/// In-flight control URB record (owner side). Distinct from [_PendingUrb]:
/// completion callback shape (device-level `(status, lenDone, data,
/// error)`), timeout carrier (user-space Timer — URBs have no kernel
/// timeout), and buffer ownership (SETUP+data block moves with the record).
final class _PendingControlUrb {
  _PendingControlUrb({
    required this.fd,
    required this.handle,
    required this.origin,
    required this.urb,
    required this.buffer,
    required this.length,
    required this.isIn,
    required this.what,
    required this.onResult,
  });

  final int fd;
  final LinuxDeviceHandle handle;

  /// Interface-level origin (interface-forwarded tracking; null =
  /// device-level). Release finalization targets DISCARDURB by ownership.
  final LinuxInterfaceHandle? origin;

  final Pointer<UsbdevfsUrb> urb;

  /// SETUP 8B + data block (**ownership moves with the record**; freed at
  /// the real reap / abandoned reaping / submit failure. The kernel holds
  /// the raw pointer — synthetic finalization defers the free).
  final Pointer<Uint8> buffer;

  /// Data-stage byte bound (IN copy-out clamp; actual_length counts data only).
  final int length;

  /// Direction (IN success copies out inside the reap before free).
  final bool isIn;

  /// Failure-message context (assembled by the submitter).
  final String what;

  /// Completion delivery (owning event loop): real reap `(status, lenDone,
  /// data?, null)` (status 0 = success, data = IN copy-out) / failure
  /// `(status, lenDone, null, error)` / synthetic `(null, 0, null, error)`.
  final void Function(
    int? status,
    int lenDone,
    Uint8List? data,
    UsbException? error,
  )
  onResult;

  /// User-space timeout Timer (null = no limit). Reap / synthetic paths
  /// cancel it (a late tick self-guards via the table).
  Timer? timer;

  /// Timeout flag: set when the Timer fires (before DISCARDURB); combined
  /// with the cancel-family reap to type the outcome (first wins).
  bool timedOut = false;
}

/// Synthetically finalized URB awaiting the real reap (moved in by
/// finalizeIo / finalizeControl; the `fd` check guards fd-reuse forgeries —
/// reaping needs both (transferId, fd)). Non-null [buffer] = a control
/// URB's SETUP+data block (bulk buffers belong to the core pool).
final class _AbandonedUrb {
  _AbandonedUrb(this.fd, this.urb, [this.buffer]);

  final int fd;
  final Pointer<UsbdevfsUrb> urb;
  final Pointer<Uint8>? buffer;
}

/// Pump reap message quintuple (deferred-queue element and dispatch
/// signature): (fd, urbAddress, transferId, status, actualLength).
typedef LinuxReapMessage = (int, int, int, int, int);

class LinuxBackend implements UsbBackend {
  /// Control-plane channel injection seam: real shape = [LinuxControlHost]
  /// (helper round trips); test shape = an in-process scripted channel
  /// (owning-side state machine regression face).
  LinuxBackend({LinuxControlPlane? controlPlaneForTesting})
    : _controlPlaneOverride = controlPlaneForTesting;

  final LinuxControlPlane? _controlPlaneOverride;

  late final LinuxControlPlane _controlPlaneFinal =
      _controlPlaneOverride ?? LinuxControlHost();

  /// Control-plane channel (the handle layer's helper round trips).
  LinuxControlPlane get controlPlane => _controlPlaneFinal;

  LinuxEventPump? _pump;

  /// Pump spawn / runtime failure flag (submit-side disaster defense — no
  /// reaper remains, in-flight fails as other on the completion side).
  bool _pumpFailed = false;

  bool _disposed = false;

  /// In-flight table (transferId → record; owner side, lives with the backend).
  final Map<int, _PendingUrb> _pendingUrbs = {};

  /// Synthetically finalized, awaiting reaping (see [_AbandonedUrb]).
  final Map<int, _AbandonedUrb> _abandonedUrbs = {};

  /// Pump-polled device fd → handle (reap routing; idempotent registration).
  final Map<int, LinuxDeviceHandle> _fdRoutes = {};

  // ----- Deferred reap queue (invalidation in-flight window) -----

  /// fds with an invalidation in flight (the deferred-reap predicate):
  /// raised in the handle's send section, cleared on any completion.
  /// Decoupled from [_fdRoutes] — the deferral only looks at the window
  /// (even a zero-submission device has one, e.g. a bare post-open reset).
  final Set<int> _invalidatingFds = {};

  /// Registration face for the handle's in-flight flag (the flight
  /// ledger's invalidation window hooks, called symmetrically).
  void noteInvalidationInFlight(int fd, bool inFlight) {
    inFlight ? _invalidatingFds.add(fd) : _invalidatingFds.remove(fd);
  }

  /// Reap messages held while a reset / setConfiguration is in flight
  /// (pump → owning event loop).
  ///
  /// Why this exists (Linux-specific, opposite of macOS): the kernel kills
  /// in-flight URBs while the ioctl runs, so pump reaps usually arrive
  /// BEFORE the helper response (on macOS the run-loop detour means the
  /// response always arrives first). Delivering first-come would surface
  /// as disconnected (eshutdown is not classifiable by value), violating
  /// the invalidated type split. After the response applies,
  /// [drainDeferredReapsFor] flushes: killed reaps reaped as abandoned on
  /// success; on failure flushed with the real outcome.
  ///
  /// Cross-handle independence: flushing filters by fd; fd-reuse defense
  /// matches the existing reap face (re-dispatch runs full checks).
  final Queue<LinuxReapMessage> _deferredReaps = Queue();

  // ----- Control transfer reconciliation (ep0 URBs + user-space Timer) -----

  /// In-flight control records (control id → record; a separate key domain
  /// from [_pendingUrbs] — the high-bit range, see [kLinuxControlIdBase]).
  final Map<int, _PendingControlUrb> _pendingControlUrbs = {};

  /// Control sequence source ([nextLinuxControlId]).
  int _controlSeq = 0;

  // ----- hotplug (netlink group 1 watch — fd routing + dispatch) -----

  /// Active watches: netlink fd → event callback (each subscription holds
  /// its own socket; resets and disconnect broadcasts address by fd; late
  /// messages after stop are ignored via the missing table entry).
  final Map<int, void Function(BackendHotplugEvent)> _netlinkWatches = {};

  @override
  Future<List<BackendDeviceInfo>> listDevices() async {
    _guardAndroidFace('listDevices');
    return listDevicesAt(sysfsBusUsbRoot);
  }

  @override
  List<BackendBusInfo> listBuses() {
    _guardAndroidFace('listBuses');
    return probeSysfsBuses(sysfsBusUsbRoot);
  }

  /// Android defense-in-depth guard (beyond the public-layer refusal —
  /// direct backend-seam paths). sysfs is technically reachable on Android;
  /// this is a **semantic-domain refusal**, not a missing capability:
  /// discovery and permissions belong to the app layer's UsbManager, the
  /// library only offers `openDeviceFromFd`. Guards run before any sysfs
  /// or netlink access.
  void _guardAndroidFace(String what) {
    if (isAndroidHost()) {
      throw UnsupportedError(androidUnsupportedFaceMessage(what));
    }
  }

  /// Enumeration under a given sysfs root (defaults to [sysfsBusUsbRoot]);
  /// an unlistable root (missing / TOCTOU race / not a directory /
  /// permission) → an empty list (the floor shape for containers /
  /// USB-less environments — never crashes; [listSysfsDir] guard).
  @visibleForTesting
  List<BackendDeviceInfo> listDevicesAt(String sysfsRoot) {
    final entries = listSysfsDir(sysfsRoot);
    if (entries == null) return const [];
    final out = <BackendDeviceInfo>[];
    for (final entry in entries) {
      // Directory.uri ends with / — derive entry names by splitting path
      // segments (fsEntryName; also handles the `\` form Windows tests
      // produce).
      final name = fsEntryName(entry.path);
      // Root hubs (`usbN`) and interface entries (`N-P:C.I`) are excluded
      // structurally at the entry-name level.
      if (!isUsbDeviceEntry(name)) continue;
      final info = probeSysfsUsbDevice(entry.path, name);
      if (info != null) out.add(info);
    }
    return out;
  }

  @override
  Future<Uint8List> getDescriptorFor(
    BackendDeviceId id, {
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async {
    // Transient open + immediate dispose (the device-level ep0 carrier;
    // same shape as macOS).
    final handle = await openDevice(id);
    try {
      return await handle.getDescriptor(
        descriptorType: descriptorType,
        descriptorIndex: descriptorIndex,
        language: language,
        timeout: timeout,
      );
    } finally {
      handle.dispose();
    }
  }

  @override
  Future<int> getActiveConfigurationValue(
    BackendDeviceId id, {
    Duration? timeout,
  }) => getActiveConfigurationValueAt(id, sysfsBusUsbRoot, timeout: timeout);

  /// sysfs-root injection face of [getActiveConfigurationValue] (tests
  /// inject a fake tree; production always uses [sysfsBusUsbRoot]).
  ///
  /// Routing: **on-demand sysfs scan as the main path + a transient ep0
  /// open fallback**. The fallback is deliberately stronger than a cached
  /// value: sysfs is kernel bookkeeping and a bare SET_CONFIGURATION
  /// (via `controlTransferOut`) can diverge it from device truth; ep0
  /// GET_CONFIGURATION is the authoritative backstop (the seam contract).
  /// Zero-registry variant (no bookkeeping, no staleness); collision
  /// semantics match open (a successful open is accepted). The transient
  /// query path never hatches a device shard.
  @visibleForTesting
  Future<int> getActiveConfigurationValueAt(
    BackendDeviceId id,
    String sysfsRoot, {
    Duration? timeout,
  }) async {
    // Enumeration keys are always positive (bus<<8|addr); a negative
    // fromFd key never hits and falls straight through.
    final hit = id.nativeKey > 0
        ? probeSysfsActiveConfiguration(
            busnum: id.nativeKey >> 8,
            devnum: id.nativeKey & 0xff,
            sysfsRoot: sysfsRoot,
          )
        : null;
    if (hit != null) return hit;
    // Fallback: transient open + ep0 GET_CONFIGURATION (standard request
    // 0x08) + dispose — the same carrier as getDescriptorFor.
    final handle = await openDevice(id);
    try {
      final config = await handle.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 0x08, // GET_CONFIGURATION
        ),
        1,
        timeout: timeout,
      );
      return config.isEmpty ? 0 : config[0];
    } finally {
      handle.dispose();
    }
  }

  @override
  Future<BackendDeviceHandle> openDevice(BackendDeviceId id) async {
    // Open orchestration runs on the control-plane helper (the node open
    // is a blocking syscall; the owning isolate must not freeze).
    // nativeKey = bus << 8 | addr (lossless: addr fits 1–127). The node
    // open is the existence check: after unplug / re-enumeration the
    // devtmpfs node is gone → ENOENT → Disconnected (collisions accepted
    // on success). Capability probing rides the same round trip.
    final bus = id.nativeKey >> 8;
    final addr = id.nativeKey & 0xff;
    final reply = await controlPlane.call(ControlOpen(bus: bus, devnum: addr));
    if (reply is ControlFailed) throw reply.error; // Disconnected / Permission
    reply as ControlOpened;
    // Validate the device descriptor at open (the blob rides the
    // response): malformed data (truncated / not a device type) rejects
    // the open immediately — FormatException mapped to
    // UsbUnknownException (malformed is a data error); the fd is reaped
    // first (the close enqueue goes through the control plane — FIFO, no
    // later calls on this fd precede it).
    try {
      parseDeviceDescriptor(deviceDescriptorFromBlob(reply.descriptors));
    } on FormatException catch (e) {
      // notExecuted consumption (same discipline as the handle teardown):
      // a request that never reached the helper means its close never runs
      // → reap the fd owner-side (a µs-level close(2), no device IO); a
      // sent in-flight request (notExecuted = false) still gets its close
      // executed — never double-close (fd reuse could hit someone else).
      // Unexpected exception faces (executability unknown) conservatively
      // do not close: the OS reaps at process exit.
      try {
        final closeReply = await controlPlane.call(ControlClose(fd: reply.fd));
        if (closeReply is ControlFailed && closeReply.notExecuted) {
          usbfsClose(reply.fd);
        }
      } on Object {
        // The seam contract says call never throws (ControlFailed
        // carrier); this defends against an unexpected Future error.
      }
      throw UsbUnknownException(
        'dusb: open failed — malformed device descriptor ($e)',
      );
    }
    return LinuxDeviceHandle.create(
      this,
      reply.fd,
      id,
      mmapCapable: (reply.capabilities & usbdevfsCapMmap) != 0,
      descriptorBlob: reply.descriptors,
    );
  }

  /// fd adoption (the Linux/Android landing of the public
  /// `UsbDeviceHandle.openFromFd`): **bypasses ControlOpen** — the fd is
  /// already open (handed off by the app layer's UsbManager or a Flatpak
  /// portal), so there is no node to open and the [LinuxDeviceHandle] is
  /// constructed directly (it is already an fd-shaped object).
  ///
  /// Capability (`GET_CAPABILITIES`) and speed (`GET_SPEED`) probes run
  /// directly on this fd: both are µs-level cached ioctls staying on the
  /// owning isolate; claim / reset / close still go through the helper.
  ///
  /// Synthetic identity: empty portChain + nativeKey = **-fd** (negative
  /// domain) — enumeration keys are always positive, structurally isolating
  /// disconnect addressing from enumerated handles; fds are unique while
  /// open, so the negative key never overlaps lifetimes across reuse.
  /// Disconnect broadcasts deliver with this id (reachable on desktop
  /// Flatpak; on Android detection rides the URB -ENODEV transfer lane).
  @override
  Future<BackendFdAdoption> openDeviceFromFd(int fd) async {
    final caps = usbfsCapabilities(fd) ?? 0;
    // mmap double gate: capability bit + trial mapping — Android SELinux
    // can answer usbfs mmap with EACCES (kernel support true, sandbox
    // refusal); the bit alone would let the pool claim isZeroCopy then
    // always fail. Desktop enumeration-open keeps the single gate.
    final mmapCapable = (caps & usbdevfsCapMmap) != 0 && usbfsTrialMmapOk(fd);
    final speed = usbfsSpeedOfFd(fd);
    // Same validation, nothing carried back (BackendFdAdoption untouched)
    // — direct owner-side read + validate (µs kernel cache). Malformed
    // rejects immediately: the fd belongs to the caller (never closed
    // here); the blob becomes a construction-time field (no re-read).
    final blob = usbfsReadDescriptorBlob(fd);
    try {
      parseDeviceDescriptor(deviceDescriptorFromBlob(blob));
    } on FormatException catch (e) {
      throw UsbUnknownException(
        'dusb: fd adoption failed — malformed device descriptor ($e)',
      );
    }
    final id = BackendDeviceId(portChain: const [], nativeKey: -fd);
    return (
      handle: LinuxDeviceHandle.create(
        this,
        fd,
        id,
        mmapCapable: mmapCapable,
        descriptorBlob: blob,
      ),
      id: id,
      speed: speed,
    );
  }

  // ----- hotplug -----

  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) {
    _guardAndroidFace('watchDevices');
    if (_pumpFailed) {
      // Pump dead — event source unreachable, registration unavailable
      // (the core layer turns the throw into a stream error).
      throw StateError(
        'dusb: usbfs event pump is dead; hotplug registration unavailable',
      );
    }
    // socket + bind complete synchronously (group-1 multicast needs no
    // privilege) — failures throw synchronously (a contracted channel).
    final fd = netlinkUeventSocket();
    _netlinkWatches[fd] = onEvent;
    // The netlink fd joins the global pump's poll set; if the pump is
    // still spawning the command queues (gate-free semantics — the kernel
    // socket buffer holds uevents meanwhile).
    ensurePump().watchNetlink(fd);
    return _LinuxWatchHandle(this, fd);
  }

  /// Pump-side uevent dispatch (routed by netlink fd). Event construction
  /// in [eventForUevent] (pure logic, injectable sysfs root).
  void _onUevent(int fd, KobjectUevent uevent) {
    final onEvent = _netlinkWatches[fd];
    if (onEvent == null) {
      return; // in-flight message after stop — contracted race
    }
    final event = eventForUevent(uevent);
    if (event != null) onEvent(event);
  }

  /// uevent → backend event (pure logic, fake-tree injectable):
  /// - **add** → `sysfsRoot + DEVPATH` reuses the list-side probe
  ///   ([probeSysfsUsbDevice] — watch ≡ list, single source of truth;
  ///   transient probe failure (enumeration race) → null dropped, no
  ///   rescan backstop — the truth is checkable via listDevices());
  /// - **remove** → BUSNUM/DEVNUM rebuild the [BackendDeviceId] (portChain
  ///   parsed from the DEVPATH tail — the same id triplet as the list
  ///   side);
  /// - root hubs (`usbN`) / interface entries excluded at the entry-name
  ///   level ([isUsbDeviceEntry] — same predicate source as list).
  @visibleForTesting
  BackendHotplugEvent? eventForUevent(
    KobjectUevent uevent, {
    String sysfsRoot = '/sys',
  }) {
    final name = fsEntryName(uevent.devpath);
    if (!isUsbDeviceEntry(name)) return null;
    if (uevent.action == 'add') {
      final info = probeSysfsUsbDevice('$sysfsRoot${uevent.devpath}', name);
      return info == null ? null : BackendDeviceArrived(info);
    }
    final id = idForUevent(uevent);
    return id == null ? null : BackendDeviceLeft(id);
  }

  /// Pump-side ENOBUFS dispatch: the socket's watch gets
  /// [BackendWatchInvalidated] (full state machine reset, digested by the
  /// core layer; the watch stays alive and later events keep flowing).
  void _onWatchReset(int fd) {
    _netlinkWatches[fd]?.call(const BackendWatchInvalidated());
  }

  /// Pump-side device fd removal dispatch (POLLERR/POLLHUP — the fd
  /// signal of the disconnect fan-in, first arrival wins).
  ///
  /// **fd-reuse defense** (via [usbdevfsGetCapabilities]): the fd may have
  /// been closed and reused as a healthy one while the gone message sits
  /// in the owner queue — probe GET_CAPABILITIES on the fd itself:
  /// `-ENODEV` = still the dead device (deliver); ≥0 = healthy fd (a new
  /// session; the stale message must not kill it); other errnos
  /// conservatively not delivered. An fd reused as another dead device
  /// delivers that entry's id — its own POLLERR follows; duplicates are
  /// swallowed by the core state machine.
  void _onDeviceGone(int fd) {
    final handle = _fdRoutes[fd];
    if (handle == null) return; // already unregistered — late message ignored
    final caps = calloc<Uint32>();
    try {
      if (usbfsIoctl(fd, usbdevfsGetCapabilities, caps.cast<Void>()) >= 0) {
        return; // healthy fd = a reused new session — entry untouched
      }
      if (currentErrno() != enodev) return;
    } finally {
      calloc.free(caps);
    }
    _fdRoutes.remove(fd); // dead-fd entry invalid (re-registration rebuilds)
    final id = handle.deviceId;
    for (final onEvent in List.of(_netlinkWatches.values)) {
      onEvent(BackendDeviceLeft(id));
    }
  }

  // ----- Transfer-lane reconciliation and dispatch -----

  /// Lazily hatch the pump (first submit — enumeration / ep0 paths see no
  /// pump). Spawn failure batch-finalizes in-flight as other.
  LinuxEventPump ensurePump() {
    final existing = _pump;
    if (existing != null) return existing;
    final pump = LinuxEventPump.spawn(
      _dispatchReap,
      // Pump death (spawn failure / crash / unexpected exit) — no reaper
      // remains; in-flight batch-fails as other on the completion side
      // (async delivery; the never-hang backstop). Idempotent: the
      // ready-error path may fire first; an empty table is a no-op.
      onPumpDead: () {
        _pumpFailed = true;
        finalizeIo((_) => true, BackendTransferError.other);
        // Control twin backstop (device-level Unknown — no other carrier
        // here); abandoned records clear at resetBackend teardown.
        finalizeControl(
          (_) => true,
          UsbUnknownException(
            'dusb: usbfs event pump is dead; in-flight control transfers '
            'batch-finalize as Unknown (Linux backend disaster defense)',
          ),
        );
      },
      // Hotplug dispatch trio: netlink-fd routing / ENOBUFS reset /
      // device-fd removal broadcast.
      onUevent: _onUevent,
      onWatchReset: _onWatchReset,
      onDeviceGone: _onDeviceGone,
    );
    _pump = pump;
    pump.ready.then(
      (_) {},
      onError: (_) {
        _pumpFailed = true;
        // No reaper remains — in-flight fails as other (async delivery).
        finalizeIo((_) => true, BackendTransferError.other);
      },
    );
    return pump;
  }

  /// Pump hatch entry (test surface for [resetBackend] teardown regressions).
  @visibleForTesting
  LinuxEventPump ensureEventPumpForTesting() => ensurePump();

  /// URB submit entry: calloc URB → `SUBMITURB` → enter the in-flight
  /// table → register pump polling (idempotent).
  ///
  /// **Unlike macOS: no readiness gate** — SUBMITURB does not depend on
  /// the pump (completions wait in the kernel's completed queue), so
  /// submissions inside the spawn-race window are accepted as usual. The
  /// table entry precedes pump registration (a reap may arrive the instant
  /// the pump is ready; the table must be in place first).
  bool submitUrb(
    LinuxInterfaceHandle interface, {
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    required bool isIn,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    // isIn never reaches the kernel (the endpoint address carries the
    // direction bit) — documentation semantics only; endpointType does
    // reach it (the real type, via `urbTypeForEndpoint`).
    if (_pumpFailed) {
      Timer.run(() {
        onCompleted(
          BackendTransferFailed(transferId, error: BackendTransferError.other),
        );
      });
      return false;
    }
    final owner = interface.owner;
    final urb = calloc<UsbdevfsUrb>();
    urb.ref
      ..type = urbTypeForEndpoint(endpointType)
      ..endpoint = endpointAddress
      ..buffer = buffer
      ..bufferLength = length
      // usercontext = transferId (a small integer in the pointer slot,
      // read back at reap for reconciliation).
      ..usercontext = Pointer.fromAddress(transferId);
    final fd = owner.fd;
    if (usbfsIoctl(fd, usbdevfsSubmitUrb, urb.cast<Void>()) < 0) {
      final errno = currentErrno();
      calloc.free(urb); // never entered the kernel — reclaim immediately
      final error = mapSubmitErrno(errno);
      Timer.run(() {
        onCompleted(
          BackendTransferFailed(transferId, error: error, platformCode: errno),
        );
      });
      return false; // not accepted (no FIFO slot taken)
    }
    _pendingUrbs[transferId] = _PendingUrb(
      fd: fd,
      interface: interface,
      urb: urb,
      onCompleted: onCompleted,
    );
    final pump = ensurePump();
    if (_fdRoutes[fd] == null) {
      _fdRoutes[fd] = owner;
      // If the pump is not ready the owner queues the command (it enters
      // the wake-pipe buffer, lossless — the gate-free Linux shape).
      pump.registerFd(fd);
    }
    return true;
  }

  /// Pump reap dispatch (owning event loop; late real reaps of records
  /// already synthetically finalized land in abandoned and are reaped;
  /// fd-reuse forgeries hit neither table and are ignored). An
  /// invalidation in flight for the fd defers here (see
  /// [_deferredReaps]; the control-range routing follows this predicate).
  void _dispatchReap(
    int fd,
    int urbAddress,
    int transferId,
    int status,
    int actualLength,
  ) {
    // Invalidation-in-flight deferral (fd-set predicate, decoupled from
    // submission registration — see [_invalidatingFds]).
    if (_invalidatingFds.contains(fd)) {
      _deferredReaps.add((fd, urbAddress, transferId, status, actualLength));
      return;
    }
    // Control-range routing (high bit — bulk/interrupt tables never hit).
    if ((transferId & kLinuxControlIdBase) != 0) {
      _dispatchControlReap(fd, urbAddress, transferId, status, actualLength);
      return;
    }
    final rec = _pendingUrbs.remove(transferId);
    if (rec == null) {
      final abandoned = _abandonedUrbs[transferId];
      // Two-factor check (fd + URB address): a transferId can collide
      // (same id, different URB instance); address mismatch = forgery.
      if (abandoned != null &&
          abandoned.fd == fd &&
          abandoned.urb.address == urbAddress) {
        _abandonedUrbs.remove(transferId);
        calloc.free(abandoned.urb);
      }
      return;
    }
    if (rec.fd != fd) {
      // fd-reuse forgery (very narrow window) — put the record back; the
      // real message follows.
      _pendingUrbs[transferId] = rec;
      return;
    }
    final error = mapUrbCompletion(status);
    if (error == null) {
      rec.onCompleted(
        BackendTransferSucceeded(transferId, actualLength: actualLength),
      );
    } else {
      rec.onCompleted(
        BackendTransferFailed(
          transferId,
          error: error,
          partialLength: actualLength, // IN received / OUT ACKed
          platformCode: status,
        ),
      );
    }
    calloc.free(rec.urb);
  }

  // ----- Control transfer lane (SUBMITURB TYPE_CONTROL + Timer) -----

  /// Control URB submit: calloc the SETUP+data block → `SUBMITURB`
  /// type=CONTROL (setup 8 bytes lead the buffer, endpoint 0x00/0x80,
  /// bufferLength = 8+length, actual_length counts the data stage only)
  /// → control-table entry → pump registration → Timer arming (inside
  /// the synchronous section — race-free).
  ///
  /// **URBs have no kernel timeout field** — [timeout] = a user-space
  /// Timer: on expiry set timedOut + `DISCARDURB`; the reap-side cancel
  /// family combines with it to type the outcome (first trigger wins).
  /// null = no limit (close/release are the only cancel paths).
  ///
  /// Submit rejection (SUBMITURB -1) throws synchronously (→ Future
  /// error, device-level convention): buffer/urb never entered the
  /// kernel, reclaimed in place (ownership: see [_PendingControlUrb]).
  void submitControlUrb(
    LinuxDeviceHandle handle, {
    LinuxInterfaceHandle? origin,
    required int requestType,
    required int request,
    required int value,
    required int index,
    Uint8List? outData,
    required int length,
    required bool isIn,
    required Duration? timeout,
    required String what,
    required void Function(
      int? status,
      int lenDone,
      Uint8List? data,
      UsbException? error,
    )
    onResult,
  }) {
    if (_pumpFailed) {
      // Pump dead = no reaper for control transfers (disaster defense as
      // bulk's other; the control lane is a throw domain — reject here).
      throw UsbUnknownException(
        'dusb: usbfs event pump is dead during $what (Linux backend '
        'disaster defense; control transfers have no reaper)',
      );
    }
    final fd = handle.fd;
    final buffer = calloc<Uint8>(8 + length);
    buffer
        .asTypedList(8)
        .setAll(
          0,
          controlSetupBlock(
            requestType: requestType,
            request: request,
            value: value,
            index: index,
            wLength: length,
          ),
        );
    if (!isIn && length > 0) {
      buffer.asTypedList(8 + length).setAll(8, outData!);
    }
    final id = nextLinuxControlId(_controlSeq++);
    final urb = calloc<UsbdevfsUrb>();
    urb.ref
      ..type = urbTypeControl
      ..endpoint = isIn ? 0x80 : 0x00
      ..buffer = buffer
      ..bufferLength = 8 + length
      // usercontext = control id (high-bit range — reaps route by range).
      ..usercontext = Pointer.fromAddress(id);
    if (usbfsIoctl(fd, usbdevfsSubmitUrb, urb.cast<Void>()) < 0) {
      final errno = currentErrno();
      calloc.free(urb); // never entered the kernel — reclaim both now
      calloc.free(buffer);
      throw mapControlErrno(errno, what);
    }
    final rec = _PendingControlUrb(
      fd: fd,
      handle: handle,
      origin: origin,
      urb: urb,
      buffer: buffer,
      length: length,
      isIn: isIn,
      what: what,
      onResult: onResult,
    );
    _pendingControlUrbs[id] = rec;
    final pump = ensurePump();
    if (_fdRoutes[fd] == null) {
      _fdRoutes[fd] = handle;
      pump.registerFd(fd);
    }
    if (timeout != null) {
      // Arm after acceptance (inside the synchronous section — the
      // callback runs no earlier than the next event-loop turn; a missing
      // table entry = already finalized, no-op).
      rec.timer = Timer(timeout, () {
        final live = _pendingControlUrbs[id];
        if (live == null) return;
        live.timedOut = true;
        // Single-URB cancel. Failure ignored = completion already won
        // (first trigger decides the outcome).
        usbfsIoctl(live.fd, usbdevfsDiscardUrb, live.urb.cast<Void>());
      });
    }
  }

  /// Flush [fd]'s held reaps (called after the invalidation response
  /// applies; the flag is cleared so re-dispatch no longer defers — a
  /// re-defer just stays queued; other fds' entries stay). Fully
  /// synchronous (owner-serial, no interleaving with new holds).
  void drainDeferredReapsFor(int fd) {
    if (_deferredReaps.isEmpty) return;
    final stillDeferred = <LinuxReapMessage>[];
    while (_deferredReaps.isNotEmpty) {
      final (dfd, urbAddress, transferId, status, actualLength) = _deferredReaps
          .removeFirst();
      if (dfd == fd) {
        _dispatchReap(dfd, urbAddress, transferId, status, actualLength);
      } else {
        stillDeferred.add((dfd, urbAddress, transferId, status, actualLength));
      }
    }
    _deferredReaps.addAll(stillDeferred);
  }

  /// Reap-dispatch test surface (no FFI dependency — scripted-channel
  /// tests inject reap messages through here).
  @visibleForTesting
  void dispatchReapForTesting(
    int fd,
    int urbAddress,
    int transferId,
    int status,
    int actualLength,
  ) => _dispatchReap(fd, urbAddress, transferId, status, actualLength);

  /// Held-reap count (test surface — hold/flush observation).
  @visibleForTesting
  int get deferredReapCountForTesting => _deferredReaps.length;

  /// Control reap dispatch (arrives via [_dispatchReap]'s range routing).
  /// Late real reaps of finalized records are reaped as abandoned;
  /// fd-reuse forgeries hit neither table and are ignored. A real reap =
  /// leave the table + cancel the timer + deliver + free both blocks (IN
  /// copy-out precedes the free — record alive ⇔ buffer alive).
  void _dispatchControlReap(
    int fd,
    int urbAddress,
    int id,
    int status,
    int actualLength,
  ) {
    final rec = _pendingControlUrbs.remove(id);
    if (rec == null) {
      final abandoned = _abandonedUrbs[id];
      // Two-factor check (fd + URB address) as in bulk — ids are
      // monotonic, no stale abandoned entry survives a wrap window.
      if (abandoned != null &&
          abandoned.fd == fd &&
          abandoned.urb.address == urbAddress) {
        _abandonedUrbs.remove(id);
        calloc.free(abandoned.urb);
        final buffer = abandoned.buffer;
        if (buffer != null) calloc.free(buffer);
      }
      return;
    }
    if (rec.fd != fd) {
      // fd-reuse forgery (very narrow window) — put the record back; the
      // real message follows.
      _pendingControlUrbs[id] = rec;
      return;
    }
    rec.timer?.cancel();
    if (status == 0) {
      // IN copy-out: actual_length counts the data stage (≤ length clamp).
      Uint8List? data;
      if (rec.isIn && actualLength > 0) {
        final n = actualLength > rec.length ? rec.length : actualLength;
        data = Uint8List.fromList(
          rec.buffer.asTypedList(8 + rec.length).sublist(8, 8 + n),
        );
      }
      rec.onResult(0, actualLength, data, null);
    } else {
      rec.onResult(
        status,
        actualLength,
        null,
        mapControlUrbCompletion(status, timedOut: rec.timedOut, what: rec.what),
      );
    }
    calloc.free(rec.urb);
    calloc.free(rec.buffer);
  }

  /// Batch synthetic finalization of in-flight controls (invalidated /
  /// dispose defense / pump-death): remove + cancel the timer + deliver
  /// asynchronously (no callbacks inside the submit's synchronous
  /// section). buffer/urb move to abandoned **not freed immediately** —
  /// the kernel still holds the raw pointer (killed URBs still surface
  /// from REAP); [reapAbandonedFor] collects them after close(fd).
  void finalizeControl(
    bool Function(LinuxDeviceHandle handle) test,
    UsbException error,
  ) {
    for (final id in List.of(_pendingControlUrbs.keys)) {
      final rec = _pendingControlUrbs[id]!;
      if (test(rec.handle)) {
        rec.timer?.cancel();
        _pendingControlUrbs.remove(id);
        _abandonedUrbs[id] = _AbandonedUrb(rec.fd, rec.urb, rec.buffer);
        final onResult = rec.onResult;
        Timer.run(() => onResult(null, 0, null, error));
      }
    }
  }

  /// Targeted cancellation of in-flight controls (no synthetic
  /// finalization — the real reap delivers Cancelled): [byHandle] = a
  /// handle's all (close step 1) / [byOrigin] = an interface's forwards
  /// (release finalization). One DISCARDURB each (snapshot semantics as
  /// [discardByEndpoint]; failures ignored — completion may have won).
  /// Fires only when in flight (idempotently quiet).
  void cancelPendingControl({
    LinuxDeviceHandle? byHandle,
    LinuxInterfaceHandle? byOrigin,
  }) {
    if (byHandle == null && byOrigin == null) return; // no selector = no-op
    for (final rec in List.of(_pendingControlUrbs.values)) {
      final hit = byHandle != null
          ? identical(rec.handle, byHandle)
          : identical(rec.origin, byOrigin);
      if (hit) {
        usbfsIoctl(rec.fd, usbdevfsDiscardUrb, rec.urb.cast<Void>());
      }
    }
  }

  /// Synthetic finalization (cancel / disconnect / invalidated / teardown
  /// defense): remove + deliver asynchronously (no callbacks inside the
  /// submit's synchronous section); the URB moves to abandoned awaiting
  /// its real reap (kernel holds the raw pointer — no immediate free). A
  /// late real reap reaps in [_dispatchReap], never double-delivering.
  void finalizeIo(
    bool Function(LinuxInterfaceHandle owner) test,
    BackendTransferError error,
  ) {
    for (final id in List.of(_pendingUrbs.keys)) {
      final rec = _pendingUrbs[id]!;
      if (test(rec.interface)) {
        _pendingUrbs.remove(id);
        _abandonedUrbs[id] = _AbandonedUrb(rec.fd, rec.urb);
        final onCompleted = rec.onCompleted;
        Timer.run(() {
          onCompleted(BackendTransferFailed(id, error: error));
        });
      }
    }
  }

  /// Endpoint-level cancel (the `cancelAll` carrier): snapshot the
  /// interface+endpoint in-flight set and DISCARDURB each (later
  /// submissions unaffected); all outcomes arrive via the reap.
  void discardByEndpoint(LinuxInterfaceHandle interface, int endpointAddress) {
    for (final id in List.of(_pendingUrbs.keys)) {
      final rec = _pendingUrbs[id]!;
      if (identical(rec.interface, interface) &&
          rec.urb.ref.endpoint == endpointAddress) {
        usbfsIoctl(rec.fd, usbdevfsDiscardUrb, rec.urb.cast<Void>());
      }
    }
  }

  /// Single-transfer cancel (the convenience-layer timeout carrier: core
  /// Timer fires first + the Cancelled category → typed as timeout).
  void discardByTransferId(int transferId) {
    final rec = _pendingUrbs[transferId];
    if (rec != null) {
      usbfsIoctl(rec.fd, usbdevfsDiscardUrb, rec.urb.cast<Void>());
    }
  }

  /// Device fd unregistration (before handle dispose — guards fd reuse).
  void unregisterDeviceFd(int fd) {
    _fdRoutes.remove(fd);
    _pump?.unregisterFd(fd);
  }

  /// Reap abandoned after close(fd) (the fd's URBs are already cleared —
  /// no reaper afterwards; later reap messages ignored via the missing
  /// tables). Control SETUP+data blocks freed too (bulk has none).
  void reapAbandonedFor(int fd) {
    for (final id in List.of(_abandonedUrbs.keys)) {
      final abandoned = _abandonedUrbs[id]!;
      if (abandoned.fd == fd) {
        _abandonedUrbs.remove(id);
        calloc.free(abandoned.urb);
        final buffer = abandoned.buffer;
        if (buffer != null) calloc.free(buffer);
      }
    }
  }

  /// Single-watch teardown (shared by [dispose] and [_LinuxWatchHandle.stop]):
  /// drop the table entry first (late messages ignored via the miss) →
  /// pump unregister → close the socket (netlink fds own no URBs).
  /// Returns whether this really tore down (a miss = already done).
  bool _teardownWatch(int fd) {
    if (_netlinkWatches.remove(fd) == null) return false;
    _pump?.unwatchNetlink(fd);
    usbfsClose(fd);
    return true;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    // In-flight fails as other (no reaper once the pump goes) — async.
    finalizeIo((_) => true, BackendTransferError.other);
    // Control twin: device-level Unknown, async; abandoned cleared below.
    finalizeControl(
      (_) => true,
      UsbUnknownException(
        'dusb: backend teardown; in-flight control transfers batch-finalize as Unknown (resetBackend path)',
      ),
    );
    // Teardown order: unregister all fds first, then stop the pump.
    for (final fd in List.of(_fdRoutes.keys)) {
      unregisterDeviceFd(fd);
    }
    // Active watches torn down in the same batch (see [_teardownWatch]).
    for (final fd in List.of(_netlinkWatches.keys)) {
      _teardownWatch(fd);
    }
    _pump?.stop();
    // URB reaping belongs to handle.dispose — abandoned remnants at
    // backend teardown (handles skipping the contracted close) are
    // **cleared, not freed**: the kernel may still hold raw URB pointers
    // (free = use-after-free); the remnant is one-shot (resetBackend /
    // test reset), reclaimed with the process. Deferred reaps and the
    // flag set clear the same way (tables empty; a flush has no target).
    _deferredReaps.clear();
    _invalidatingFds.clear();
    _abandonedUrbs.clear();
    _pendingUrbs.clear();
    // Control-plane helper teardown last (queued-unsent → notExecuted;
    // sent in-flight land via FIFO then stop — resetBackend teardown).
    controlPlane.dispose();
  }
}

/// Watch stop handle (the core layer's stop() carrier). Idempotent;
/// teardown delegates to [LinuxBackend._teardownWatch].
class _LinuxWatchHandle implements BackendWatchHandle {
  _LinuxWatchHandle(this._backend, this._fd);

  final LinuxBackend _backend;
  final int _fd;
  bool _stopped = false;

  @override
  void stop() {
    if (_stopped) return;
    _stopped = true;
    _backend._teardownWatch(_fd);
  }
}
