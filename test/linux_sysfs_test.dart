// Pure-logic tests for Linux sysfs enumeration (the parsing face of the
// enumeration lane).
//
// A fake sysfs tree is built in a temp directory (linux_sysfs.dart is
// pure dart:io, no FFI), so these run in CI on all platforms without
// skipping non-Linux.
import 'dart:io';

import 'package:dusb/src/backend/linux/linux_backend.dart';
import 'package:dusb/src/backend/linux/linux_sysfs.dart';
import 'package:dusb/src/bus.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:test/test.dart';

void main() {
  group(
    'isUsbDeviceEntry (entry-name stratification — root hub / interface structural exclusion)',
    () {
      test('device entries (N-P[.P...])', () {
        expect(isUsbDeviceEntry('4-3'), isTrue);
        expect(isUsbDeviceEntry('1-2.3'), isTrue); // multi-level port chain
        expect(
          isUsbDeviceEntry('10-0'),
          isTrue,
        ); // hub upstream port (no device-level entries hang off it; still a valid shape)
      });

      test('interface entries (N-P:C.I — containing a colon)', () {
        expect(isUsbDeviceEntry('4-3:1.0'), isFalse);
        expect(isUsbDeviceEntry('1-0:1.0'), isFalse); // root hub interface
      });

      test(
        'root hub entries (usbN — no dash, does not start with a digit)',
        () {
          expect(isUsbDeviceEntry('usb1'), isFalse);
          expect(isUsbDeviceEntry('usb12'), isFalse);
        },
      );

      test('defense face', () {
        expect(isUsbDeviceEntry(''), isFalse);
        expect(isUsbDeviceEntry('power'), isFalse);
        expect(isUsbDeviceEntry('-3'), isFalse); // does not start with a digit
      });
    },
  );

  group('fsEntryName (entry-path basename — both separators split)', () {
    test('production Linux shape (/ separated)', () {
      expect(fsEntryName('/sys/bus/usb/devices/4-3'), '4-3');
      expect(fsEntryName('/sys/bus/usb/devices/4-3:1.0'), '4-3:1.0');
    });

    test('Windows test-face shape (\\ separated and mixed)', () {
      // listSync() on Windows returns `\`-separated subpaths (concatenated
      // shapes can mix both separators) — a real CI-red lesson on the
      // Windows job.
      expect(fsEntryName(r'C:\sys\bus\usb\devices\4-3'), '4-3');
      expect(fsEntryName(r'C:\sys\bus\usb\devices/4-3'), '4-3');
      expect(fsEntryName(r'C:\sys\bus\usb\devices/4-3:1.0'), '4-3:1.0');
    });

    test('boundaries: no separator / trailing separator', () {
      expect(fsEntryName('4-3'), '4-3');
      expect(fsEntryName('/sys/bus/usb/devices/'), '');
    });
  });

  group('parseDevpath (port-chain text)', () {
    test('shapes measured on this machine', () {
      expect(parseDevpath('3'), [3]);
      expect(parseDevpath('1.2'), [1, 2]);
    });

    test('root hub 0 / empty string / non-digit segment → empty chain', () {
      expect(parseDevpath('0'), isEmpty);
      expect(parseDevpath(''), isEmpty);
      expect(parseDevpath('1.x'), isEmpty);
    });
  });

  group('mapSysfsSpeed (Mbit/s text → UsbSpeed)', () {
    test('full value domain', () {
      expect(mapSysfsSpeed('1.5'), UsbSpeed.low);
      expect(mapSysfsSpeed('12'), UsbSpeed.full);
      expect(mapSysfsSpeed('480'), UsbSpeed.high);
      expect(mapSysfsSpeed('5000'), UsbSpeed.superSpeed);
      expect(mapSysfsSpeed('10000'), UsbSpeed.superSpeedPlus);
      expect(mapSysfsSpeed('20000'), UsbSpeed.superSpeedPlus);
      expect(mapSysfsSpeed('40000'), UsbSpeed.superSpeedPlus);
    });

    test(
      'missing / unknown → unknown (nusb None parity, no fabricated full)',
      () {
        expect(mapSysfsSpeed(null), UsbSpeed.unknown);
        expect(mapSysfsSpeed(''), UsbSpeed.unknown);
        expect(mapSysfsSpeed('999'), UsbSpeed.unknown);
      },
    );
  });

  group('parseSysfsVersion (dotted hex → bcdUSB)', () {
    test('shapes measured on this machine', () {
      expect(parseSysfsVersion('2.00'), 0x0200);
      expect(parseSysfsVersion('2.01'), 0x0201); // camera IAD shape
      expect(parseSysfsVersion('1.00'), 0x0100);
      expect(parseSysfsVersion('3.10'), 0x0310);
      expect(parseSysfsVersion('1.10'), 0x0110);
    });

    test('not two parts / out-of-range bytes → null', () {
      expect(parseSysfsVersion(''), isNull);
      expect(parseSysfsVersion('2'), isNull);
      expect(parseSysfsVersion('2.'), isNull);
      expect(parseSysfsVersion('.10'), isNull);
      expect(
        parseSysfsVersion('2.100'),
        isNull,
      ); // low byte > 0xff is out of format
      expect(parseSysfsVersion('9999.00'), isNull); // high part > 0xff
      expect(parseSysfsVersion('100.00'), isNull); // 0x100 out of domain
    });
  });

  group('probeSysfsUsbDevice (view assembly)', () {
    late Directory root;
    late Directory dev;

    setUp(() {
      root = Directory.systemTemp.createTempSync('dusb-sysfs-');
      dev = Directory('${root.path}/4-3')..createSync();
      _writeAttr(dev, 'busnum', '4\n');
      _writeAttr(dev, 'devnum', '2\n');
      _writeAttr(dev, 'devpath', '3\n');
      _writeAttr(dev, 'idVendor', '06cb\n'); // hex without prefix
      _writeAttr(dev, 'idProduct', '00bd\n');
      _writeAttr(dev, 'bcdDevice', '0011\n');
      _writeAttr(dev, 'version', '2.00\n');
      _writeAttr(dev, 'bDeviceClass', 'ff\n');
      _writeAttr(dev, 'bDeviceSubClass', '01\n');
      _writeAttr(dev, 'bDeviceProtocol', '00\n');
      _writeAttr(dev, 'speed', '12\n');
      _writeAttr(dev, 'serial', 'A1B2C3\n');
      _writeAttr(dev, 'manufacturer', 'Synaptics\n');
      _writeAttr(
        dev,
        'product',
        '  FP Reader \n',
      ); // leading/trailing whitespace is trimmed
      _writeAttr(dev, 'bConfigurationValue', '1\n');
    });

    tearDown(() {
      root.deleteSync(recursive: true);
    });

    test('full field assembly + nativeKey = bus<<8|devnum', () {
      final info = probeSysfsUsbDevice(dev.path, '4-3');
      expect(info, isNotNull);
      expect(info!.id.nativeKey, 4 << 8 | 2);
      expect(info.id.portChain, [3]);
      expect(info.deviceAddress, 2);
      expect(info.vendorId, 0x06cb);
      expect(info.productId, 0x00bd);
      expect(info.deviceVersion, 0x0011);
      expect(info.usbVersion, 0x0200);
      expect(info.deviceClass, 0xff);
      expect(info.speed, UsbSpeed.full);
      // Device-side busId: busnum zero-padded to three digits (bus 4 →
      // "004"), the same sysfsBusId source as the bus side — a naive
      // toString() ("4") would silently fail the join.
      expect(info.busId, '004');
      expect(info.serialNumber, 'A1B2C3');
      expect(info.manufacturer, 'Synaptics');
      expect(info.product, 'FP Reader');
      expect(info.driver, isNull); // always null on Linux
    });

    test('key field missing → null (the entry is skipped)', () {
      File('${dev.path}/idVendor').deleteSync();
      expect(probeSysfsUsbDevice(dev.path, '4-3'), isNull);

      _writeAttr(dev, 'idVendor', '06cb\n');
      File('${dev.path}/devnum').deleteSync();
      expect(probeSysfsUsbDevice(dev.path, '4-3'), isNull);
    });

    // The fake trees below need interface entry directories (named like
    // `4-3:1.0`) — a colon is illegal in Windows file names (errno 267),
    // so this tree shape cannot be built on that OS (a real CI-red lesson
    // on the Windows job). The real sysfs shape exists only on Linux file
    // systems — the interface filtering logic is covered by the macOS /
    // Linux jobs.
    test(
      'interface summary: active-configuration filtering + out-of-configuration entry exclusion',
      () {
        final if10 = Directory('${dev.path}/4-3:1.0')..createSync();
        _writeAttr(if10, 'bInterfaceNumber', '00\n');
        _writeAttr(if10, 'bInterfaceClass', 'ff\n');
        _writeAttr(if10, 'bInterfaceSubClass', '01\n');
        _writeAttr(if10, 'bInterfaceProtocol', '02\n');
        _writeAttr(if10, 'interface', 'Fingerprint\n');
        // Same-number interface of configuration 2 (not the active one —
        // the sysfs norm: all configurations' interfaces coexist in the
        // device directory).
        final if20 = Directory('${dev.path}/4-3:2.0')..createSync();
        _writeAttr(if20, 'bInterfaceNumber', '00\n');
        _writeAttr(if20, 'bInterfaceClass', '0a\n');

        final info = probeSysfsUsbDevice(dev.path, '4-3');
        expect(info!.interfaces, hasLength(1));
        expect(info.interfaces.single.interfaceNumber, 0);
        expect(info.interfaces.single.interfaceClass, 0xff);
        expect(info.interfaces.single.interfaceSubclass, 0x01);
        expect(info.interfaces.single.interfaceProtocol, 0x02);
        expect(info.interfaces.single.interfaceString, 'Fingerprint');
      },
      skip: Platform.isWindows
          ? 'sysfs interface entry names contain a colon — illegal in Windows file names, the fake tree shape cannot be built'
          : null,
    );

    test(
      'interface order = ascending bInterfaceNumber (directory order irrelevant)',
      () {
        // Out-of-order directory vector: interface subdirectory readdir
        // order is not interface-number order (measured ext4 hash order
        // [1,10,0,2]; creation order is no guarantee either), so the sort
        // key is each subdirectory's bInterfaceNumber attribute. The 10
        // slot matters — lexicographic [0,1,10,2] ≠ numeric [0,1,2,10],
        // pinning "sort by attribute value", not "sort by directory
        // name".
        for (final n in [10, 2, 0, 1]) {
          final d = Directory('${dev.path}/4-3:1.$n')..createSync();
          _writeAttr(d, 'bInterfaceNumber', '${n.toRadixString(16)}\n');
          _writeAttr(d, 'bInterfaceClass', 'ff\n');
        }
        final info = probeSysfsUsbDevice(dev.path, '4-3');
        expect(info!.interfaces.map((i) => i.interfaceNumber).toList(), [
          0,
          1,
          2,
          10,
        ]);
      },
      skip: Platform.isWindows
          ? 'sysfs interface entry names contain a colon — illegal in Windows file names, the fake tree shape cannot be built'
          : null,
    );

    test(
      'bConfigurationValue empty string (unconfigured) → no interface face',
      () {
        _writeAttr(dev, 'bConfigurationValue', '\n');
        Directory('${dev.path}/4-3:1.0').createSync();
        final info = probeSysfsUsbDevice(dev.path, '4-3');
        expect(info!.interfaces, isEmpty);
      },
      skip: Platform.isWindows
          ? 'sysfs interface entry names contain a colon — illegal in Windows file names, the fake tree shape cannot be built'
          : null,
    );

    test(
      'optional fields missing fall back to the baseline (version 0 / class 0 / speed unknown)',
      () {
        for (final attr in [
          'bcdDevice',
          'version',
          'bDeviceClass',
          'bDeviceSubClass',
          'bDeviceProtocol',
          'speed',
          'serial',
          'manufacturer',
          'product',
          'bConfigurationValue',
        ]) {
          final f = File('${dev.path}/$attr');
          if (f.existsSync()) f.deleteSync();
        }
        final info = probeSysfsUsbDevice(dev.path, '4-3');
        expect(info!.usbVersion, 0);
        expect(info.deviceClass, 0);
        expect(
          info.speed,
          UsbSpeed.unknown,
          reason: 'missing is not fabricated',
        );
        expect(info.serialNumber, isNull);
        expect(info.interfaces, isEmpty);
      },
    );
  });

  group(
    'LinuxBackend.listDevicesAt (whole-tree traversal — injected sysfs root)',
    () {
      late Directory root;

      setUp(() {
        root = Directory.systemTemp.createTempSync('dusb-sysfs-tree-');
        // Two devices plus a root hub entry (the latter must be skipped).
        for (final name in ['4-3', '6-2']) {
          final d = Directory('${root.path}/$name')..createSync();
          _writeAttr(d, 'busnum', name.startsWith('4') ? '4' : '6');
          _writeAttr(d, 'devnum', name.startsWith('4') ? '2' : '2');
          _writeAttr(d, 'devpath', name.startsWith('4') ? '3' : '2');
          _writeAttr(d, 'idVendor', '06cb');
          _writeAttr(d, 'idProduct', '00bd');
        }
        final hub = Directory('${root.path}/usb4')..createSync();
        _writeAttr(hub, 'busnum', '4');
        _writeAttr(hub, 'devnum', '1');
        _writeAttr(hub, 'devpath', '0');
        _writeAttr(hub, 'idVendor', '1d6b');
        _writeAttr(hub, 'idProduct', '0002');
      });

      tearDown(() {
        root.deleteSync(recursive: true);
      });

      test(
        'root hub excluded + device count + colliding keys do not clash (same address across buses)',
        () {
          final backend = LinuxBackend();
          final devices = backend.listDevicesAt(root.path);
          expect(devices, hasLength(2));
          // bus 4 and bus 6 each with devnum 2 — nativeKey = bus<<8|addr is
          // per-bus unambiguous.
          expect(devices.map((d) => d.id.nativeKey).toSet(), {
            4 << 8 | 2,
            6 << 8 | 2,
          });
        },
      );

      test(
        'root directory missing → empty list (container lower-bound shape, no crash)',
        () {
          final backend = LinuxBackend();
          expect(backend.listDevicesAt('${root.path}/nope'), isEmpty);
        },
      );

      test(
        'root is a file (not a directory) → empty list (guard codified)',
        () {
          // existsSync is always false for non-directories (POSIX stat+S_ISDIR
          // / Windows GetFileAttributes, per dart-sdk platform sources); the
          // guarded path reaches the catch face (listSync throws on a
          // non-directory), so this test pins the guard's payload — removing
          // the catch turns this shape visibly red.
          final f = File('${root.path}/notadir')..writeAsStringSync('x');
          final backend = LinuxBackend();
          expect(backend.listDevicesAt(f.path), isEmpty);
        },
      );
    },
  );

  group('probeSysfsActiveConfiguration (on-demand scan)', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('dusb-sysfs-ac-');
      // Device 4-3 (busnum 4 / devnum 2) plus a root hub entry (usb4 —
      // the scan must structurally skip it rather than misread its
      // busnum/devnum).
      final dev = Directory('${root.path}/4-3')..createSync();
      _writeAttr(dev, 'busnum', '4\n');
      _writeAttr(dev, 'devnum', '2\n');
      _writeAttr(dev, 'bConfigurationValue', '1\n');
      final hub = Directory('${root.path}/usb4')..createSync();
      _writeAttr(hub, 'busnum', '4\n');
      _writeAttr(hub, 'devnum', '1\n');
    });

    tearDown(() {
      root.deleteSync(recursive: true);
    });

    test(
      'hit → current value; unconfigured empty string → 0 (same caliber as probeSysfsUsbDevice)',
      () {
        expect(
          probeSysfsActiveConfiguration(
            busnum: 4,
            devnum: 2,
            sysfsRoot: root.path,
          ),
          1,
        );
        _writeAttr(Directory('${root.path}/4-3'), 'bConfigurationValue', '\n');
        expect(
          probeSysfsActiveConfiguration(
            busnum: 4,
            devnum: 2,
            sysfsRoot: root.path,
          ),
          0,
          reason:
              'unconfigured = empty string → 0 (same caliber as the enumeration-face ?? 0)',
        );
      },
    );

    test(
      'miss (busnum / devnum mismatch) and root missing → null (fallback-face signal)',
      () {
        expect(
          probeSysfsActiveConfiguration(
            busnum: 4,
            devnum: 9,
            sysfsRoot: root.path,
          ),
          isNull,
        );
        expect(
          probeSysfsActiveConfiguration(
            busnum: 9,
            devnum: 2,
            sysfsRoot: root.path,
          ),
          isNull,
        );
        expect(
          probeSysfsActiveConfiguration(
            busnum: 4,
            devnum: 2,
            sysfsRoot: '${root.path}/nope',
          ),
          isNull,
        );
      },
    );

    test(
      'root is a file / vanishing window → the exception folds back to in-contract null (TOCTOU closeout)',
      () {
        final f = File('${root.path}/notadir')..writeAsStringSync('x');
        expect(
          probeSysfsActiveConfiguration(
            busnum: 4,
            devnum: 2,
            sysfsRoot: f.path,
          ),
          isNull,
        );
      },
    );

    test(
      'attribute unreadable / non-integer content → null (not folded to 0 — falls back to ep0)',
      () {
        File('${root.path}/4-3/bConfigurationValue').deleteSync();
        expect(
          probeSysfsActiveConfiguration(
            busnum: 4,
            devnum: 2,
            sysfsRoot: root.path,
          ),
          isNull,
          reason:
              'attribute missing (enumeration race) → fallback signal, not a silent 0',
        );
        _writeAttr(Directory('${root.path}/4-3'), 'bConfigurationValue', 'x\n');
        expect(
          probeSysfsActiveConfiguration(
            busnum: 4,
            devnum: 2,
            sysfsRoot: root.path,
          ),
          isNull,
          reason: 'non-integer content → fallback signal (not fabricated)',
        );
      },
    );
  });

  group('controllerTypeFromDriverName (copied verbatim from nusb from_str)', () {
    test(
      'five-type criteria (driver-name vectors measured on this machine)',
      () {
        expect(
          controllerTypeFromDriverName('xhci_hcd'),
          UsbControllerType.xhci,
        );
        expect(
          controllerTypeFromDriverName('ehci-pci'),
          UsbControllerType.ehci,
        );
        expect(
          controllerTypeFromDriverName('ohci-pci'),
          UsbControllerType.ohci,
        );
        expect(
          controllerTypeFromDriverName('uhci-hcd'),
          UsbControllerType.uhci,
        );
        expect(
          controllerTypeFromDriverName('vhci_hcd'),
          UsbControllerType.vhci,
        );
        // Multi-segment names classify by the character before the first hci
        // (measured on a renesas controller).
        expect(
          controllerTypeFromDriverName('xhci-pci-renesas'),
          UsbControllerType.xhci,
        );
        // Case-insensitive (from_str lowercases first).
        expect(
          controllerTypeFromDriverName('XHCI_HCD'),
          UsbControllerType.xhci,
        );
      },
    );

    test(
      'no hit → unknown (no hci substring / hci at the head / preceding character not a criterion)',
      () {
        expect(
          controllerTypeFromDriverName('nvme-core'),
          UsbControllerType.unknown,
        );
        expect(controllerTypeFromDriverName('hci'), UsbControllerType.unknown);
        expect(
          controllerTypeFromDriverName('usb3hcd'),
          UsbControllerType.unknown,
        );
        expect(controllerTypeFromDriverName(''), UsbControllerType.unknown);
      },
    );
  });

  // The fake tree mirrors real sysfs: bus-view entries are symlinks to
  // the root hub's real directory under the controller directory; the
  // controller directory also carries a `driver` symlink (the
  // precondition for canonicalization and parent-directory derivation).
  // Creating symlinks needs privileges on Windows and interface entry
  // names contain colons (illegal in file names) — setUp depends on both,
  // so the whole group skips on that OS (skip is group-level: every case
  // depends on the fake tree shape through setUp).
  group(
    'probeSysfsBuses (listBuses backend face — injected sysfs root)',
    () {
      late Directory root;
      late Directory busView;
      late Directory ctrl;
      late Directory rh;

      setUp(() {
        root = Directory.systemTemp.createTempSync('dusb-bus-tree-');
        busView = Directory('${root.path}/busview')..createSync();
        ctrl = Directory('${root.path}/ctrl')..createSync();
        rh = Directory('${ctrl.path}/usb1')..createSync();
        // Root hub attributes (vector measured from a real usb1).
        _writeAttr(rh, 'busnum', '1\n');
        _writeAttr(rh, 'devnum', '1\n');
        _writeAttr(rh, 'devpath', '0\n'); // root hub: port 0
        _writeAttr(rh, 'idVendor', '1d6b\n');
        _writeAttr(rh, 'idProduct', '0002\n');
        _writeAttr(rh, 'bcdDevice', '0600\n');
        _writeAttr(rh, 'version', '2.00\n');
        _writeAttr(rh, 'bDeviceClass', '09\n');
        _writeAttr(rh, 'bDeviceSubClass', '00\n');
        _writeAttr(rh, 'bDeviceProtocol', '01\n');
        _writeAttr(rh, 'speed', '480\n');
        _writeAttr(rh, 'manufacturer', 'Linux 7.0.0-42-generic xhci-hcd\n');
        _writeAttr(rh, 'product', 'xHCI Host Controller\n');
        _writeAttr(rh, 'serial', '0000:07:00.3\n');
        _writeAttr(rh, 'bConfigurationValue', '1\n');
        // Interface subdirectory — the root-hub shape is `1-0:1.0`, not
        // `usb1:1.0`.
        final ifc = Directory('${rh.path}/1-0:1.0')..createSync();
        _writeAttr(ifc, 'bInterfaceNumber', '00\n');
        _writeAttr(ifc, 'bInterfaceClass', '09\n');
        _writeAttr(ifc, 'bInterfaceSubClass', '00\n');
        _writeAttr(ifc, 'bInterfaceProtocol', '00\n');
        // Bus-view symlink → real directory (the precondition for
        // canonicalization); the controller's driver symlink (basename is
        // the driver name; the target directory is just shape realism).
        Link('${busView.path}/usb1').createSync('../ctrl/usb1');
        Directory('${root.path}/drivers').createSync();
        Link('${ctrl.path}/driver').createSync('../drivers/xhci_hcd');
      });

      tearDown(() {
        root.deleteSync(recursive: true);
      });

      test(
        'full field assembly (canonicalize real path + driver read-once-use-twice + product read-once-use-twice)',
        () {
          final buses = probeSysfsBuses(busView.path);
          expect(buses, hasLength(1));
          final b = buses.single;
          expect(b.busId, '001'); // zero-padded to three digits
          // Isomorphic criterion (the join precondition): the bus-side busId
          // equals the root hub device snapshot's busId — constructive proof
          // that both seams share sysfsBusId.
          expect(b.rootHub.busId, b.busId);
          expect(b.controllerType, UsbControllerType.xhci);
          expect(b.driver, 'xhci_hcd');
          expect(b.systemName, 'xHCI Host Controller');
          // Canonicalization is not optional: sysfsPath is the real path (the
          // ctrl segment), not the bus-view link path — the parent directory
          // (the controller) is reachable only via the real path.
          expect(b.sysfsPath, Directory(rh.path).resolveSymbolicLinksSync());
          expect(b.busnum, 1);
          // Root hub device view: hub interface 0 enters the summary (the
          // `N-0:` prefix criterion's hit surface).
          expect(b.rootHub.vendorId, 0x1d6b);
          expect(b.rootHub.id.portChain, isEmpty); // devpath "0" → []
          expect(b.rootHub.id.nativeKey, 1 << 8 | 1);
          expect(b.rootHub.deviceAddress, 1);
          expect(
            b.rootHub.busId,
            '001',
            reason:
                'the root hub device snapshot carries'
                ' busId too (same domain as the bus entry — the join holds as well)',
          );
          expect(b.rootHub.interfaces, hasLength(1));
          expect(b.rootHub.interfaces.single.interfaceNumber, 0);
          expect(b.rootHub.interfaces.single.interfaceClass, 0x09);
        },
      );

      test(
        'driver link missing → driver null + controllerType unknown (degraded, entry not dropped)',
        () {
          Link('${ctrl.path}/driver').deleteSync();
          final b = probeSysfsBuses(busView.path).single;
          expect(b.driver, isNull);
          expect(b.controllerType, UsbControllerType.unknown);
          expect(
            b.busId,
            '001',
            reason: 'field degradation does not drop the whole entry',
          );
        },
      );

      test(
        'busnum missing → the whole entry skipped (root hub probe failure = existence precondition missing)',
        () {
          File('${rh.path}/busnum').deleteSync();
          expect(probeSysfsBuses(busView.path), isEmpty);
        },
      );

      test(
        'non-root-hub entries do not enter the bus set (device / interface entry names filtered out)',
        () {
          Directory('${busView.path}/4-3').createSync();
          Directory('${busView.path}/1-0:1.0').createSync();
          expect(probeSysfsBuses(busView.path), hasLength(1));
        },
      );

      test(
        'root directory missing → empty list (container lower-bound shape, same caliber as listDevicesAt)',
        () {
          expect(probeSysfsBuses('${root.path}/nope'), isEmpty);
        },
      );

      test(
        'root is a file / vanishing window → the exception folds back to in-contract empty list (TOCTOU closeout)',
        () {
          // existsSync is always false for non-directories (POSIX stat+S_ISDIR
          // / Windows GetFileAttributes, per dart-sdk platform sources); after
          // guarding, this shape folds through the catch face (listSync throws
          // on a non-directory), pinning the guard's payload — removing the
          // catch turns it visibly red.
          final f = File('${root.path}/notadir')..writeAsStringSync('x');
          expect(probeSysfsBuses(f.path), isEmpty);
        },
      );
    },
    skip: Platform.isWindows
        ? 'the fake tree needs symlinks + colon directory names (Windows privilege / illegal-character face)'
        : null,
  );
}

void _writeAttr(Directory dir, String name, String content) =>
    File('${dir.path}/$name').writeAsStringSync(content);
