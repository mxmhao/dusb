// Linux hotplug group-1 uevent parsing regression: text payload
// KEY=VALUE parsing, the triple filter (SUBSYSTEM / DEVTYPE / ACTION),
// peer validation (rejecting userspace unicast spoofs), and DEVPATH tail
// entry-name → portChain (aligned with the list-side sysfs devpath
// attribute parsing so both sides agree on the same id triple).
// LinuxBackend.eventForUevent is driven with a fake sysfs tree
// (add → probed view / remove → id rebuild / watch ≡ list single source
// of truth).
//
// The units under test are pure functions with zero FFI, so these tests
// run in CI on all platforms. Vector basis: the kernel's
// lib/kobject_uevent.c message shape ("action@devpath" header plus NUL-
// separated env pairs) and drivers/usb/core/usb.c usb_dev_uevent
// (BUSNUM/DEVNUM zero-padded to three digits), plus captured live
// samples.
import 'dart:io';
import 'dart:typed_data';

import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/linux/linux_backend.dart';
import 'package:dusb/src/backend/linux/linux_hotplug.dart';
import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:test/test.dart';

/// Assemble a group-1 payload ("action@devpath\0" header + NUL-separated
/// KEY=VALUE pairs).
Uint8List _packet(String action, String devpath, List<String> env) {
  final b = BytesBuilder();
  b.add('$action@$devpath'.codeUnits);
  b.addByte(0);
  // env order does not affect parsing (KEY=VALUE pairs are order-independent).
  b.add('ACTION=$action'.codeUnits);
  b.addByte(0);
  b.add('DEVPATH=$devpath'.codeUnits);
  b.addByte(0);
  for (final e in env) {
    b.add(e.codeUnits);
    b.addByte(0);
  }
  return b.toBytes();
}

void main() {
  group('parseKobjectUevent: group-1 text payload → structured uevent', () {
    test('standard add message (USB device full keys)', () {
      final bytes =
          _packet('add', '/devices/pci0000:00/0000:00:14.0/usb3/3-2', [
            'SUBSYSTEM=usb',
            'DEVTYPE=usb_device',
            'SEQNUM=32509',
            'BUSNUM=003',
            'DEVNUM=002',
            'PRODUCT=5958/130/100',
            'TYPE=0/0/0',
          ]);
      final ue = parseKobjectUeventBytes(bytes);
      expect(ue, isNotNull);
      expect(ue!.action, 'add');
      expect(ue.busnum, 3, reason: 'BUSNUM=003 three-digit zero padding → 3');
      expect(ue.devnum, 2);
      expect(ue.devpath, '/devices/pci0000:00/0000:00:14.0/usb3/3-2');
    });

    test('standard remove message', () {
      final bytes =
          _packet('remove', '/devices/pci0000:00/0000:00:14.0/usb3/3-2', [
            'SUBSYSTEM=usb',
            'DEVTYPE=usb_device',
            'SEQNUM=32510',
            'BUSNUM=003',
            'DEVNUM=002',
          ]);
      final ue = parseKobjectUeventBytes(bytes);
      expect(ue, isNotNull);
      expect(ue!.action, 'remove');
      expect(ue.busnum, 3);
      expect(ue.devnum, 2);
    });

    test('usb_interface events dropped (DEVTYPE filter — research)', () {
      final bytes = _packet('add', '/devices/pci0000:00/usb3/3-2/3-2:1.0', [
        'SUBSYSTEM=usb',
        'DEVTYPE=usb_interface',
        'SEQNUM=1',
        'BUSNUM=003',
        'DEVNUM=002',
      ]);
      expect(parseKobjectUeventBytes(bytes), isNull);
    });

    test(
      'non-usb subsystems dropped (group-1 socket mixing: block / net / input …)',
      () {
        expect(
          parseKobjectUeventBytes(
            _packet('add', '/devices/.../sda', [
              'SUBSYSTEM=block',
              'DEVTYPE=disk',
              'DEVNAME=sda',
            ]),
          ),
          isNull,
        );
        expect(
          parseKobjectUeventBytes(
            _packet('change', '/devices/.../net', [
              'SUBSYSTEM=net',
              'INTERFACE=eth0',
            ]),
          ),
          isNull,
        );
      },
    );

    test(
      'action parse-layer filter: change / bind / unbind dropped (hotplug)',
      () {
        for (final action in [
          'change',
          'bind',
          'unbind',
          'online',
          'offline',
        ]) {
          expect(
            parseKobjectUeventBytes(
              _packet(action, '/devices/pci0000:00/usb3/3-2', [
                'SUBSYSTEM=usb',
                'DEVTYPE=usb_device',
                'BUSNUM=003',
                'DEVNUM=002',
              ]),
            ),
            isNull,
            reason:
                'ACTION=$action must be dropped (observed reset shape = '
                'unbind+change, hotplug V3)',
          );
        }
      },
    );

    test(
      'missing USB identity keys (BUSNUM / DEVNUM / DEVPATH) → null (nusb parity)',
      () {
        // Malformed stream with SUBSYSTEM=usb but missing BUSNUM.
        expect(
          parseKobjectUeventBytes(
            _packet('add', '/devices/pci0000:00/usb3/3-2', [
              'SUBSYSTEM=usb',
              'DEVTYPE=usb_device',
            ]),
          ),
          isNull,
          reason: 'add also requires BUSNUM/DEVNUM (nusb parse_packet parity)',
        );
        expect(
          parseKobjectUeventBytes(
            _packet('add', '', [
              'SUBSYSTEM=usb',
              'DEVTYPE=usb_device',
              'BUSNUM=003',
              'DEVNUM=002',
            ]),
          ),
          isNull,
          reason: 'empty DEVPATH = no probe path',
        );
      },
    );

    test(
      'DEVTYPE key missing (malformed under SUBSYSTEM=usb) → null (strict filtering)',
      () {
        expect(
          parseKobjectUeventBytes(
            _packet('add', '/devices/pci0000:00/usb3/3-2', [
              'SUBSYSTEM=usb',
              'BUSNUM=003',
              'DEVNUM=002',
            ]),
          ),
          isNull,
          reason:
              'DEVTYPE=usb_device must be explicitly present (research: '
              'filtering the device-level/interface-level mix by DEVTYPE is a '
              'parse-layer duty)',
        );
      },
    );

    test(
      'malformed messages: empty / single segment without NUL / non-uevent text',
      () {
        expect(parseKobjectUeventBytes(Uint8List(0)), isNull);
        expect(
          parseKobjectUeventBytes(Uint8List.fromList('garbage'.codeUnits)),
          isNull,
        );
      },
    );
  });

  group(
    'isKernelUeventSource: peer validation (rejecting userspace unicast spoofs)',
    () {
      test(
        'kernel multicast group 1 (pid=0, groups=group-1 bit) → accepted',
        () {
          expect(isKernelUeventSource(0, kobjectUeventGroupKernel), isTrue);
        },
      );

      test('userspace source / unicast → rejected', () {
        expect(
          isKernelUeventSource(12345, kobjectUeventGroupKernel),
          isFalse,
          reason: 'nl_pid ≠ 0 = userspace process port',
        );
        expect(isKernelUeventSource(0, 0), isFalse, reason: 'groups=0 unicast');
        expect(
          isKernelUeventSource(0, 3),
          isFalse,
          reason:
              'strict equality with group 1 (nusb group-2 check parity — multi-group bits do not make a kernel uevent source)',
        );
      });
    },
  );

  group(
    'ueventPortChain: DEVPATH tail entry-name → portChain (aligned with list)',
    () {
      test(
        'directly on the root hub: "…/usb1/1-2" → [2] (isomorphic with the sysfs devpath attribute "2")',
        () {
          expect(ueventPortChain('/devices/pci0000:00/usb1/1-2'), [2]);
        },
      );

      test(
        'through an external hub: "…/usb2/2-3.4" → [3, 4] (isomorphic with the attribute "3.4")',
        () {
          expect(ueventPortChain('/devices/pci0000:00/usb2/2-3.4'), [3, 4]);
        },
      );

      test('deep hierarchy: "…/usb1/1-2.3.4" → [2, 3, 4]', () {
        expect(ueventPortChain('/devices/pci0000:00/usb1/1-2.3.4'), [2, 3, 4]);
      });

      test(
        'root hub (usbN) and interface entries (N-P:C.I) → null (excluded)',
        () {
          expect(
            ueventPortChain('/devices/pci0000:00/usb1/usb1'),
            isNull,
            reason:
                'root hub entry name has no - and does not start with a digit',
          );
          expect(
            ueventPortChain('/devices/pci0000:00/usb3/3-2/3-2:1.0'),
            isNull,
            reason: 'interface entry contains :',
          );
        },
      );

      test('empty / empty tail → null (defensive)', () {
        expect(ueventPortChain(''), isNull);
        expect(ueventPortChain('/devices/pci0000:00/usb1/'), isNull);
      });
    },
  );

  group('LinuxBackend.eventForUevent (uevent → backend event — fake-tree injection)', () {
    late Directory root;
    final backend = LinuxBackend();

    setUp(() {
      // The fake sysfs tree mirrors both production sides: the real
      // DEVPATH path (/devices/…/usb4/4-3, the uevent-side probe entry =
      // sysfsRoot + devpath) and the list-side flat entry root (in
      // production /sys/bus/usb/devices is a symlink farm into
      // /sys/devices/… — the fake tree skips links and keeps same-
      // attribute copies on both sides, so the single probe source of
      // truth is unaffected).
      root = Directory.systemTemp.createTempSync('dusb-uevent-');
      // The DEVPATH segment pci0000:00 contains a colon — illegal in NTFS
      // file names — so the tree is not built on Windows; the two tests
      // that depend on the add probe skip on that OS (see each test),
      // while the remove key-rebuild / entry-name exclusion / transient-
      // failure tests never touch the tree and still run.
      if (Platform.isWindows) return;
      for (final dev in [
        Directory('${root.path}/devices/pci0000:00/usb4/4-3')
          ..createSync(recursive: true),
        Directory('${root.path}/farm/4-3')..createSync(recursive: true),
      ]) {
        void attr(String name, String v) =>
            File('${dev.path}/$name').writeAsStringSync(v);
        attr('busnum', '4\n');
        attr('devnum', '2\n');
        attr(
          'devpath',
          '3\n',
        ); // port chain (aligned with the -3 tail of the DEVPATH entry 4-3)
        attr('idVendor', '06cb\n');
        attr('idProduct', '00bd\n');
      }
    });

    tearDown(() {
      root.deleteSync(recursive: true);
    });

    KobjectUevent uevent(String action, String devpath) =>
        KobjectUevent(action: action, busnum: 4, devnum: 2, devpath: devpath);

    test(
      'add → BackendDeviceArrived (full sysfs probe view)',
      () {
        final e = backend.eventForUevent(
          uevent('add', '/devices/pci0000:00/usb4/4-3'),
          sysfsRoot: root.path,
        );
        expect(e, isA<BackendDeviceArrived>());
        final info = (e as BackendDeviceArrived).info;
        expect(info.id.nativeKey, 4 << 8 | 2);
        expect(info.id.portChain, [3]);
        expect(info.vendorId, 0x06cb);
      },
      skip: Platform.isWindows
          ? 'DEVPATH segment pci0000:00 contains a colon — illegal in Windows file names, the probe-side fake tree cannot be built'
          : null,
    );

    test(
      'remove → BackendDeviceLeft (id rebuilt from BUSNUM/DEVNUM + DEVPATH)',
      () {
        // On the remove side the sysfs node is already gone — identity is
        // rebuilt purely from uevent keys (the tree need not exist).
        final e = backend.eventForUevent(
          uevent('remove', '/devices/pci0000:00/usb4/4-3'),
          sysfsRoot: root.path,
        );
        expect(e, isA<BackendDeviceLeft>());
        expect((e as BackendDeviceLeft).id.nativeKey, 4 << 8 | 2);
        expect(e.id.portChain, [3]);
      },
    );

    test(
      'watch ≡ list: Arrived id and listDevicesAt entry id fully equal on the same tree',
      () {
        final arrived =
            backend.eventForUevent(
                  uevent('add', '/devices/pci0000:00/usb4/4-3'),
                  sysfsRoot: root.path,
                )
                as BackendDeviceArrived;
        final listed = backend.listDevicesAt('${root.path}/farm');
        expect(listed, hasLength(1));
        expect(
          arrived.info.id.nativeKey,
          listed.single.id.nativeKey,
          reason:
              'watch ≡ list (hotplug) — the same probe, single source of truth',
        );
        expect(arrived.info.id.portChain, listed.single.id.portChain);
      },
      skip: Platform.isWindows
          ? 'DEVPATH segment pci0000:00 contains a colon — illegal in Windows file names, the probe-side fake tree cannot be built'
          : null,
    );

    test(
      'root hub and interface devpath → null (entry-name level exclusion)',
      () {
        expect(
          backend.eventForUevent(
            uevent('add', '/devices/pci0000:00/usb4/usb4'),
            sysfsRoot: root.path,
          ),
          isNull,
          reason: 'root hub (usbN) emits no event',
        );
        expect(
          backend.eventForUevent(
            uevent('remove', '/devices/pci0000:00/usb4/4-3/4-3:1.0'),
            sysfsRoot: root.path,
          ),
          isNull,
          reason:
              'interface entry (N-P:C.I) — the entry-name defense residual after DEVTYPE filtering',
        );
      },
    );

    test(
      'add transient failure (sysfs node not yet visible — enumeration race) → null, dropped',
      () {
        expect(
          backend.eventForUevent(
            uevent(
              'add',
              '/devices/pci0000:00/usb4/4-9',
            ), // not present in the tree
            sysfsRoot: root.path,
          ),
          isNull,
          reason:
              'probe failure dropped, no rescan fallback (an accepted tradeoff)',
        );
      },
    );
  });
}
