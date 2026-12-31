// Linux usbfs FFI-layer pure-logic regression: ioctl number constants,
// byte-level LP64 struct layouts, errno mapping families, URB completion
// and submit-side mappings, and bmRequestType assembly.
//
// The imports include FFI bindings — top-level lazy evaluation
// (DynamicLibrary.process() deferred to first use) makes the import safe
// on non-Linux platforms, so the pure functions run everywhere. Vectors
// are based on the kernel UAPI headers (usbdevice_fs.h, asm-generic
// poll.h/errno.h, and the LP64 _IOC encoding).
//
// Layout scope caveat: the ioctl-number group (LP64 _IOC encoding) and
// the struct-layout group (hardcoded sizeOf/offsets/LE byte order) hold
// only on LP64 little-endian hosts — the CI matrix is all LP64-LE; on
// other hosts those two groups' values would be wrong (ruled: a
// header-scoped caveat rather than a skip).
import 'dart:ffi';

import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/control_request_type.dart';
import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:dusb/src/transfer.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

void main() {
  group(
    'ioctl number constants (LP64 _IOC encoding dir<<30|size<<16|type<<8|nr)',
    () {
      test('golden vectors (type always U=0x55)', () {
        // USBDEVFS_CONTROL: IOWR(U, 0, 24B).
        expect(usbdevfsControl, 0xC0185500);
        // SETINTERFACE: IOR(U, 4, 8B).
        expect(usbdevfsSetInterface, 0x80085504);
        // USBDEVFS_IOCTL: IOWR(U, 18, 16B).
        expect(usbdevfsIoctl, 0xC0105512);
        // CLAIMINTERFACE: IOR(U, 15, 4B).
        expect(usbdevfsClaimInterface, 0x8004550F);
        // RELEASEINTERFACE: IOR(U, 16, 4B).
        expect(usbdevfsReleaseInterface, 0x80045510);
        // DISCONNECT_CLAIM: IOR(U, 27, 264B).
        expect(usbdevfsDisconnectClaim, 0x8108551B);
        // Forwarded codes (not _IOC-encoded — bare data-side values for
        // USBDEVFS_IOCTL).
        expect(usbdevfsDisconnect, 0x5516);
        expect(usbdevfsConnect, 0x5517);
        expect(disconnectClaimExceptDriver, 0x02);
      });

      test('transfer-plane ioctl numbers (type always U=0x55)', () {
        // SUBMITURB: _IOR('U', 10, struct usbdevfs_urb=56B).
        expect(usbdevfsSubmitUrb, 0x8038550A);
        // REAPURBNDELAY: _IOW('U', 13, void*=8B).
        expect(usbdevfsReapUrbNdelay, 0x4008550D);
        // DISCARDURB: _IO('U', 11) — no size/dir bits.
        expect(usbdevfsDiscardUrb, 0x0000550B);
        // CLEAR_HALT: _IOR('U', 21, unsigned int) — nr=21 per the kernel
        // header usbdevice_fs.h:211, not 32.
        expect(usbdevfsClearHalt, 0x80045515);
        // RESET: _IO('U', 20).
        expect(usbdevfsReset, 0x00005514);
        // SETCONFIGURATION: _IOR('U', 5, unsigned int).
        expect(usbdevfsSetConfiguration, 0x80045505);
        // URB type constants (bulk / interrupt / control / iso); the kernel
        // auto-converts bulk-type URBs submitted on interrupt endpoints.
        expect(urbTypeBulk, 3);
        expect(urbTypeInterrupt, 1);
      });

      test('poll event bits and pipe flag (asm-generic/poll.h)', () {
        // usbfs signals URB completion via POLLOUT, not POLLIN — do not
        // copy libusb's POLLIN assumption; HUP/ERR/NVAL are always
        // reported.
        expect(pollIn, 0x001);
        expect(pollOut, 0x004);
        expect(pollErr, 0x008);
        expect(pollHup, 0x010);
        expect(pollNval, 0x020);
        expect(pipeCloexec, 0x80000);
      });

      test(
        'open flags and errno values (asm-generic, uniform across architectures)',
        () {
          expect(atFdCwd, -100);
          expect(oRdwr, 0x0002);
          expect(oCloexec, 0x80000);
          // eperm pin: the last errno used by the mapping surface without a
          // literal pin — eight eperm arms (open/claim/detach/attach/
          // setInterface/reset/setConfig/clearHalt) share this constant; a
          // wrong value would silently take the wrong branch in all of them
          // (same defense line as the ecomm/eshutdown literal corrections).
          expect(eperm, 1);
          expect(enoent, 2);
          expect(eintr, 4);
          expect(eagain, 11);
          expect(enxio, 6);
          expect(eacces, 13);
          expect(ebusy, 16);
          expect(enodev, 19);
          expect(einval, 22);
          expect(epipe, 32);
          expect(erofs, 30);
          expect(enodata, 61);
          expect(etime, 62);
          expect(eproto, 71);
          expect(eoverflow, 75);
          expect(eilseq, 84);
          // ECOMM=70 / ECONNRESET=104 are distinct rows — the literal vectors
          // pin each separately (a wrong ecomm value would collide with
          // ECONNRESET's Cancelled row).
          expect(ecomm, 70);
          expect(econnreset, 104);
          expect(ecomm, isNot(econnreset));
          expect(etimedout, 110);
          expect(ecanceled, 125);
          // ESHUTDOWN=108 (128 was a non-standard errno position; logical
          // unplug measurably reaps in-flight URBs with -108, whose UInt32
          // bit pattern is 0xffffff94).
          expect(eshutdown, 108);
          // ENOBUFS (asm-generic errno.h) — the recovery signal when a
          // group-1 uevent storm overflows the socket buffer.
          expect(enobufs, 105);
        },
      );

      test('netlink constants (asm-generic + uapi netlink.h)', () {
        // AF_NETLINK (asm-generic/socket.h = 16); SOCK_RAW=3, SOCK_CLOEXEC
        // shares the O_CLOEXEC value 0o2000000 (asm-generic/fcntl.h);
        // SOCK_NONBLOCK shares the O_NONBLOCK value 0o4000; protocol
        // NETLINK_KOBJECT_UEVENT=15 (uapi linux/netlink.h); group 1 =
        // 1<<0 (the kernel's kobject_uevent send side uses dst_group=1).
        expect(afNetlink, 16);
        expect(sockRaw, 3);
        expect(sockCloexec, 0x80000);
        expect(sockNonblock, 0x800);
        expect(netlinkKobjectUevent, 15);
        expect(kobjectUeventGroupKernel, 1);
      });

      test(
        'USBDEVFS_GET_CAPABILITIES: IOR(U, 26, u32) — confirmed via the fd-side disconnect',
        () {
          // Carrier for the POLLERR disconnect linkage: the fd-reuse defense
          // (a stale gone message must not kill a healthy fd).
          expect(usbdevfsGetCapabilities, 0x8004551A);
        },
      );

      test(
        'mmap family constants (asm-generic/mman-common.h + UAPI capability bits)',
        () {
          // PROT_READ=0x1 / PROT_WRITE=0x2 / MAP_SHARED=0x1 (asm-generic/
          // mman-common.h, uniform across architectures; MAP_PRIVATE=0x2 is
          // for contrast and is not coded).
          expect(protRead, 0x01);
          expect(protWrite, 0x02);
          expect(mapShared, 0x01);
          // USBDEVFS_CAP_MMAP = 1<<5 (uapi usbdevice_fs.h — devio.c's
          // proc_get_capabilities includes it unconditionally, but old
          // kernels / extreme container shapes still require probing).
          expect(usbdevfsCapMmap, 0x20);
          // MAP_FAILED = (void*)-1 — the mmap(2) failure marker (not nullptr).
          expect(mapFailedAddress, -1);
        },
      );
    },
  );

  group('struct layouts (sizeOf + byte-level placement)', () {
    test('usbdevfs_ctrltransfer: 24B, u8/u8/u16×3/u32/ptr(aligned 16)', () {
      expect(sizeOf<UsbdevfsCtrltransfer>(), 24);
      final p = calloc<UsbdevfsCtrltransfer>();
      try {
        final data = calloc<Uint8>(4);
        try {
          p.ref
            ..requestType = 0x80
            ..request =
                6 // GET_DESCRIPTOR
            ..value =
                0x0300 // string index 0
            ..index =
                0x0409 // langid
            ..length = 4
            ..timeout = 5000
            ..data = data;
          final bytes = p.cast<Uint8>().asTypedList(24);
          // First 12 bytes as a golden vector (LE; timeout lands at 8-11 —
          // the sublist(8,12) assertion is exactly that slot); 12-15 are
          // alignment pad. Field order matches the kernel UAPI text:
          // bRequestType@0 / bRequest@1.
          expect(bytes.sublist(0, 4), [0x80, 0x06, 0x00, 0x03]);
          expect(bytes.sublist(4, 8), [0x09, 0x04, 0x04, 0x00]);
          expect(bytes.sublist(8, 12), [0x88, 0x13, 0x00, 0x00]); // 5000ms
          // The pointer lands at offset 16 (8-byte alignment) — LE byte
          // order.
          final ptrBytes = bytes.sublist(16, 24);
          var addr = 0;
          for (final b in ptrBytes.reversed) {
            addr = (addr << 8) | b;
          }
          expect(addr, data.address);
        } finally {
          calloc.free(data);
        }
      } finally {
        calloc.free(p);
      }
    });

    test(
      'usbdevfs_disconnect_claim: 264B, u32/u32/u8[256] (from offset 8)',
      () {
        expect(sizeOf<UsbdevfsDisconnectClaim>(), 264);
        final p = calloc<UsbdevfsDisconnectClaim>();
        try {
          final bytes = p.cast<Uint8>().asTypedList(264);
          bytes.fillRange(0, 264, 0);
          p.ref
            ..interfaceNumber = 2
            ..flags = disconnectClaimExceptDriver;
          // driver array written as in _claimAtomic: setRange on the byte
          // view (Array has no element access face).
          bytes.setRange(8, 13, 'usbfs'.codeUnits);
          expect(bytes.sublist(0, 4), [2, 0, 0, 0]);
          expect(bytes.sublist(4, 8), [0x02, 0, 0, 0]);
          // driver array starts at offset 8, NUL-terminated "usbfs".
          expect(bytes.sublist(8, 14), [0x75, 0x73, 0x62, 0x66, 0x73, 0x00]);
          expect(bytes.sublist(14), everyElement(0));
        } finally {
          calloc.free(p);
        }
      },
    );

    test('usbdevfs_ioctl: 16B and usbdevfs_setinterface: 8B', () {
      expect(sizeOf<UsbdevfsIoctlMsg>(), 16);
      expect(sizeOf<UsbdevfsSetinterface>(), 8);
      final m = calloc<UsbdevfsIoctlMsg>();
      try {
        m.ref
          ..interfaceNumber = 1
          ..ioctlCode = usbdevfsDisconnect
          ..data = nullptr;
        final bytes = m.cast<Uint8>().asTypedList(16);
        expect(bytes.sublist(0, 4), [1, 0, 0, 0]);
        expect(bytes.sublist(4, 8), [0x16, 0x55, 0x00, 0x00]);
        expect(bytes.sublist(8, 16), everyElement(0)); // nullptr
      } finally {
        calloc.free(m);
      }
      final s = calloc<UsbdevfsSetinterface>();
      try {
        s.ref
          ..interfaceNumber = 1
          ..altsetting = 3;
        final bytes = s.cast<Uint8>().asTypedList(8);
        expect(bytes, [1, 0, 0, 0, 3, 0, 0, 0]);
      } finally {
        calloc.free(s);
      }
    });

    test(
      'usbdevfs_urb: fixed section 56B, fields placed offset by offset (UAPI table)',
      () {
        expect(sizeOf<UsbdevfsUrb>(), 56);
        final u = calloc<UsbdevfsUrb>();
        final buffer = calloc<Uint8>(64);
        try {
          u.ref
            ..type = urbTypeBulk
            ..endpoint = 0x81
            ..status =
                -eshutdown // -108 = 0xFFFFFF94 (i32 LE — the reap code measured on logical unplug)
            ..buffer = buffer
            ..bufferLength = 64
            ..actualLength = 32
            ..usercontext = Pointer.fromAddress(0xBEEF);
          final b = u.cast<Uint8>().asTypedList(56);
          expect(b[0], 3); // type @0
          expect(b[1], 0x81); // endpoint @1
          expect(b.sublist(2, 4), everyElement(0)); // pad1 @2-3
          expect(b.sublist(4, 8), [0x94, 0xFF, 0xFF, 0xFF]); // status @4
          expect(b.sublist(8, 12), everyElement(0)); // flags @8 + pad2 @12-15
          // buffer pointer @16 (LE assembly).
          var addr = 0;
          for (final byte in b.sublist(16, 24).reversed) {
            addr = (addr << 8) | byte;
          }
          expect(addr, buffer.address);
          expect(b.sublist(24, 28), [64, 0, 0, 0]); // buffer_length @24
          expect(b.sublist(28, 32), [32, 0, 0, 0]); // actual_length @28
          // start_frame @32 / number_of_packets @36 / error_count @40 /
          // signr @44 — calloc zero-initialized.
          expect(b.sublist(32, 48), everyElement(0));
          // usercontext @48 (signr@44 ends at 48, exactly 8-aligned — no
          // pad).
          addr = 0;
          for (final byte in b.sublist(48, 56).reversed) {
            addr = (addr << 8) | byte;
          }
          expect(addr, 0xBEEF);
        } finally {
          calloc.free(u);
          calloc.free(buffer);
        }
      },
    );

    test('pollfd: 8B, fd @0 / events @4 / revents @6', () {
      expect(sizeOf<Pollfd>(), 8);
      final p = calloc<Pollfd>();
      try {
        p.ref
          ..fd = 7
          ..events = pollOut
          ..revents = pollOut | pollHup;
        final b = p.cast<Uint8>().asTypedList(8);
        expect(b.sublist(0, 4), [7, 0, 0, 0]);
        expect(b.sublist(4, 6), [0x04, 0x00]);
        expect(b.sublist(6, 8), [0x14, 0x00]); // 0x004|0x010 LE
      } finally {
        calloc.free(p);
      }
    });

    test(
      'sockaddr_nl: 12B, family @0 / pad @2 (always 0) / pid @4 / groups @8',
      () {
        // uapi linux/netlink.h — pad must be explicitly zeroed (an EINVAL
        // trap on bind).
        expect(sizeOf<SockaddrNl>(), 12);
        final nl = calloc<SockaddrNl>();
        try {
          nl.ref
            ..family = afNetlink
            ..pad = 0
            ..pid = 0
            ..groups = kobjectUeventGroupKernel;
          final b = nl.cast<Uint8>().asTypedList(12);
          expect(b.sublist(0, 2), [16, 0]);
          expect(b.sublist(2, 4), [0, 0], reason: 'pad explicitly zero');
          expect(b.sublist(4, 8), [0, 0, 0, 0]);
          expect(b.sublist(8, 12), [1, 0, 0, 0]);
        } finally {
          calloc.free(nl);
        }
      },
    );
  });

  group('device node paths', () {
    test('three-digit zero padding (devtmpfs layout)', () {
      expect(usbDeviceNodePath(4, 2), '/dev/bus/usb/004/002');
      expect(usbDeviceNodePath(1, 127), '/dev/bus/usb/001/127');
      expect(usbDeviceNodePath(12, 3), '/dev/bus/usb/012/003');
    });
  });

  group('errno → exception family mapping (async-semantics)', () {
    test(
      'mapOpenErrno: disconnect family / permission family (with the udev human-readable hint) / fallback',
      () {
        expect(mapOpenErrno(enoent, 'x'), isA<UsbDisconnectedException>());
        expect(mapOpenErrno(enodev, 'x'), isA<UsbDisconnectedException>());
        expect(mapOpenErrno(enxio, 'x'), isA<UsbDisconnectedException>());
        final denied = mapOpenErrno(eacces, 'opening /dev/bus/usb/004/002');
        expect(denied, isA<UsbPermissionDeniedException>());
        expect(denied.message, contains('udev'));
        expect(denied.message, contains('/dev/bus/usb/004/002'));
        expect(mapOpenErrno(eperm, 'x'), isA<UsbPermissionDeniedException>());
        expect(mapOpenErrno(erofs, 'x'), isA<UsbPermissionDeniedException>());
        final unk = mapOpenErrno(999, 'x');
        expect(unk, isA<UsbUnknownException>());
        expect(unk.osErrorCode, 999);
      },
    );

    test(
      'mapClaimErrno: NotFound / Busy / disconnect / permission / fallback',
      () {
        expect(mapClaimErrno(einval, 'x'), isA<UsbNotFoundException>());
        expect(mapClaimErrno(enoent, 'x'), isA<UsbNotFoundException>());
        final busy = mapClaimErrno(ebusy, 'claim of interface 0');
        expect(busy, isA<UsbBusyException>());
        expect(busy.message, contains('detachAndClaimInterface'));
        expect(mapClaimErrno(enodev, 'x'), isA<UsbDisconnectedException>());
        expect(mapClaimErrno(eacces, 'x'), isA<UsbPermissionDeniedException>());
        expect(mapClaimErrno(eperm, 'x'), isA<UsbPermissionDeniedException>());
        expect(mapClaimErrno(999, 'x'), isA<UsbUnknownException>());
      },
    );

    test(
      'mapDetachErrno: ENODATA idempotent success (null); the rest throw as usual',
      () {
        expect(mapDetachErrno(enodata, 'x'), isNull);
        expect(mapDetachErrno(einval, 'x'), isA<UsbNotFoundException>());
        expect(mapDetachErrno(enodev, 'x'), isA<UsbDisconnectedException>());
        expect(
          mapDetachErrno(eacces, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
        expect(mapDetachErrno(999, 'x'), isA<UsbUnknownException>());
      },
    );

    test(
      'mapAttachErrno: EBUSY idempotent success (null); the rest throw as usual',
      () {
        expect(mapAttachErrno(ebusy, 'x'), isNull);
        expect(mapAttachErrno(einval, 'x'), isA<UsbNotFoundException>());
        expect(mapAttachErrno(enodev, 'x'), isA<UsbDisconnectedException>());
        expect(
          mapAttachErrno(eacces, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
        expect(mapAttachErrno(999, 'x'), isA<UsbUnknownException>());
      },
    );

    test('mapControlErrno: device-level family + the full Fault row table', () {
      // STALL / Fault rows surface as control-path-specific subtypes
      // (attached to the marker interface; the parent catch surface is
      // unchanged — additive).
      expect(mapControlErrno(epipe, 'x'), isA<UsbControlStallException>());
      expect(mapControlErrno(epipe, 'x'), isA<UsbControlException>());
      expect(
        mapControlErrno(etimedout, 'x'),
        isA<UsbControlTimeoutException>(),
      );
      for (final e in [etime, eproto, eilseq, eoverflow, ecomm]) {
        expect(
          mapControlErrno(e, 'x'),
          isA<UsbControlFaultException>(),
          reason: 'errno $e',
        );
        expect(
          mapControlErrno(e, 'x'),
          isA<UsbControlException>(),
          reason: 'errno $e',
        );
      }
      expect(mapControlErrno(enodev, 'x'), isA<UsbDisconnectedException>());
      expect(mapControlErrno(eshutdown, 'x'), isA<UsbDisconnectedException>());
      expect(
        mapControlErrno(ecanceled, 'x'),
        isA<UsbTransferCancelledException>(),
      );
      expect(mapControlErrno(999, 'x'), isA<UsbUnknownException>());
    });

    test(
      'mapControlUrbCompletion: cancellation family × timedOut combined typing',
      () {
        // The user-side Timer is the only timeout source (URBs have no
        // kernel timeout domain) — a timeout lands as DISCARDURB reaping a
        // cancellation-family code plus the timedOut flag, and the type is
        // decided by whichever fired first (same shape as the Windows
        // control path).
        for (final errno in [ecanceled, enoent, econnreset]) {
          expect(
            mapControlUrbCompletion(-errno, timedOut: true, what: 'x'),
            isA<UsbControlTimeoutException>(),
            reason: 'errno $errno + timedOut = timeout',
          );
          expect(
            mapControlUrbCompletion(-errno, timedOut: false, what: 'x'),
            isA<UsbTransferCancelledException>(),
            reason:
                'errno $errno without timedOut = close/release cancellation',
          );
        }
        // timedOut only types the cancellation family: genuine non-cancel
        // completions keep their real type (a race between the timeout
        // firing and true completion, first to hold wins — STALL /
        // disconnect are not overwritten by the timeout flag).
        expect(
          mapControlUrbCompletion(-epipe, timedOut: true, what: 'x'),
          isA<UsbStallException>(),
        );
        expect(
          mapControlUrbCompletion(-enodev, timedOut: true, what: 'x'),
          isA<UsbDisconnectedException>(),
        );
        // The literal 22 is an independent source of truth for ecanceled
        // (same rule as the eshutdown=108 correction).
        expect(
          mapControlUrbCompletion(-125, timedOut: true, what: 'x'),
          isA<UsbControlTimeoutException>(),
        );
      },
    );

    test('controlSetupBlock: SETUP 8-byte little-endian golden vectors', () {
      // Independent source of truth: USB spec 9.3 field order
      // (little-endian) bmRequestType | bRequest | wValue LE | wIndex LE |
      // wLength LE; samples are common lsusb capture shapes
      // (GET_DESCRIPTOR device / string, SET_INTERFACE, vendor).
      expect(
        controlSetupBlock(
          requestType: 0x80,
          request: 6,
          value: 0x0100,
          index: 0,
          wLength: 18,
        ),
        [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00],
        reason: 'GET_DESCRIPTOR device (wValue high byte type, low byte index)',
      );
      expect(
        controlSetupBlock(
          requestType: 0x80,
          request: 6,
          value: 0x0301,
          index: 0x0409,
          wLength: 255,
        ),
        [0x80, 0x06, 0x01, 0x03, 0x09, 0x04, 0xff, 0x00],
        reason: 'GET_DESCRIPTOR string (wIndex = LANGID)',
      );
      expect(
        controlSetupBlock(
          requestType: 0x81,
          request: 10,
          value: 0,
          index: 2,
          wLength: 1,
        ),
        [0x81, 0x0a, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00],
        reason: 'GET_INTERFACE (IN|Interface, the queryAltSetting carrier)',
      );
      expect(
        controlSetupBlock(
          requestType: 0x01,
          request: 0x0b,
          value: 1,
          index: 2,
          wLength: 0,
        ),
        [0x01, 0x0b, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00],
        reason: 'SET_INTERFACE (OUT, zero-data stage, wLength 0)',
      );
      expect(
        controlSetupBlock(
          requestType: 0x40,
          request: 0xff,
          value: 0xbeef,
          index: 0x0201,
          wLength: 512,
        ),
        [0x40, 0xff, 0xef, 0xbe, 0x01, 0x02, 0x00, 0x02],
        reason: 'vendor OUT — wValue/wIndex/wLength all little-endian',
      );
    });

    test(
      'nextLinuxControlId: high range + monotonic within the cycle + wraparound',
      () {
        // Isomorphic to the Windows control-id base: space-separated from
        // the core's transferIds (small monotonic integers from 1), so
        // completion dispatch routes by range.
        expect(kLinuxControlIdBase, 0x80000000);
        expect(nextLinuxControlId(0), 0x80000000);
        expect(nextLinuxControlId(1), 0x80000001);
        expect(nextLinuxControlId(0x7fffffff), 0xffffffff);
        // Low-bit wraparound (after 2^31 ids — the table has long since
        // turned over within one wrap cycle, no collision surface).
        expect(nextLinuxControlId(0x80000000), 0x80000000);
        // Regular core transferIds never fall into the control range.
        for (final id in [1, 2, 1000, 0x7fffffff]) {
          expect(id & kLinuxControlIdBase, 0, reason: 'transferId $id');
        }
      },
    );

    test(
      'mapSetInterfaceErrno: NotFound (EINVAL dual state) / Busy / disconnect / permission',
      () {
        expect(mapSetInterfaceErrno(einval, 'x'), isA<UsbNotFoundException>());
        expect(mapSetInterfaceErrno(enoent, 'x'), isA<UsbNotFoundException>());
        expect(mapSetInterfaceErrno(ebusy, 'x'), isA<UsbBusyException>());
        expect(
          mapSetInterfaceErrno(enodev, 'x'),
          isA<UsbDisconnectedException>(),
        );
        expect(
          mapSetInterfaceErrno(eacces, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
        expect(mapSetInterfaceErrno(999, 'x'), isA<UsbUnknownException>());
      },
    );
  });

  group('transfer-plane mapping (async-semantics completion list / submit side)', () {
    test(
      'mapUrbCompletion: full table + the ecomm/econnreset erratum discrimination',
      () {
        // 0 = success (null — successful completions skip exception
        // assembly).
        expect(mapUrbCompletion(0), isNull);
        expect(mapUrbCompletion(-epipe), BackendTransferError.stall);
        // Disconnect rows (a self-induced reset kill reaps -ESHUTDOWN, the
        // same code as the table row — self-induced teardown does not go
        // through the table; typing is by initiator-side context, see the
        // mapUrbCompletion comment).
        expect(mapUrbCompletion(-enodev), BackendTransferError.disconnected);
        expect(mapUrbCompletion(-eshutdown), BackendTransferError.disconnected);
        // eshutdown=108 literal vector (an independent source of truth
        // guards against same-source constants always passing: the stale
        // value 128 sent -108 to unknown; logical unplug measurably reaps
        // in-flight URBs with -108 — os error 0xffffff94 is its UInt32 bit
        // pattern).
        expect(mapUrbCompletion(-108), BackendTransferError.disconnected);
        // Cancelled rows: unlink already started / not yet started / killed
        // by close·release teardown.
        expect(mapUrbCompletion(-ecanceled), BackendTransferError.cancelled);
        expect(mapUrbCompletion(-enoent), BackendTransferError.cancelled);
        expect(mapUrbCompletion(-econnreset), BackendTransferError.cancelled);
        // Fault rows (link-error family) — the ecomm=70 correction vector:
        // a stale value of 104 would collide with econnreset and land in
        // Cancelled (wrong row).
        expect(mapUrbCompletion(-ecomm), BackendTransferError.fault);
        for (final errno in [etime, eproto, eilseq, eoverflow]) {
          expect(
            mapUrbCompletion(-errno),
            BackendTransferError.fault,
            reason: 'errno $errno',
          );
        }
        // Invalid row (`-EINVAL`, a category that used to fall into
        // unknown) — the einval=22 literal vector follows the
        // eshutdown=108 precedent (independent source of truth against
        // same-source constants always passing).
        expect(mapUrbCompletion(-einval), BackendTransferError.invalid);
        expect(mapUrbCompletion(-22), BackendTransferError.invalid);
        // timedOut row: the etimedout=110 literal vector follows the same
        // independent-truth paradigm as eshutdown=108 / einval=22.
        // Reachability is unproven — nusb's completion face types the same
        // code as a timeout, and dusb's timedOut category keeps the
        // user-visible UsbTimeoutException consistent with the
        // convenience-layer timeout.
        expect(mapUrbCompletion(-etimedout), BackendTransferError.timedOut);
        expect(mapUrbCompletion(-110), BackendTransferError.timedOut);
        // Off-table completion statuses → unknown.
        expect(mapUrbCompletion(-9999), BackendTransferError.unknown);
      },
    );

    test('urbTypeForEndpoint: bulk→3 / interrupt→1 (real type codes)', () {
      // Independent literal sources of truth (same discipline as the
      // errno vectors — guards against same-source constants always
      // passing): USBDEVFS_URB_TYPE_BULK=3 / _INTERRUPT=1
      // (usbdevice_fs.h UAPI). The real endpoint type is filled in
      // directly; the kernel auto-converts bulk-type URBs submitted on
      // interrupt endpoints.
      expect(urbTypeForEndpoint(UsbEndpointType.bulk), 3);
      expect(urbTypeForEndpoint(UsbEndpointType.interrupt), 1);
      // control / iso never reach the transfer seam (core-layer
      // endpoint-level enforcement — control has no endpoint face, iso is
      // out of scope): reaching this means a broken internal invariant,
      // so it throws honestly.
      expect(
        () => urbTypeForEndpoint(UsbEndpointType.control),
        throwsStateError,
      );
      expect(
        () => urbTypeForEndpoint(UsbEndpointType.isochronous),
        throwsStateError,
      );
    });

    test(
      'mapSubmitErrno: disconnect family (including ENXIO) → disconnected; the rest → other',
      () {
        expect(mapSubmitErrno(enodev), BackendTransferError.disconnected);
        expect(mapSubmitErrno(eshutdown), BackendTransferError.disconnected);
        // ENXIO joins the disconnect family like mapResetErrno does (the
        // node-vanished shape).
        expect(mapSubmitErrno(enxio), BackendTransferError.disconnected);
        // ENOMEM (genuinely unknown) / EBUSY (this fd never claimed) /
        // EINVAL (parameter domain).
        expect(mapSubmitErrno(12), BackendTransferError.other);
        expect(mapSubmitErrno(ebusy), BackendTransferError.other);
        expect(mapSubmitErrno(einval), BackendTransferError.other);
      },
    );

    test(
      'mapClearHaltErrno: disconnect / NotFound / Stall as-is / permission / fallback',
      () {
        expect(mapClearHaltErrno(enodev, 'x'), isA<UsbDisconnectedException>());
        expect(
          mapClearHaltErrno(eshutdown, 'x'),
          isA<UsbDisconnectedException>(),
        );
        expect(mapClearHaltErrno(einval, 'x'), isA<UsbNotFoundException>());
        expect(mapClearHaltErrno(enoent, 'x'), isA<UsbNotFoundException>());
        // Some devices answer CLEAR_FEATURE with STALL when the endpoint is
        // not halted — typed as-is; clearHalt is a standalone operation
        // outside the UsbControlException family: always the parent type,
        // never in the control marker surface.
        expect(mapClearHaltErrno(epipe, 'x'), isA<UsbStallException>());
        expect(
          mapClearHaltErrno(epipe, 'x'),
          isNot(isA<UsbControlException>()),
        );
        // Link-error family: unplugging while suspended passes through the
        // ioctl's internal control-URB kill code (measured errno 71 on
        // hardware) — Fault, aligned with mapControlErrno's link rows.
        expect(mapClearHaltErrno(eproto, 'x'), isA<UsbFaultException>());
        expect(
          mapClearHaltErrno(eproto, 'x'),
          isNot(isA<UsbControlException>()),
        );
        expect(
          mapClearHaltErrno(eacces, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
        expect(mapClearHaltErrno(999, 'x'), isA<UsbUnknownException>());
      },
    );

    test(
      'mapResetErrno: disconnect family (including ENXIO) / permission / fallback',
      () {
        expect(mapResetErrno(enodev, 'x'), isA<UsbDisconnectedException>());
        expect(mapResetErrno(eshutdown, 'x'), isA<UsbDisconnectedException>());
        expect(mapResetErrno(enxio, 'x'), isA<UsbDisconnectedException>());
        expect(mapResetErrno(eacces, 'x'), isA<UsbPermissionDeniedException>());
        // EBUSY row: reachable via kernel-driver / authentication states
        // (claim-held already ruled out) — the ebusy=16 literal vector
        // follows the 108 precedent; nusb also maps this to Busy.
        expect(mapResetErrno(ebusy, 'x'), isA<UsbBusyException>());
        expect(mapResetErrno(16, 'x'), isA<UsbBusyException>());
        // EINTR (signal interruption — the caller may retry) is not
        // silenced: it goes to unknown carrying the code.
        final eintrEx = mapResetErrno(eintr, 'x');
        expect(eintrEx, isA<UsbUnknownException>());
        expect(eintrEx.osErrorCode, eintr);
      },
    );

    test(
      'mapSetConfigErrno: Busy (another holder) / NotFound / disconnect / permission',
      () {
        final busy = mapSetConfigErrno(ebusy, 'x');
        expect(busy, isA<UsbBusyException>());
        expect(
          busy.message,
          contains('another handle'),
        ); // self-claims are intercepted before the call
        expect(mapSetConfigErrno(einval, 'x'), isA<UsbNotFoundException>());
        expect(mapSetConfigErrno(enodev, 'x'), isA<UsbDisconnectedException>());
        expect(
          mapSetConfigErrno(eacces, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
        expect(mapSetConfigErrno(999, 'x'), isA<UsbUnknownException>());
      },
    );
  });

  group('bmRequestType assembly (USB spec 9.3 bit fields)', () {
    UsbControlRequest req({
      UsbRequestType type = UsbRequestType.standard,
      UsbRecipient recipient = UsbRecipient.device,
    }) => UsbControlRequest(
      request: 6,
      value: 0x0100,
      index: 0,
      type: type,
      recipient: recipient,
    );

    test(
      'direction × type × recipient bit order (three-side consistency face)',
      () {
        expect(
          assembleControlRequestType(req(), isIn: true),
          0x80, // IN | standard | device
        );
        expect(assembleControlRequestType(req(), isIn: false), 0x00);
        expect(
          assembleControlRequestType(
            req(type: UsbRequestType.vendor),
            isIn: true,
          ),
          0xC0,
        );
        expect(
          assembleControlRequestType(
            req(recipient: UsbRecipient.interface),
            isIn: false,
          ),
          0x01,
        );
        expect(
          assembleControlRequestType(
            req(recipient: UsbRecipient.endpoint),
            isIn: true,
          ),
          0x82,
        );
        expect(
          assembleControlRequestType(
            req(type: UsbRequestType.klass, recipient: UsbRecipient.other),
            isIn: false,
          ),
          0x23,
        );
      },
    );
  });

  group(
    'second-code pins for shared branches (test-review batch: the other half of multi-code branches)',
    () {
      // Multi-code disjunction branches (a || b) asserted per code: testing
      // only one code leaves the other's omission or wrong value green.
      // Codes already tested elsewhere stay in their original groups; this
      // group completes the difference set (against the branch lists of the
      // switches in linux_usbfs.dart).
      test('attach: enoent (NotFound half) + eperm (permission half)', () {
        expect(
          mapAttachErrno(enoent, 'x'),
          isA<UsbNotFoundException>(),
          reason: 'the enoent half of the einval || enoent row',
        );
        expect(
          mapAttachErrno(eperm, 'x'),
          isA<UsbPermissionDeniedException>(),
          reason: 'the eperm half of the eacces || eperm row',
        );
      });
      test('detach: enoent (NotFound half) + eperm', () {
        expect(
          mapDetachErrno(enoent, 'x'),
          isA<UsbNotFoundException>(),
          reason:
              'the enoent half of the einval || enoent row (attach side already pinned)',
        );
        expect(mapDetachErrno(eperm, 'x'), isA<UsbPermissionDeniedException>());
      });
      test('setInterface / reset / setConfig: eperm in three places', () {
        expect(
          mapSetInterfaceErrno(eperm, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
        expect(mapResetErrno(eperm, 'x'), isA<UsbPermissionDeniedException>());
        expect(
          mapSetConfigErrno(eperm, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
      });
      test('setConfig: eshutdown (disconnect half)', () {
        expect(
          mapSetConfigErrno(eshutdown, 'x'),
          isA<UsbDisconnectedException>(),
          reason: 'the eshutdown half of the enodev || eshutdown row',
        );
      });
      test('clearHalt: all five Fault-family codes pinned + eperm', () {
        // etime || eproto || eilseq || eoverflow || ecomm → Fault — only
        // eproto was tested before; pin every code so the set cannot
        // silently shrink.
        for (final errno in [etime, eproto, eilseq, eoverflow, ecomm]) {
          expect(
            mapClearHaltErrno(errno, 'x'),
            isA<UsbFaultException>(),
            reason:
                'errno $errno (the full etime/eproto/eilseq/eoverflow/ecomm family)',
          );
          // Standing ruling: clearHalt stays on parent types and never
          // enters the control marker surface.
          expect(
            mapClearHaltErrno(errno, 'x'),
            isNot(isA<UsbControlException>()),
          );
        }
        expect(
          mapClearHaltErrno(eperm, 'x'),
          isA<UsbPermissionDeniedException>(),
        );
      });
    },
  );
}
