/// Shared Linux usbfs layer: libc FFI glue, ioctl constants and structs,
/// and errno → exception-family mapping.
///
/// Pure FFI direct calls: `openat` / `close` / `ioctl` / `pipe2` / `read`
/// / `write` / `poll` resolved from `DynamicLibrary.process()` (libc is
/// already linked with the Dart VM; glibc and musl share the symbol
/// surface); top-level lazy evaluation, never touched off Linux.
///
/// ioctl values are written as LP64 constants (the asm-generic encoding
/// `dir<<30|size<<16|type<<8|nr`, x86-64 / aarch64) — MIPS / PowerPC /
/// Alpha use a different `_IOC` layout and are not supported.
///
/// errno reliability (contrast Windows `GetLastError`): Linux's
/// `__errno_location()` is an explicit function call returning a TLS
/// pointer (not a TEB-offset read), guaranteed by glibc / musl — read it
/// immediately after the FFI call with no intervening native calls and it
/// is that syscall's errno.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../backend.dart';
import '../../descriptors.dart';
import '../../exceptions.dart';

// ---------------------------------------------------------------------------
// ioctl numbers and request constants (LP64; type always 'U' = 0x55)
// ---------------------------------------------------------------------------

/// `USBDEVFS_CONTROL` — synchronous control transfer (ep0 carrier).
const int usbdevfsControl = 0xC0185500;

/// `USBDEVFS_SETINTERFACE` — alt-setting switch (device fd ioctl).
const int usbdevfsSetInterface = 0x80085504;

/// `USBDEVFS_IOCTL` — interface-level forwarding (driver DISCONNECT / CONNECT).
const int usbdevfsIoctl = 0xC0105512;

/// `USBDEVFS_CLAIMINTERFACE` — claim (arg = **pointer to the u32
/// interface number**; by value = EFAULT).
const int usbdevfsClaimInterface = 0x8004550F;

/// `USBDEVFS_RELEASEINTERFACE` — release (arg form as above).
const int usbdevfsReleaseInterface = 0x80045510;

/// `USBDEVFS_DISCONNECT_CLAIM` — atomic "kick kernel driver + claim"
/// (flags = `EXCEPT_DRIVER` + driver = "usbfs").
const int usbdevfsDisconnectClaim = 0x8108551B;

/// Forwarded ioctl_code: make the kernel driver release the interface
/// (the data-side value of `USBDEVFS_IOCTL`, not a standalone ioctl).
const int usbdevfsDisconnect = 0x00005516;

/// Forwarded ioctl_code: rebind the kernel driver to the interface.
const int usbdevfsConnect = 0x00005517;

/// `DISCONNECT_CLAIM` flag `USBDEVFS_DISCONNECT_CLAIM_EXCEPT_DRIVER`:
/// "detach anything except the named driver" (0x02).
const int disconnectClaimExceptDriver = 0x02;

/// `USBDEVFS_SUBMITURB` — submit an async URB (`_IOR('U', 10, 56)`).
const int usbdevfsSubmitUrb = 0x8038550A;

/// `USBDEVFS_REAPURBNDELAY` — non-blocking reap (`_IOW('U', 13, 8)`;
/// arg = pointer to a `void*` the kernel fills with the completed URB).
const int usbdevfsReapUrbNdelay = 0x4008550D;

/// `USBDEVFS_DISCARDURB` — cancel an in-flight URB (`_IO('U', 11)`;
/// arg = the raw URB pointer). Race: the URB may already sit completed
/// in the queue — it still surfaces from REAP (-ECANCELED / -ENOENT /
/// success); keep reaping until it appears, never free early.
const int usbdevfsDiscardUrb = 0x0000550B;

/// `USBDEVFS_CLEAR_HALT` — clear endpoint STALL (`_IOR('U', 21, uint)`;
/// nr=21 — **not to be confused with higher nr values like DROP_PORT**;
/// arg = **pointer to the u32 endpoint address**, as CLAIMINTERFACE).
const int usbdevfsClearHalt = 0x80045515;

/// `USBDEVFS_RESET` — reset the device (`_IO('U', 20)`; in-place —
/// devnum unchanged, no add/remove event pair; no claim mutual exclusion).
const int usbdevfsReset = 0x00005514;

/// `USBDEVFS_SETCONFIGURATION` — select configuration (`_IOR('U', 5,
/// unsigned int)`; arg = pointer to the u32 config value). -EBUSY is
/// device-global: any fd holding a claim (even the caller's) is rejected.
const int usbdevfsSetConfiguration = 0x80045505;

/// `USBDEVFS_GET_CAPABILITIES` — query fd capabilities (`_IOR('U', 26,
/// __u32)`). Also the **fd-side confirm carrier** for disconnect
/// handling: when a pump POLLERR message arrives late and the fd number
/// has been reused, issuing this ioctl on the fd itself tells dead
/// (`-ENODEV`) from reused-healthy (≥0), so a stale message kills nothing.
const int usbdevfsGetCapabilities = 0x8004551A;

/// `USBDEVFS_CAP_MMAP` (1<<5) — the mmap bit of the capability mask:
/// set = the kernel supports the usbfs mmap DMA region (the factual
/// premise of the pool's mmap slots). Mainline kernels set it
/// unconditionally, but old kernels / extreme containers may not (unset =
/// the pool stays malloc, `bufferDmaDirect` false).
const int usbdevfsCapMmap = 0x20;

/// `USBDEVFS_GET_SPEED` — `_IO('U', 31)`, **the return value IS the
/// speed code** (no arg, no write-back). Available since kernel v6.3;
/// older kernels answer `ENOTTY` and callers degrade to unknown.
const int usbdevfsGetSpeed = 0x0000551F;

// mmap(2) family (all architectures identical): fd = device node fd,
// offset always 0; the kernel allocates DMA-coherent memory per vma,
// charged against the usbfs global limit.

/// `PROT_READ` (0x1).
const int protRead = 0x01;

/// `PROT_WRITE` (0x2) — combined with PROT_READ (bidirectional DMA).
const int protWrite = 0x02;

/// `MAP_SHARED` (0x1) — DMA sharing semantics (not private COW).
const int mapShared = 0x01;

/// `MAP_FAILED` = the address of `(void*)-1` — mmap(2) failure check
/// (**not nullptr**: the kernel picks its own addresses, never 0).
const int mapFailedAddress = -1;

/// `USBDEVFS_URB_TYPE_*` — URB type (iso / interrupt / control / bulk).
/// The transfer seam fills the endpoint's real type (bulk→3 /
/// interrupt→1); the legacy "always BULK, kernel auto-converts
/// interrupt-endpoint bulk URBs" behavior is retired compatibility lore —
/// the real type removes that dependence.
const int urbTypeIso = 0;
const int urbTypeInterrupt = 1;
const int urbTypeControl = 2;
const int urbTypeBulk = 3;

/// Endpoint type → `USBDEVFS_URB_TYPE_*`: bulk→3 / interrupt→1.
/// control / iso never reach the transfer seam (core-layer endpoint-level
/// enforcement, rejected earlier in endpoint.dart): reaching this = a
/// library invariant break; throws honestly (no silent bulk fallback).
int urbTypeForEndpoint(UsbEndpointType type) => switch (type) {
  UsbEndpointType.bulk => urbTypeBulk,
  UsbEndpointType.interrupt => urbTypeInterrupt,
  UsbEndpointType.control || UsbEndpointType.isochronous => throw StateError(
    'dusb: endpoint type $type never reaches the URB transfer seam '
    '(core-layer enforcement face)',
  ),
};

/// Control-transfer id base: the high-bit-1 range — isolated from the
/// core's transferIds (small integers from 1); the pump routes reaps to
/// the control table by range, structurally misdelivery-proof.
const int kLinuxControlIdBase = 0x80000000;

/// Control id allocation (pure, easy to pin in vectors): [seq] monotonic
/// + the high-bit range; at the 2^31 wrap no in-flight old record can
/// survive, so no collision face.
int nextLinuxControlId(int seq) => kLinuxControlIdBase | (seq & 0x7fffffff);

// poll(2) event bits (asm-generic/poll.h) — usbfs completion
// notification is inverted vs ordinary fds (devio.c `usbdev_poll`).

/// POLLIN (0x001) — the event bit of the wake-pipe read end / netlink sockets.
const int pollIn = 0x001;

/// POLLOUT (0x004) = **an usbfs device fd has completed URBs to reap**
/// (FMODE_WRITE and a non-empty completed queue) — **do NOT copy
/// libusb's old POLLIN** (devio.c `usbdev_poll`).
const int pollOut = 0x004;

/// POLLERR (0x008) = usbdev_remove removal (device removal complete).
const int pollErr = 0x008;

/// POLLHUP (0x010) = device unplugged — keep reaping (in-flight IO on
/// disconnect completes with -ENODEV before removal).
const int pollHup = 0x010;

/// POLLNVAL (0x020) = fd closed (defensive against leftover polling).
const int pollNval = 0x020;

/// pipe2(2) flag O_CLOEXEC (opened like the device nodes). The wake pipe
/// is the pump's protocol channel (linux_pump.dart).
const int pipeCloexec = 0x80000;

// ---------------------------------------------------------------------------
// netlink (group-1 raw kernel uevents)
// ---------------------------------------------------------------------------

/// `AF_NETLINK` (asm-generic/socket.h = 16).
const int afNetlink = 16;

/// `SOCK_RAW` (asm-generic/socket.h = 3).
const int sockRaw = 3;

/// `SOCK_CLOEXEC` (kernel `net.h` alias of `O_CLOEXEC`; asm-generic/fcntl.h
/// 0o2000000 = 0x80000 — same value as [oCloexec]).
const int sockCloexec = 0x80000;

/// `SOCK_NONBLOCK` (kernel `net.h` alias of `O_NONBLOCK`; asm-generic/fcntl.h
/// 0o4000 = 0x800). The uevent socket is created non-blocking so the pump's
/// drain loop reaches its EAGAIN exit on an empty queue.
const int sockNonblock = 0x800;

/// `NETLINK_KOBJECT_UEVENT` (uapi linux/netlink.h = 15).
const int netlinkKobjectUevent = 15;

/// Uevent multicast group bit: **group 1 = 1<<0** (the kernel's
/// `kobject_uevent` sends with dst_group=1; group 2 is the udevd replay
/// in libudev's private binary format). Group 1 is the raw kernel text,
/// usable in containers and on Android; both the bind `nl_groups` and
/// the peer validation (rejecting forged user-space unicast) use it.
const int kobjectUeventGroupKernel = 1;

// ---------------------------------------------------------------------------
// open(2) flags and errno (asm-generic values, identical everywhere)
// ---------------------------------------------------------------------------

/// `AT_FDCWD` (openat dirfd — paths resolve against the CWD).
const int atFdCwd = -100;

/// `O_RDWR` — **the write permission is mandatory**: poll's EPOLLOUT
/// completion bit is only set for write-mode fds.
const int oRdwr = 0x0002;

/// `O_CLOEXEC` (asm-generic 0o2000000).
const int oCloexec = 0x80000;

/// `SEEK_SET` (0) — the seek base for descriptor blob reads (a fresh
/// fd is already at 0; the explicit rewind is defensive).
const int seekSet = 0;

/// errno values (asm-generic, identical everywhere; consumers below).
const int eperm = 1;
const int enoent = 2;

/// EINTR (4) — the pump's poll / read / REAPURBNDELAY interrupted by a
/// signal (retry face).
const int eintr = 4;

/// EAGAIN (11) — REAPURBNDELAY drained marker (empty completed queue).
const int eagain = 11;

/// ENOMEM (12) — the typical mmap DMA allocation failure (the usbfs
/// global memory limit refusing).
const int enomem = 12;
const int enxio = 6;
const int eacces = 13;
const int ebusy = 16;
const int enodev = 19;
const int einval = 22;
const int epipe = 32;
const int erofs = 30;
const int enodata = 61;
const int etime = 62;
const int eproto = 71;
const int eoverflow = 75;
const int eilseq = 84;

/// ENOBUFS (105) — a uevent storm overflowed the socket buffer:
/// recvfrom returns -1 (the kernel dropped uevents, no retransmit —
/// "should be handled in userspace") → the library's full-reset signal.
const int enobufs = 105;

/// ECOMM is **70** (104 is ECONNRESET — a real-value correction).
const int ecomm = 70;

/// ECONNRESET (104) — the completion code for in-flight URBs killed by
/// close/release finalization (see mapUrbCompletion for the typing).
const int econnreset = 104;
const int etimedout = 110;
const int ecanceled = 125;

/// ESHUTDOWN is **108** (not 128 — 128 is not a standard errno value):
/// logical unplug (`remove` attribute) reaps in-flight with -108; a
/// wrong value here would surface unknown instead of disconnected.
const int eshutdown = 108;

// ---------------------------------------------------------------------------
// usbfs structs (UAPI linux/usbdevice_fs.h; LP64 layout)
// ---------------------------------------------------------------------------

/// `struct usbdevfs_ctrltransfer` (24B): synchronous control params.
base class UsbdevfsCtrltransfer extends Struct {
  @Uint8()
  external int requestType;

  @Uint8()
  external int request;

  @Uint16()
  external int value;

  @Uint16()
  external int index;

  @Uint16()
  external int length;

  /// Timeout (ms; 0 = unlimited).
  @Uint32()
  external int timeout;

  /// Data buffer (IN = receive into / OUT = send from).
  external Pointer<Uint8> data;
}

/// `struct usbdevfs_disconnect_claim` (264B): atomic kick + claim.
base class UsbdevfsDisconnectClaim extends Struct {
  @Uint32()
  external int interfaceNumber;

  @Uint32()
  external int flags;

  /// Target driver name (NUL-terminated; under `EXCEPT_DRIVER` = the exception name "usbfs").
  @Array(256)
  external Array<Uint8> driver;
}

/// `struct usbdevfs_ioctl` (16B): interface-level forwarding.
base class UsbdevfsIoctlMsg extends Struct {
  @Int32()
  external int interfaceNumber;

  @Int32()
  external int ioctlCode;

  external Pointer<Void> data;
}

/// `struct usbdevfs_setinterface` (8B): alt-setting switch parameters.
///
/// Both fields are C `unsigned int`; the `@Uint32` annotations match
/// strictly (an old `@Int32` was ABI-equal in width and the values stay
/// in 0..255 — declaration precision only, zero behavior change).
base class UsbdevfsSetinterface extends Struct {
  @Uint32()
  external int interfaceNumber;

  @Uint32()
  external int altsetting;
}

/// `struct usbdevfs_urb` (fixed part 56B, LP64). The trailing iso
/// variable segment (`iso_frame_desc[]`) is unsupported — fixed part
/// only. Explicit pads keep the offsets: u16 pad @2–3 after the two u8s;
/// u32 pad @12–15 after flags; signr@44 ends at 48, already 8-aligned —
/// **no pad before usercontext**.
///
/// Memory ownership: owner-isolate allocated / freed (the kernel holds
/// the raw pointer from submit to reap — **never free before the
/// completion reconciliation**; see [usbdevfsDiscardUrb]).
base class UsbdevfsUrb extends Struct {
  /// URB type ([urbTypeBulk] etc. — the endpoint's real type).
  @Uint8()
  external int type;

  /// Endpoint address (direction bit 0x80 included).
  @Uint8()
  external int endpoint;

  // Alignment pad (offset 2–3).
  @Uint16()
  external int pad1;

  /// Kernel-filled completion errno (0 = success; see [mapUrbCompletion]).
  @Int32()
  external int status;

  /// Behavior flags (SHORT_NOT_OK / ZERO_PACKET etc. — always 0 here;
  /// short-packet semantics are covered by the library core).
  @Uint32()
  external int flags;

  // Alignment pad (offset 12–15).
  @Uint32()
  external int pad2;

  /// Data buffer (valid from submit to reap — native memory from the
  /// core's lease channel, or this layer's temporary block on the owned
  /// copy path).
  external Pointer<Uint8> buffer;

  /// OUT = length to send; IN = requested capacity (0 = ZLP).
  @Int32()
  external int bufferLength;

  /// Kernel-filled on completion: IN bytes received / OUT bytes ACKed.
  @Int32()
  external int actualLength;

  @Int32()
  external int startFrame;

  /// iso packet count / bulk stream id (union slot; always 0 here).
  @Int32()
  external int numberOfPackets;

  @Int32()
  external int errorCount;

  /// Completion signal (always 0 — completion goes through the pump).
  @Uint32()
  external int signr;

  /// Arbitrary user pointer — the reap uses it to find the owner-side
  /// in-flight record (the transferId; nusb stores a pointer likewise).
  external Pointer<Void> usercontext;
}

/// `struct pollfd` (8B, poll(2) argument — the pump's polling face).
base class Pollfd extends Struct {
  @Int32()
  external int fd;

  /// Requested event mask ([pollOut] etc.).
  @Int16()
  external int events;

  /// Returned event mask (kernel-filled after poll returns).
  @Int16()
  external int revents;
}

/// `struct sockaddr_nl` (12B, uapi linux/netlink.h): family @0 (u16),
/// pad @2 (**must be explicitly zeroed** — an EINVAL trap on bind),
/// pid @4 (0 = kernel), groups @8 (multicast mask). Also reused as the
/// recvfrom source (peer validation: pid 0 + group-1 bit = kernel).
base class SockaddrNl extends Struct {
  @Uint16()
  external int family;

  // Explicit pad (offset 2–3, always 0).
  @Uint16()
  external int pad;

  /// Peer port ID (0 on the kernel send side).
  @Uint32()
  external int pid;

  /// Multicast group mask (kernel kobject_uevent sends the group-1 bit).
  @Uint32()
  external int groups;
}

// ---------------------------------------------------------------------------
// libc bindings (process symbol table — libc is linked with the VM)
// ---------------------------------------------------------------------------

typedef _OpenatNative = Int32 Function(Int32, Pointer<Utf8>, Int32);
typedef _OpenatDart = int Function(int, Pointer<Utf8>, int);
typedef _CloseNative = Int32 Function(Int32);
typedef _CloseDart = int Function(int);
typedef _IoctlNative = Int32 Function(Int32, IntPtr, Pointer<Void>);
typedef _IoctlDart = int Function(int, int, Pointer<Void>);
typedef _ErrnoLocNative = Pointer<Int32> Function();
typedef _ErrnoLocDart = Pointer<Int32> Function();
typedef _PollNative = Int32 Function(Pointer<Pollfd>, Uint64, Int32);
typedef _PollDart = int Function(Pointer<Pollfd>, int, int);
typedef _Pipe2Native = Int32 Function(Pointer<Int32>, Int32);
typedef _Pipe2Dart = int Function(Pointer<Int32>, int);
typedef _WriteNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _WriteDart = int Function(int, Pointer<Uint8>, int);
typedef _ReadNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _ReadDart = int Function(int, Pointer<Uint8>, int);
typedef _SocketNative = Int32 Function(Int32, Int32, Int32);
typedef _SocketDart = int Function(int, int, int);
typedef _BindNative = Int32 Function(Int32, Pointer<SockaddrNl>, Uint32);
typedef _BindDart = int Function(int, Pointer<SockaddrNl>, int);

/// recvfrom with the full six-parameter signature (omitting the trailing
/// addrlen leaves the kernel copyout unwritten — the source check then
/// fails EFAULT intermittently).
typedef _RecvfromNative =
    IntPtr Function(
      Int32,
      Pointer<Uint8>,
      IntPtr,
      Int32,
      Pointer<SockaddrNl>,
      Pointer<Uint32>,
    );
typedef _RecvfromDart =
    int Function(
      int,
      Pointer<Uint8>,
      int,
      int,
      Pointer<SockaddrNl>,
      Pointer<Uint32>,
    );

/// mmap(2) six args (LP64: size_t / off_t both 8B) — addr always nullptr
/// (kernel-chosen), offset always 0.
typedef _MmapNative =
    Pointer<Void> Function(Pointer<Void>, IntPtr, Int32, Int32, Int32, IntPtr);
typedef _MmapDart =
    Pointer<Void> Function(Pointer<Void>, int, int, int, int, int);
typedef _LseekNative = IntPtr Function(Int32, IntPtr, Int32);
typedef _LseekDart = int Function(int, int, int);

typedef _MunmapNative = Int32 Function(Pointer<Void>, IntPtr);
typedef _MunmapDart = int Function(Pointer<Void>, int);

final DynamicLibrary _libc = DynamicLibrary.process();
final _OpenatDart _openat = _libc.lookupFunction<_OpenatNative, _OpenatDart>(
  'openat',
);
final _CloseDart _closeFd = _libc.lookupFunction<_CloseNative, _CloseDart>(
  'close',
);
final _IoctlDart _ioctl = _libc.lookupFunction<_IoctlNative, _IoctlDart>(
  'ioctl',
);
final _ErrnoLocDart _errnoLocation = _libc.providesSymbol('__errno_location')
    ? _libc.lookupFunction<_ErrnoLocNative, _ErrnoLocDart>('__errno_location')
    : _libc.lookupFunction<_ErrnoLocNative, _ErrnoLocDart>(
        '__errno',
      ); // bionic's primary name (Android) — glibc / musl both have
// __errno_location; desktop behavior unchanged, resolved once at load.
final _PollDart _poll = _libc.lookupFunction<_PollNative, _PollDart>('poll');
final _Pipe2Dart _pipe2 = _libc.lookupFunction<_Pipe2Native, _Pipe2Dart>(
  'pipe2',
);
final _WriteDart _writeFd = _libc.lookupFunction<_WriteNative, _WriteDart>(
  'write',
);
final _ReadDart _readFd = _libc.lookupFunction<_ReadNative, _ReadDart>('read');
final _SocketDart _socket = _libc.lookupFunction<_SocketNative, _SocketDart>(
  'socket',
);
final _BindDart _bind = _libc.lookupFunction<_BindNative, _BindDart>('bind');
final _RecvfromDart _recvfrom = _libc
    .lookupFunction<_RecvfromNative, _RecvfromDart>('recvfrom');
final _MmapDart _mmap = _libc.lookupFunction<_MmapNative, _MmapDart>('mmap');
final _MunmapDart _munmap = _libc.lookupFunction<_MunmapNative, _MunmapDart>(
  'munmap',
);
final _LseekDart _lseek = _libc.lookupFunction<_LseekNative, _LseekDart>(
  'lseek',
);

/// This syscall's errno (read immediately after the call — see library doc).
int currentErrno() => _errnoLocation().value;

/// poll(2): block on an fd set (negative timeoutMs = forever; 0 =
/// immediate). Returns the ready count (0 = timeout; -1 = read
/// [currentErrno] — the pump retries on EINTR).
int usbfsPoll(Pointer<Pollfd> fds, int nfds, int timeoutMs) =>
    _poll(fds, nfds, timeoutMs);

/// pipe2(2): build the wake pipe (0 / -1, read [currentErrno]) — `fds[0]`
/// read end (pump-held), `fds[1]` write end (owner-held).
int usbfsPipe2(Pointer<Int32> fds, int flags) => _pipe2(fds, flags);

/// write(2): wake-pipe command write (returns bytes written; writes
/// within PIPE_BUF are atomic — an 8-byte command is always whole).
int usbfsWrite(int fd, Pointer<Uint8> buf, int count) =>
    _writeFd(fd, buf, count);

/// read(2): wake-pipe command read (blocking, single frame; 0 = EOF).
int usbfsRead(int fd, Pointer<Uint8> buf, int count) => _readFd(fd, buf, count);

// ---------------------------------------------------------------------------
// netlink uevent socket (watch registration synchronous section)
// ---------------------------------------------------------------------------

/// Build a non-blocking `NETLINK_KOBJECT_UEVENT` group-1 socket (socket +
/// bind; failures are decidable in the synchronous section — one of the
/// contracted registration failure channels). Throws [StateError] with
/// the errno (failure face = netlink-less kernel / extreme container —
/// not a permission family: group-1 multicast needs no privilege).
int netlinkUeventSocket() {
  final fd = _socket(
    afNetlink,
    sockRaw | sockCloexec | sockNonblock,
    netlinkKobjectUevent,
  );
  if (fd < 0) {
    throw StateError(
      'dusb: NETLINK_KOBJECT_UEVENT socket creation failed (errno '
      '${currentErrno()}) — hotplug registration unavailable',
    );
  }
  final addr = calloc<SockaddrNl>();
  try {
    addr.ref
      ..family = afNetlink
      ..pad = 0
      ..pid = 0
      ..groups = kobjectUeventGroupKernel;
    if (_bind(fd, addr, sizeOf<SockaddrNl>()) < 0) {
      final errno = currentErrno();
      _closeFd(fd); // discard the half-open socket
      throw StateError(
        'dusb: uevent netlink bind (group 1) failed (errno $errno) '
        '— hotplug registration unavailable',
      );
    }
    return fd;
  } finally {
    calloc.free(addr);
  }
}

/// recvfrom(2): pump-side uevent read (loop to EAGAIN after POLLIN on the
/// non-blocking watch socket). Returns ≥0 = message bytes; on -1 read
/// [currentErrno] (EAGAIN = drained, ENOBUFS = reset signal, EINTR = retry).
int netlinkRecvfrom(
  int fd,
  Pointer<Uint8> buf,
  int len,
  Pointer<SockaddrNl> src,
  Pointer<Uint32> srcLen,
) => _recvfrom(fd, buf, len, 0, src, srcLen);

// ---------------------------------------------------------------------------
// Device node open and ioctl wrappers
// ---------------------------------------------------------------------------

/// `/dev/bus/usb/{bus:03d}/{devnum:03d}` node path (devtmpfs creates
/// it from the device numbers).
String usbDeviceNodePath(int bus, int devnum) =>
    '/dev/bus/usb/${bus.toString().padLeft(3, '0')}/'
    '${devnum.toString().padLeft(3, '0')}';

/// Open the device node (`O_RDWR | O_CLOEXEC` — the write bit is the
/// prerequisite for EPOLLOUT notifications). Failures throw the mapped
/// exception ([mapOpenErrno]).
int usbfsOpenDeviceNode(int bus, int devnum) {
  final path = usbDeviceNodePath(bus, devnum).toNativeUtf8();
  try {
    final fd = _openat(atFdCwd, path, oRdwr | oCloexec);
    if (fd < 0) {
      throw mapOpenErrno(
        currentErrno(),
        'opening ${usbDeviceNodePath(bus, devnum)}',
      );
    }
    return fd;
  } finally {
    calloc.free(path);
  }
}

/// Close an fd (close(2) — errors ignored: the kernel auto-releases all
/// claims and destroys all URBs; the fd lifetime is the backstop).
void usbfsClose(int fd) {
  _closeFd(fd);
}

/// Raw ioctl (return value = syscall result; < 0 → read [currentErrno]).
int usbfsIoctl(int fd, int request, Pointer<Void> arg) =>
    _ioctl(fd, request, arg);

// ---------------------------------------------------------------------------
// mmap DMA region (native alloc/reclaim for pool slots; the URB submit
// face needs no change — the kernel recognizes mmap regions by buffer
// address and maps DMA directly)
// ---------------------------------------------------------------------------

/// mmap(2): allocate a [length]-byte DMA region on the device fd
/// (PROT_READ|WRITE + MAP_SHARED + offset 0). Failure (MAP_FAILED)
/// returns nullptr with [currentErrno] — typically [enomem]: the usbfs
/// global memory limit (16MB default, `usbfs_memory_mb`). Lifetime is
/// dual-counted with in-flight URBs; no UAF after munmap.
Pointer<Uint8> usbfsMmapDma(int fd, int length) {
  final addr = _mmap(nullptr, length, protRead | protWrite, mapShared, fd, 0);
  return addr.address == mapFailedAddress ? nullptr : addr.cast<Uint8>();
}

/// munmap(2): DMA region reclaim (per slot during pool reclaim). Errors
/// ignored: the kernel tears down page-aligned by length, and closing
/// the fd also removes leftover mappings (a late munmap is harmless).
void usbfsMunmap(Pointer<Uint8> addr, int length) {
  _munmap(addr.cast<Void>(), length);
}

/// `USBDEVFS_GET_CAPABILITIES` convenience: returns the capability mask;
/// ioctl failure (disconnected fd -ENODEV etc.) returns null — callers
/// conservatively fall back to the malloc pool.
int? usbfsCapabilities(int fd) {
  final caps = calloc<Uint32>();
  try {
    final rc = usbfsIoctl(fd, usbdevfsGetCapabilities, caps.cast<Void>());
    return rc >= 0 ? caps.value : null;
  } finally {
    calloc.free(caps);
  }
}

/// `USBDEVFS_GET_SPEED` speed code → [UsbSpeed] (pure): 1=Low 2=Full
/// 3=High 5=Super 6=SuperPlus. **4 = wireless USB, unmapped** → null;
/// 0 / unknown codes → null. Callers degrade null to
/// `UsbSpeed.unknown` (missing data beats fabricated data).
UsbSpeed? usbSpeedFromGetSpeedCode(int code) => switch (code) {
  1 => UsbSpeed.low,
  2 => UsbSpeed.full,
  3 => UsbSpeed.high,
  5 => UsbSpeed.superSpeed,
  6 => UsbSpeed.superSpeedPlus,
  _ => null,
};

/// One-time fd speed snapshot (fromFd construction): the
/// `USBDEVFS_GET_SPEED` ioctl; failures (pre-v6.3 `ENOTTY` /
/// open→disconnect race) and unmapped codes degrade to
/// `UsbSpeed.unknown` — snapshot semantics (cached in the handle), not a
/// per-call live face.
UsbSpeed usbfsSpeedOfFd(int fd) {
  final code = usbfsIoctl(fd, usbdevfsGetSpeed, nullptr);
  if (code < 0) return UsbSpeed.unknown;
  return usbSpeedFromGetSpeedCode(code) ?? UsbSpeed.unknown;
}

/// mmap capability **trial-mapping** probe: `GET_CAPABILITIES` only
/// proves the **kernel** supports usbfs mmap — an Android app sandbox's
/// SELinux policy can still answer usbfs mmap with **EACCES**. The bit
/// alone would let the pool claim `isZeroCopy=true` while every
/// allocation fails (and claiming true then silently degrading is
/// forbidden) — hence fromFd gates on "capability bit **and** a one-page
/// trial mapping"; failure degrades honestly to the malloc pool
/// (probing at construction, not a silent degradation).
bool usbfsTrialMmapOk(int fd) {
  final addr = usbfsMmapDma(fd, 4096);
  if (addr == nullptr) return false;
  usbfsMunmap(addr, 4096);
  return true;
}

/// Full descriptor blob from the usbfs node `read(2)`: seek(0) + loop
/// read to EOF — the 18-byte device header + concatenated configs (each
/// wTotalLength long). Zero device round trips; the source is the
/// kernel's enumeration-time cache (no device response involved).
///
/// `usbdev_read` returns partial reads on **descriptor segment
/// boundaries**, so looping to 0 bytes = fully received. Failures
/// (-ENODEV / other errnos) surface via [mapDescriptorBlobReadErrno];
/// EINTR is retried away.
Uint8List usbfsReadDescriptorBlob(int fd) {
  if (_lseek(fd, 0, seekSet) < 0) {
    throw mapDescriptorBlobReadErrno(
      currentErrno(),
      'lseek(descriptor blob rewind to 0)',
    );
  }
  final chunks = <Uint8List>[];
  var total = 0;
  final buf = calloc<Uint8>(4096);
  try {
    while (true) {
      final n = _readFd(fd, buf, 4096);
      if (n == 0) break; // EOF — fully received
      if (n < 0) {
        final errno = currentErrno();
        if (errno == eintr) continue;
        throw mapDescriptorBlobReadErrno(errno, 'read(descriptor blob)');
      }
      // Copy out of the FFI buffer immediately (the next read overwrites).
      final chunk = Uint8List.fromList(buf.asTypedList(n));
      chunks.add(chunk);
      total += n;
    }
  } finally {
    calloc.free(buf);
  }
  final out = Uint8List(total);
  var offset = 0;
  for (final chunk in chunks) {
    out.setRange(offset, offset + chunk.length, chunk);
    offset += chunk.length;
  }
  return out;
}

// ---------------------------------------------------------------------------
// errno → exception-family mapping (device-level family; pure
// functions, zero FFI — golden-vector anchors)
// ---------------------------------------------------------------------------

/// open(2) face: node-open failure mapping.
UsbException mapOpenErrno(int errno, String what) => switch (errno) {
  // ENOENT = devtmpfs node gone after unplug (re-enumeration included);
  // ENODEV / ENXIO = node present but kernel device gone (removal race).
  enoent || enodev || enxio => UsbDisconnectedException(
    'dusb: device gone during $what (unplugged, or re-enumerated to another address)',
    osErrorCode: errno,
  ),
  eacces || eperm || erofs => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno) — an unprivileged '
    'user needs a udev rule to grant access (e.g. under '
    '/etc/udev/rules.d/: SUBSYSTEM=="usb", ATTRS{idVendor}=="xxxx", '
    'ATTRS{idProduct}=="yyyy", MODE="0666", then udevadm control --reload '
    '&& udevadm trigger), or run as root',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

/// claim face (`CLAIMINTERFACE` / `DISCONNECT_CLAIM`).
UsbException mapClaimErrno(int errno, String what) => switch (errno) {
  // EINVAL = interface number nonexistent / over 32; ENOENT likewise.
  einval || enoent => UsbNotFoundException(
    'dusb: $what — interface number nonexistent (device unconfigured, or outside its interface face)',
    osErrorCode: errno,
  ),
  ebusy => UsbBusyException(
    'dusb: $what — interface held by a kernel driver or another handle of '
    'this process (-EBUSY); a kernel-driver hold is taken over atomically '
    'via detachAndClaimInterface',
    osErrorCode: errno,
  ),
  enodev => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  eacces || eperm => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno — fd downgrade face / node permissions)',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

/// detach face (`USBDEVFS_IOCTL{DISCONNECT}`): null = idempotent success
/// (ENODATA = no driver was bound in the first place).
UsbException? mapDetachErrno(int errno, String what) => switch (errno) {
  enodata => null,
  einval || enoent => UsbNotFoundException(
    'dusb: $what — interface number nonexistent',
    osErrorCode: errno,
  ),
  enodev => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  eacces || eperm => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno)',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

/// attach face (`USBDEVFS_IOCTL{CONNECT}`): null = idempotent success
/// (EBUSY is one code with three meanings kernel-side — already bound /
/// this fd holds the claim / another fd does; already bound = target
/// state reached, claim-held = silent no-op until released).
UsbException? mapAttachErrno(int errno, String what) => switch (errno) {
  ebusy => null,
  enodev => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  einval || enoent => UsbNotFoundException(
    'dusb: $what — interface number nonexistent',
    osErrorCode: errno,
  ),
  eacces || eperm => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno)',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

/// ep0 control completion face (the -1+errno shape of
/// `USBDEVFS_CONTROL`; device-level family + Fault rows). STALL / Fault
/// rows surface as control-specific subtypes (UsbControlException marker
/// interface); [mapClearHaltErrno] throws the parent types, unentangled.
UsbException mapControlErrno(int errno, String what) => switch (errno) {
  epipe => UsbControlStallException(
    'dusb: $what rejected by the device with STALL (request unsupported, or missing index)',
    osErrorCode: errno,
  ),
  // Control-transfer timeout (device-level — no partial-data semantics).
  etimedout => UsbControlTimeoutException(
    'dusb: $what control transfer timed out',
    osErrorCode: errno,
  ),
  // Link-error family (babble / CRC / no response — Fault rows; the
  // control face maps these to Fault like macOS Overrun/NotResponding).
  etime || eproto || eilseq || eoverflow || ecomm => UsbControlFaultException(
    'dusb: $what link error (errno $errno)',
    osErrorCode: errno,
  ),
  enodev || eshutdown => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  ecanceled => UsbTransferCancelledException(
    'dusb: $what cancelled',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

/// Control URB completion face: `urb.status` at reap → device-level
/// exception.
///
/// URBs have no kernel timeout field — the user-space Dart Timer is the
/// only timeout source; its landing shape = the Timer setting [timedOut]
/// + `DISCARDURB` → a cancel-family reap code (-ECANCELED / -ENOENT /
/// kill -ECONNRESET). The cancel family and timedOut **type the outcome
/// jointly** (first trigger wins): set = `UsbControlTimeoutException`,
/// unset = close/release's `UsbTransferCancelledException`. timedOut
/// only affects the cancel family — a real completion (STALL /
/// disconnect / Fault) keeps its true type. Other errnos pass through
/// [mapControlErrno].
UsbException mapControlUrbCompletion(
  int status, {
  required bool timedOut,
  required String what,
}) {
  final errno = -status;
  const cancelFamily = {ecanceled, enoent, econnreset};
  if (cancelFamily.contains(errno)) {
    return timedOut
        ? UsbControlTimeoutException(
            'dusb: $what control transfer timed out (timeout expired; '
            'settled by the user-space timer\'s cancel)',
            osErrorCode: errno,
          )
        : UsbTransferCancelledException(
            'dusb: $what cancelled (close/release teardown)',
            osErrorCode: errno,
          );
  }
  return mapControlErrno(errno, what);
}

/// Control URB SETUP 8-byte block: bmRequestType | bRequest | wValue LE
/// | wIndex LE | wLength LE (USB spec 9.3 — the first 8 bytes of the urb
/// buffer are the SETUP packet).
Uint8List controlSetupBlock({
  required int requestType,
  required int request,
  required int value,
  required int index,
  required int wLength,
}) => Uint8List.fromList([
  requestType & 0xff,
  request & 0xff,
  value & 0xff,
  (value >> 8) & 0xff,
  index & 0xff,
  (index >> 8) & 0xff,
  wLength & 0xff,
  (wLength >> 8) & 0xff,
]);

/// Alt-setting switch face (`USBDEVFS_SETINTERFACE`): EINVAL covers both
/// "alt nonexistent / interface nonexistent" states, folded into NotFound
/// (the kernel uses EINVAL for both — precise typing is possible).
UsbException mapSetInterfaceErrno(int errno, String what) => switch (errno) {
  einval || enoent => UsbNotFoundException(
    'dusb: $what — alt setting / interface nonexistent',
    osErrorCode: errno,
  ),
  enodev => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  ebusy => UsbBusyException(
    'dusb: $what — interface busy (-EBUSY)',
    osErrorCode: errno,
  ),
  eacces || eperm => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno)',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

UsbException _unknown(int errno, String what) => UsbUnknownException(
  'dusb: $what failed (errno $errno)',
  osErrorCode: errno,
);

/// Descriptor blob `read(2)` face: the disconnect family → Disconnected
/// (the kernel's `usbdev_read` returns -ENODEV for unplugged devices);
/// everything else off-table → Unknown — the read path has no STALL /
/// timeout semantics (those belong to the control completion family), so
/// no cross-family mapping (EINTR is retried away in the loop).
UsbException mapDescriptorBlobReadErrno(int errno, String what) =>
    errno == enodev || errno == eshutdown
    ? UsbDisconnectedException(
        'dusb: device disconnected during $what',
        osErrorCode: errno,
      )
    : _unknown(errno, what);

// ---------------------------------------------------------------------------
// Transfer-lane mapping (completion list / submit side)
// ---------------------------------------------------------------------------

/// URB completion face: `urb.status` at reap (0 = success → null;
/// negative errno) → backend transfer error category.
///
/// Unlink cancellation (DISCARDURB) lands -ECANCELED (started) or
/// -ENOENT (not yet); close/release kills land -ECONNRESET — all three
/// fold into the Cancelled row. reset/setconfig self-inflicted
/// finalization (in-flight landing -ESHUTDOWN) **does not take this
/// table's rewrite path** — -ESHUTDOWN shares the code with release
/// kills and is not classifiable by value; the owner synthesizes the
/// invalidated finalization right after the ioctl returns, and the late
/// real reap is dropped via the missing table entry.
BackendTransferError? mapUrbCompletion(int status) {
  if (status == 0) return null; // success
  final errno = -status; // negative errno → positive, reusing the constants
  return switch (errno) {
    epipe => BackendTransferError.stall,
    enodev || eshutdown => BackendTransferError.disconnected,
    ecanceled || enoent || econnreset => BackendTransferError.cancelled,
    etime ||
    eproto ||
    eilseq ||
    eoverflow ||
    ecomm => BackendTransferError.fault,
    // -EINVAL = kernel-side parameter-validation rejection (the invalid
    // category; reachable as a completion since control URBs).
    einval => BackendTransferError.invalid,
    // -ETIMEDOUT = kernel timeout completion (defensive row; typed as
    // timedOut rather than Cancelled — the user-visible timeout exception
    // matches the convenience-layer timeout).
    etimedout => BackendTransferError.timedOut,
    // Off-table completion statuses carry the code as unknown.
    _ => BackendTransferError.unknown,
  };
}

/// URB submit face (`SUBMITURB` -1+errno → acceptance-failure signal):
/// the disconnect family → disconnected (ENXIO included, as in
/// [mapResetErrno] — the node-vanished shape); the rest (ENOMEM /
/// EBUSY = no claim on this fd / EINVAL = parameters) → other (the
/// completion callback is still delivered asynchronously, no FIFO slot).
BackendTransferError mapSubmitErrno(int errno) =>
    errno == enodev || errno == eshutdown || errno == enxio
    ? BackendTransferError.disconnected
    : BackendTransferError.other;

/// `CLEAR_HALT` face: ENODEV/ESHUTDOWN = device gone; EINVAL/ENOENT =
/// endpoint nonexistent (not in the current configuration's interface
/// face); EPIPE = the device STALLed the CLEAR_FEATURE request itself
/// (typically the endpoint was never halted — typed honestly); the
/// link-error family (EPROTO etc.) = the ioctl's internal ep0 control
/// URB completion passing through → Fault, matching the
/// [mapControlErrno] link row (code value alone cannot attribute).
UsbException mapClearHaltErrno(int errno, String what) => switch (errno) {
  enodev || eshutdown => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  einval || enoent => UsbNotFoundException(
    'dusb: $what — endpoint nonexistent (address outside the current configuration\'s interface face)',
    osErrorCode: errno,
  ),
  epipe => UsbStallException(
    'dusb: $what rejected by the device with STALL (the endpoint may never have been halted)',
    osErrorCode: errno,
  ),
  etime || eproto || eilseq || eoverflow || ecomm => UsbFaultException(
    'dusb: $what link error (errno $errno)',
    osErrorCode: errno,
  ),
  eacces || eperm => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno)',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

/// `RESET` face: ENODEV/ESHUTDOWN/ENXIO = device gone; EINTR =
/// signal-interrupted (callers retry — not silenced here). RESET has no
/// claim mutual exclusion (it succeeds while holding one); the remaining
/// EBUSY cases are the kernel-driver / authentication family.
UsbException mapResetErrno(int errno, String what) => switch (errno) {
  enodev || eshutdown || enxio => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  ebusy => UsbBusyException(
    'dusb: $what busy (held by a kernel driver / the authentication-state family)',
    osErrorCode: errno,
  ),
  eacces || eperm => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno)',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};

/// `SETCONFIGURATION` face: EBUSY = any fd holds a claim (**including
/// the caller's own** — device-global kernel state; the own-handle
/// precheck caught that already, so EBUSY here = another handle /
/// process / kernel driver); EINVAL = value nonexistent; disconnect as
/// usual.
UsbException mapSetConfigErrno(int errno, String what) => switch (errno) {
  ebusy => UsbBusyException(
    'dusb: $what — a device interface is claimed by another handle / '
    'process / kernel driver (-EBUSY; device-global state)',
    osErrorCode: errno,
  ),
  einval => UsbNotFoundException(
    'dusb: $what — configuration value nonexistent',
    osErrorCode: errno,
  ),
  enodev || eshutdown => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: errno,
  ),
  eacces || eperm => UsbPermissionDeniedException(
    'dusb: permission denied for $what (errno $errno)',
    osErrorCode: errno,
  ),
  _ => _unknown(errno, what),
};
