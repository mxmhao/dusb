// Pure-logic regression for the Windows backend: path parsing, root hub
// detection, port chains, the _EX packed layout, descriptor trimming,
// and MULTI_SZ decoding.
//
// The imports include FFI bindings whose DynamicLibrary.open is deferred
// to first use, so importing is safe off-Windows and the pure functions
// run everywhere. The _EX vectors come from bytes captured by on-device
// probes.
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as ffi;

import 'package:dusb/src/backend.dart' show BackendTransferError;
import 'package:dusb/src/backend/windows/win32_c.dart';
import 'package:dusb/src/bus.dart';
import 'package:dusb/src/backend/windows/windows_claim.dart';
import 'package:dusb/src/backend/windows/windows_device_handle.dart'
    show
        ReleaseFreeDecision,
        kWindowsControlIdBase,
        nextWindowsControlId,
        releaseFreeDecision,
        teardownForceDue;
import 'package:dusb/src/backend/windows/windows_errors.dart';
import 'package:dusb/src/backend/windows/windows_hub.dart';
import 'package:dusb/src/backend/windows/windows_probe.dart';
import 'package:dusb/src/backend/windows/winusb_c.dart'
    show WinUsbSetupPacket, rawIoPolicy;
import 'package:dusb/src/descriptors.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

import 'helpers/package_root.dart';

void main() {
  group('instanceIdFromPath (canonical form)', () {
    test('standard shape', () {
      expect(
        instanceIdFromPath(
          r'\\?\USB#VID_046D&PID_C077#5&2cf64626&0&6'
          '#{a5dcbf10-6530-11d2-901f-00c04fb951ed}',
        ),
        r'USB\VID_046D&PID_C077\5&2cf64626&0&6',
      );
      expect(
        instanceIdFromPath(
          r'\\?\USB#VID_0BDA&PID_C811#123456'
          '#{a5dcbf10-6530-11d2-901f-00c04fb951ed}',
        ),
        r'USB\VID_0BDA&PID_C811\123456',
      );
    });
    test('root hub / malformed → null', () {
      expect(
        instanceIdFromPath(
          r'\\?\USB#ROOT_HUB30#4&6970116&0&0'
          '#{f18a0e88-c30c-11d0-8815-00a0c906bed8}',
        ),
        r'USB\ROOT_HUB30\4&6970116&0&0', // parses fine; the root hub filter applies separately
      );
      expect(instanceIdFromPath(r'\\?\USB#only-two-segments'), isNull);
      expect(instanceIdFromPath('not-a-symlink'), isNull);
    });
  });

  group('root hub prefix criterion', () {
    test(
      'USB\\ROOT_HUB prefix matches (both cases); ordinary devices not falsely hit',
      () {
        expect(isRootHubInstanceId(r'USB\ROOT_HUB30\4&1a408fee&0&0'), isTrue);
        expect(isRootHubInstanceId(r'USB\ROOT_HUB20\4&1a408fee&0&0'), isTrue);
        // Path-derived forms are always lowercase, so both cases must
        // match.
        expect(isRootHubInstanceId(r'usb\root_hub30\4&1a408fee&0&0'), isTrue);
        expect(
          isRootHubInstanceId(r'USB\VID_05E3&PID_0608\5&3a692ce1&0&6'),
          isFalse,
        );
        expect(
          isRootHubInstanceId(r'usb#vid_05e3&pid_0608#5&3a692ce1&0&6'),
          isFalse,
        );
      },
    );
  });

  group('serial eager read and `&` criterion retirement', () {
    // serialNumberFromInstanceId was retired: enumeration reads
    // iSerialNumber directly via the hub ioctl (cached by the hub driver,
    // zero bus IO), closing the "real serial with & in the suffix" loss
    // at the snapshot layer.
    test(
      'criterion function is gone from the windows backend symbol surface (anti-regression — retired, not forgotten)',
      () {
        // Scan the whole backend/windows directory: a revival would land in
        // the file hosting the replacement (the serial fast read now lives
        // in windows_hub.dart) — a single-file grep stays silent about the
        // rest. Paths anchored via helpers/package_root.dart (launch-dir
        // independent).
        final hits = <String>[];
        final backendDir = packageRoot().uri
            .resolve('lib/src/backend/windows/')
            .toFilePath();
        for (final entity in Directory(backendDir).listSync()) {
          if (entity is File &&
              RegExp(
                r'serialNumberFromInstanceId',
              ).hasMatch(entity.readAsStringSync())) {
            hits.add(entity.path);
          }
        }
        expect(
          hits,
          isEmpty,
          reason:
              'criterion is retired and must not come back (replaced by the eager direct read)',
        );
      },
    );
  });

  group('interfaceSummariesFromConfiguration (active config summary table)', () {
    // Mini configuration blob: config header plus a 9-byte bare
    // descriptor per interface, self-consistent lengths; full parsing
    // vectors live in descriptor_parser_test — this group covers only the
    // summary-table decision surface.
    Uint8List miniConfigBlob(List<(int, int, int)> ifaces) {
      final total = 9 + 9 * ifaces.length;
      final out = BytesBuilder();
      out.add([
        9, 2, total & 0xff, total >> 8, // header bytes
        ifaces.length, // bNumInterfaces
        1, // bConfigurationValue (fixed 1; mismatch expressed via the argument)
        0, 0x80, 50,
      ]);
      for (final (num, alt, cls) in ifaces) {
        out.add([9, 4, num, alt, 0, cls, 0, 0, 0]);
      }
      return out.toBytes();
    }

    test(
      'same-number multiple alts take only the first (first alt setting) one',
      () {
        final blob = miniConfigBlob([
          (0, 0, 0xff),
          (0, 1, 0xfe), // same-number alt 1 — excluded from the summary
          (1, 0, 0x08),
          (2, 0, 0x03),
        ]);
        final out = interfaceSummariesFromConfiguration(blob, 1);
        expect(out, isNotNull);
        expect(out!.map((i) => i.interfaceNumber), [0, 1, 2]);
        // The first alt's class (0xff) is selected — alt 1's 0xfe never appears.
        expect(out.first.interfaceClass, 0xff);
        expect(
          out.first.interfaceString,
          isNull,
          reason: 'direct iInterface read is not covered here',
        );
      },
    );

    test(
      'config value mismatch → null (nusb saturating_sub(1) + value check parity)',
      () {
        final blob = miniConfigBlob([(0, 0, 0xff)]);
        expect(
          interfaceSummariesFromConfiguration(blob, 2),
          isNull,
          reason:
              'index read a config value ≠ active — transient where the device-side config has switched',
        );
        expect(
          interfaceSummariesFromConfiguration(blob, 0),
          isNull,
          reason:
              'activeConfig=0 is a caller-side short circuit; the defensive surface also yields null',
        );
      },
    );

    test('malformed blob (inconsistent wTotalLength / truncated) → null', () {
      expect(interfaceSummariesFromConfiguration(Uint8List(4), 1), isNull);
      final broken = miniConfigBlob([(0, 0, 0xff)])
        ..[2] = 0xff; // declared length out of bounds
      expect(interfaceSummariesFromConfiguration(broken, 1), isNull);
    });

    test(
      'shape pin (post-B2 semantics): no string-read closure → interfaceString always null',
      () {
        // Without a readInterfaceString closure the summary table carries
        // no interface strings (absent closure = no read); real values flow
        // through the closure (next test) — usbccgp override unchanged.
        final blob = miniConfigBlob([(0, 0, 0xff), (1, 0, 0x08)]);
        final out = interfaceSummariesFromConfiguration(blob, 1);
        expect(out, isNotNull);
        for (final s in out!) {
          expect(
            s.interfaceString,
            isNull,
            reason: 'interface ${s.interfaceNumber}',
          );
        }
      },
    );

    test(
      'B2: readInterfaceString closure assembles interfaceString (first alt + iInterface≠0)',
      () {
        // The iInterface field sits at offset 8 (last field of the 9-byte interface descriptor).
        Uint8List blobWithStrings(List<(int, int, int, int)> ifaces) {
          final total = 9 + 9 * ifaces.length;
          final out = BytesBuilder();
          out.add([
            9,
            2,
            total & 0xff,
            total >> 8,
            ifaces.length,
            1,
            0,
            0x80,
            50,
          ]);
          for (final (num, alt, cls, str) in ifaces) {
            out.add([9, 4, num, alt, 0, cls, 0, 0, str]);
          }
          return out.toBytes();
        }

        final blob = blobWithStrings([
          (0, 0, 0xff, 2), // iInterface=2
          (1, 0, 0x08, 0), // iInterface=0 → null as-is
          (2, 0, 0x03, 5),
        ]);
        final read = <int>[];
        final out = interfaceSummariesFromConfiguration(
          blob,
          1,
          readInterfaceString: (index) {
            read.add(index);
            return 'str#$index';
          },
        );
        expect(out, isNotNull);
        expect(out!.map((i) => i.interfaceString), ['str#2', null, 'str#5']);
        expect(read, [
          2,
          5,
        ], reason: 'iInterface=0 issues no read (decision order)');
      },
    );
  });

  group(
    'WindowsLazyDeviceInfo short circuit (decision order: iXxx=0 issues no IO)',
    () {
      // The decision order short-circuits up front (index==0 /
      // activeConfig==0 early return) — this group asserts behavior (no
      // throw, null); "no IO" holds because the short-circuit precedes any
      // FFI touch.
      test(
        'index 0 / activeConfig 0 → all three reads null without throwing',
        () {
          final src = WindowsLazyDeviceInfo(
            devinst:
                0, // invalid devinst: the short-circuit runs before FFI, never touched
            manufacturerIndex: 0,
            serialIndex: 0,
            activeConfiguration: 0,
            driver: null,
          );
          expect(src.readManufacturer(), isNull);
          expect(src.readSerialNumber(), isNull);
          expect(src.readInterfaces(), isNull);
        },
      );
    },
  );

  group('portChainFromLocationPaths (two observed shapes)', () {
    test(
      'PCIROOT shape: full USB(n) sequence (hub cascade forms the chain)',
      () {
        expect(
          portChainFromLocationPaths([
            r'PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(6)',
            r'ACPI(_SB_)#ACPI(PC00)#ACPI(XHCI)#ACPI(RHUB)#ACPI(HS06)',
          ], fallbackPort: 6),
          [6],
        );
        expect(
          portChainFromLocationPaths([
            r'PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(9)#USB(3)',
          ], fallbackPort: 3),
          [9, 3],
        );
      },
    );
    test('ACPI shape fallback: HS##/SS## port numbers after RHUB', () {
      expect(
        portChainFromLocationPaths([
          r'ACPI(_SB_)#ACPI(PC00)#ACPI(XHCI)#ACPI(RHUB)#ACPI(HS10)',
        ], fallbackPort: 10),
        [10],
      );
      // SS alternate-arm vector: dropping the `|SS` arm of
      // `(?:HS|SS)(\d{2})` would sink SS ports to fallbackPort — the
      // fallback (7) deliberately differs from the port (4) to tell a
      // hit from a fallback.
      expect(
        portChainFromLocationPaths([
          r'ACPI(_SB_)#ACPI(PC00)#ACPI(XHCI)#ACPI(RHUB)#ACPI(SS04)',
        ], fallbackPort: 7),
        [4],
      );
    });
    test('all miss → fallback single port', () {
      expect(portChainFromLocationPaths(const [], fallbackPort: 7), [7]);
      expect(
        portChainFromLocationPaths(const [
          r'PCIROOT(0)#PCI(1400)',
        ], fallbackPort: 7),
        [
          7,
        ], // no USB(n) segment (the root hub's own shape) — defensive fallback, never enumerated
      );
    });
  });

  group('busIdFromLocationPaths (ruling A: topology prefix / no fabricated value)', () {
    // Golden vectors for the busId half (the portChain half belongs to
    // the portChainFromLocationPaths group above).
    test(
      'PCIROOT shape: prefix from the string head to the USBROOT segment close paren',
      () {
        expect(
          busIdFromLocationPaths([
            r'PCIROOT(0)#PCI(0201)#PCI(0000)#USBROOT(0)#USB(23)#USB(2)',
          ]),
          r'PCIROOT(0)#PCI(0201)#PCI(0000)#USBROOT(0)',
        );
        expect(
          busIdFromLocationPaths([
            r'PCIROOT(0)#PCI(0201)#PCI(0000)#USBROOT(1)#USB(16)',
          ]),
          r'PCIROOT(0)#PCI(0201)#PCI(0000)#USBROOT(1)',
        );
        // Cascaded port segments never enter the prefix (it ends at USBROOT).
        expect(
          busIdFromLocationPaths([
            r'PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(9)#USB(3)',
          ]),
          r'PCIROOT(0)#PCI(1400)#USBROOT(0)',
        );
      },
    );
    test(
      'multiple paths take the first parsable (find_map semantics — ACPI first does not block PCI)',
      () {
        expect(
          busIdFromLocationPaths([
            r'ACPI(_SB_)#ACPI(PC00)#ACPI(XHCI)#ACPI(RHUB)#ACPI(HS06)',
            r'PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(6)',
          ]),
          r'PCIROOT(0)#PCI(1400)#USBROOT(0)',
        );
      },
    );
    test(
      'all ACPI shapes / empty table → null (nusb empty-string shape not aligned)',
      () {
        expect(
          busIdFromLocationPaths([
            r'ACPI(_SB_)#ACPI(PCI0)#ACPI(S11_)#ACPI(S00_)#ACPI(RHUB)#ACPI(HS04)',
          ]),
          isNull,
        );
        expect(busIdFromLocationPaths(const []), isNull);
      },
    );
  });

  group('hubDescriptorLanguage (LANGID query always uses wIndex 0)', () {
    test(
      'string index 0 (the LANGID query itself): language=0 passes through unchanged',
      () {
        expect(
          hubDescriptorLanguage(3, 0, 0),
          0,
          reason:
              'USB 2.0 9.6.7 — wIndex is always 0 for index 0; the 0x0409 fallback does not apply',
        );
      },
    );
    test(
      'string nonzero index: language=0 falls back to 0x0409 (existing default kept)',
      () {
        expect(hubDescriptorLanguage(3, 1, 0), 0x0409);
        expect(hubDescriptorLanguage(3, 2, 0x0804), 0x0804);
      },
    );
    test(
      'non-string type: language has no semantics, passes through unchanged',
      () {
        expect(hubDescriptorLanguage(1, 0, 0), 0);
        expect(hubDescriptorLanguage(0x0F, 0, 0), 0); // BOS
      },
    );
  });

  group('controllerTypeFromServiceName (nusb from_str verbatim)', () {
    test(
      'the character before hci decides the type (case-insensitive — service-name convention shape)',
      () {
        expect(
          controllerTypeFromServiceName('USBXHCI'),
          UsbControllerType.xhci,
        );
        expect(
          controllerTypeFromServiceName('usbehci'),
          UsbControllerType.ehci,
        );
        expect(
          controllerTypeFromServiceName('usbohci'),
          UsbControllerType.ohci,
        );
        expect(
          controllerTypeFromServiceName('usbuhci'),
          UsbControllerType.uhci,
        );
        expect(
          controllerTypeFromServiceName('usbvhci'),
          UsbControllerType.vhci,
        );
      },
    );
    test(
      'unknown name / hci at the head / no hci substring → unknown (acceptable degradation)',
      () {
        expect(
          controllerTypeFromServiceName('usb3hcd'),
          UsbControllerType.unknown,
        );
        expect(controllerTypeFromServiceName('hci'), UsbControllerType.unknown);
        expect(
          controllerTypeFromServiceName('nvme-core'),
          UsbControllerType.unknown,
        );
        expect(controllerTypeFromServiceName(''), UsbControllerType.unknown);
      },
    );
  });

  group('mapDeviceSpeed (_EX byte 23 value domain)', () {
    test(
      '0-4 mapped + out of range → unknown (fake data is more dangerous than missing data)',
      () {
        expect(mapDeviceSpeed(0), UsbSpeed.low);
        expect(mapDeviceSpeed(1), UsbSpeed.full);
        expect(mapDeviceSpeed(2), UsbSpeed.high);
        expect(mapDeviceSpeed(3), UsbSpeed.superSpeed);
        expect(mapDeviceSpeed(4), UsbSpeed.superSpeedPlus);
        expect(mapDeviceSpeed(0x7f), UsbSpeed.unknown);
      },
    );
    test(
      '_V2 two-bit joint check for Super/SuperPlus (nusb hub.rs isomorphism — flags before Speed)',
      () {
        // Gen2 port + Gen2 device: all four flags set, so even Speed=3
        // reads SuperPlus (_EX.Speed never distinguishes SS from SSP).
        expect(mapDeviceSpeed(3, v2Flags: 0x0F), UsbSpeed.superSpeedPlus);
        // Gen1 port + Gen1 device: the two Super bits.
        expect(mapDeviceSpeed(3, v2Flags: 0x03), UsbSpeed.superSpeed);
        // Gen1 port + Gen2 device (downgraded: the operating-at-SSP bit
        // 0x04 missing) — report the operating speed, not the capability.
        expect(mapDeviceSpeed(3, v2Flags: 0x0B), UsbSpeed.superSpeed);
      },
    );
    test(
      '_V2 criterion miss falls back to direct Speed mapping (USB2 device flags=0)',
      () {
        expect(mapDeviceSpeed(2, v2Flags: 0x00), UsbSpeed.high);
        expect(mapDeviceSpeed(1, v2Flags: 0x00), UsbSpeed.full);
      },
    );
  });

  group('parseConnectionInformationEx (packed layout golden vectors)', () {
    // Captured on hardware (mouse 046D:C077, port 6): returned=46, 1 pipe.
    const mouseDeviceDescriptor = [
      0x12, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x08, //
      0x6d, 0x04, 0x77, 0xc0, 0x00, 0x72, 0x01, 0x02, 0x00, 0x01,
    ];
    test(
      'mouse vector: Low speed / addr 4 / 1 pipe / all descriptor fields',
      () {
        final b = Uint8List(exOffsetPipeList);
        b.setAll(0, [0x06, 0x00, 0x00, 0x00]);
        b.setAll(exOffsetDeviceDescriptor, mouseDeviceDescriptor);
        b[exOffsetCurrentConfigurationValue] = 1;
        b[exOffsetSpeed] = 0; // Low
        b[exOffsetDeviceIsHub] = 0;
        b[exOffsetDeviceAddress] = 4;
        b[exOffsetNumberOfOpenPipes] = 1;
        b[exOffsetConnectionStatus] = 1; // DeviceConnected

        final info = parseConnectionInformationEx(b);
        expect(info, isNotNull);
        expect(info!.deviceDescriptor, mouseDeviceDescriptor);
        expect(info.currentConfigurationValue, 1);
        expect(info.speedCode, usbDeviceSpeedLow);
        expect(info.isHub, isFalse);
        expect(info.deviceAddress, 4);
        expect(info.numberOfOpenPipes, 1);
        expect(info.connectionStatusCode, 1);
      },
    );

    test(
      'RTL NIC vector: High / addr 0x0201 / 5 pipes (addr>255 validates LE semantics)',
      () {
        final b = Uint8List(exOffsetPipeList);
        b.setAll(exOffsetDeviceDescriptor, [
          0x12, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x40, //
          0xda, 0x0b, 0x11, 0xc8, 0x00, 0x02, 0x01, 0x02, 0x03, 0x01,
        ]);
        b[exOffsetSpeed] = 2;
        // Explicit little-endian placement: low byte 0x01 / high byte 0x02
        // → bus address 0x0201 (513) — the value verified on hardware.
        b[exOffsetDeviceAddress] = 0x01;
        b[exOffsetDeviceAddress + 1] = 0x02;
        b[exOffsetNumberOfOpenPipes] = 5;
        final info = parseConnectionInformationEx(b);
        expect(info!.speedCode, usbDeviceSpeedHigh);
        expect(info.deviceAddress, 0x0201);
        expect(info.numberOfOpenPipes, 5);
      },
    );

    test('malformed (length too short / bLength not 18) → null', () {
      expect(parseConnectionInformationEx(Uint8List(10)), isNull);
      final b = Uint8List(exOffsetPipeList);
      b[exOffsetDeviceDescriptor] = 0x09; // not 18
      expect(parseConnectionInformationEx(b), isNull);
    });
    test('ConnectionStatus skip vector (unplug-transient defense)', () {
      // USB_CONNECTION_STATUS order (usbioctl.h): NoDeviceConnected=0,
      // DeviceConnected=1, everything else a failure code — enumeration
      // accepts only 1 (anything != 1 is skipped).
      HubConnectionInfo exWithStatus(int statusCode) {
        final b = Uint8List(exOffsetPipeList);
        b.setAll(exOffsetDeviceDescriptor, mouseDeviceDescriptor);
        b[exOffsetConnectionStatus] = statusCode;
        return parseConnectionInformationEx(b)!;
      }

      expect(isConnectionAlive(exWithStatus(1)), isTrue); // DeviceConnected
      expect(isConnectionAlive(exWithStatus(0)), isFalse); // NoDeviceConnected
      expect(
        isConnectionAlive(exWithStatus(2)),
        isFalse,
      ); // failure code (DeviceFailed family)
      expect(
        isConnectionAlive(exWithStatus(5)),
        isFalse,
      ); // any other failure code
    });
  });

  group('trimDescriptor (ioctl tail-padding truncation)', () {
    test('device: bLength=18 truncates the full read', () {
      final raw = Uint8List(4095)..[0] = 18;
      expect(trimDescriptor(raw, usbDescriptorTypeDevice).length, 18);
    });
    test(
      'configuration: wTotalLength truncates consistently in both directions',
      () {
        final raw = Uint8List(4095)
          ..[0] = 9
          ..[1] = 2
          ..[2] =
              0x22 // wTotalLength = 0x0022 = 34
          ..[3] = 0x00;
        expect(trimDescriptor(raw, usbDescriptorTypeConfiguration).length, 34);
      },
    );
    test(
      'bos: wTotalLength truncation (bLength=5 is always just the header itself)',
      () {
        // Real header captured from the reference device: 05 0F 21 00 01 —
        // wTotalLength=33, bNumDeviceCaps=1 (a 28-byte MS OS 2.0 platform
        // capability follows).
        final raw = Uint8List(4095)
          ..[0] = 5
          ..[1] = 0x0F
          ..[2] =
              0x21 // wTotalLength = 0x0021 = 33
          ..[3] = 0x00
          ..[4] = 1;
        expect(trimDescriptor(raw, usbDescriptorTypeBos).length, 33);
      },
    );
    test(
      'bos: header truncated < 4B (wTotalLength field unreadable) → falls back unchanged',
      () {
        final raw = Uint8List.fromList([5, 0x0F, 0x21]);
        expect(trimDescriptor(raw, usbDescriptorTypeBos), same(raw));
      },
    );
    test(
      'bos: wTotalLength out of range → falls back to the full read unchanged',
      () {
        final raw = Uint8List(8)
          ..[0] = 5
          ..[1] = 0x0F
          ..[2] =
              0x22 // 34 > raw 8B
          ..[3] = 0x00;
        expect(trimDescriptor(raw, usbDescriptorTypeBos), same(raw));
      },
    );
    test(
      'string: bLength truncation (observed 256 full read returning a true length of 36)',
      () {
        final raw = Uint8List(256)
          ..[0] =
              0x24 // 36
          ..[1] = 3;
        expect(trimDescriptor(raw, usbDescriptorTypeString).length, 36);
      },
    );
    test(
      'declared length out of range (0 / beyond raw) → falls back unchanged',
      () {
        final raw = Uint8List(8)..[0] = 0;
        expect(trimDescriptor(raw, usbDescriptorTypeString), same(raw));
        final over = Uint8List(8)..[0] = 99;
        expect(trimDescriptor(over, usbDescriptorTypeString), same(over));
        expect(trimDescriptor(Uint8List(0), usbDescriptorTypeDevice).length, 0);
      },
    );
  });

  group('parseMultiSz (shared by interface list / MULTI_SZ properties)', () {
    test('double-NUL termination and empty-string terminator', () {
      expect(parseMultiSz([0x005c, 0x003f, 0, 0x0055, 0x0053, 0x0042, 0, 0]), [
        r'\?',
        'USB',
      ]);
      expect(parseMultiSz([0]), isEmpty);
      expect(parseMultiSz(const []), isEmpty);
      // Single-NUL terminator (length-truncated form) — preceding strings still parse.
      expect(parseMultiSz([0x0041, 0, 0x0042, 0]), ['A', 'B']);
    });
  });

  group(
    'decodeDevPropString (shared decoder for devnode / interface property reads)',
    () {
      test(
        'NUL truncation / no NUL takes all / empty string becomes null / odd-byte tail dropped',
        () {
          final buf = ffi.calloc<Uint8>(64);
          try {
            void write(int offset, List<int> units) {
              for (var i = 0; i < units.length; i++) {
                final u = units[i];
                buf[offset + i * 2] = u & 0xff;
                buf[offset + i * 2 + 1] = u >> 8;
              }
            }

            // NUL truncation: 'AB\\0C' → 'AB' (typical CM buffer shape — regvalues carry a trailing NUL).
            write(0, [0x41, 0x42, 0, 0x43]);
            expect(decodeDevPropString(buf, 8), 'AB');

            // No NUL: decode everything.
            write(0, [0x41, 0x42]);
            expect(decodeDevPropString(buf, 4), 'AB');

            // All NUL / zero length → empty string maps to null.
            write(0, [0]);
            expect(decodeDevPropString(buf, 2), isNull);
            expect(decodeDevPropString(buf, 0), isNull);

            // Odd trailing byte dropped (cut at UTF-16 units); clear the
            // buffer first to exclude residue from earlier writes.
            buf.asTypedList(64).fillRange(0, 64, 0);
            write(0, [0x41]);
            expect(decodeDevPropString(buf, 5), 'A');
          } finally {
            ffi.calloc.free(buf);
          }
        },
      );
    },
  );

  group('parseHardwareIdInterfaceNumber (usbccgp child PDO criterion)', () {
    test(
      'same golden vectors as nusb (2 hex after &MI_, last occurrence wins)',
      () {
        expect(
          parseHardwareIdInterfaceNumber(r'USB\VID_1234&PID_5678&MI_0A'),
          10,
        );
        expect(
          parseHardwareIdInterfaceNumber(
            r'USB\VID_9999&PID_AAAA&REV_0101&MI_01',
          ),
          1,
        );
      },
    );
    test('no &MI_ / fewer than 2 trailing chars / non-hex → null', () {
      expect(parseHardwareIdInterfaceNumber(''), isNull);
      expect(parseHardwareIdInterfaceNumber(r'USB\VID_1234&PID_5678'), isNull);
      expect(parseHardwareIdInterfaceNumber(r'USB\VID_1234&MI_X1'), isNull);
      expect(parseHardwareIdInterfaceNumber(r'USB\VID_1234&MI_1'), isNull);
    });
  });

  group(
    'selectUsbccgpChildIndex (max ≤ target — IAD multi-interface shared PDO)',
    () {
      test(
        'filters unparsable and out-of-range entries, takes the largest interface number ≤ target',
        () {
          // Children arrive in CM_Get_Child/Sibling order; null = HardwareIds
          // without &MI_ (non-interface PDO, e.g. an interface-association
          // child).
          expect(selectUsbccgpChildIndex([null, 0, 2, 5], 3), 2);
          expect(selectUsbccgpChildIndex([null, 0, 2, 5], 5), 3);
          expect(selectUsbccgpChildIndex([null, 0, 2, 5], 0), 1);
          expect(
            selectUsbccgpChildIndex([4, 0], 3),
            1,
          ); // the larger interface is filtered out, the smaller wins
        },
      );
      test('no candidate (all null / all > target / empty list) → -1', () {
        expect(selectUsbccgpChildIndex([null, null], 3), -1);
        expect(selectUsbccgpChildIndex([7, 9], 3), -1);
        expect(selectUsbccgpChildIndex(const [], 3), -1);
      });
    },
  );

  group('mapWinControlError (Windows column control path)', () {
    test(
      'STALL primary codes → UsbControlStallException (control subtype, marker attached)',
      () {
        final e = mapWinControlError(31, 'GET_DESCRIPTOR');
        expect(e, isA<UsbControlStallException>());
        expect(
          e,
          isA<UsbControlException>(),
          reason: 'marker interface attached',
        );
        expect(
          e,
          isA<UsbStallException>(),
          reason: 'parent-type catch surface unchanged',
        );
        expect(e, isNot(isA<UsbAmbiguousStallException>()));
      },
    );
    test('kernel timeout dual codes → UsbControlTimeoutException', () {
      expect(mapWinControlError(121, 'X'), isA<UsbControlTimeoutException>());
      expect(mapWinControlError(1460, 'X'), isA<UsbControlTimeoutException>());
    });
    test('disconnect three codes → UsbDisconnectedException', () {
      expect(mapWinControlError(2, 'X'), isA<UsbDisconnectedException>());
      expect(mapWinControlError(1167, 'X'), isA<UsbDisconnectedException>());
      expect(mapWinControlError(433, 'X'), isA<UsbDisconnectedException>());
    });
    test('cancel dual codes → UsbTransferCancelledException', () {
      expect(
        mapWinControlError(995, 'X'),
        isA<UsbTransferCancelledException>(),
      );
      expect(
        mapWinControlError(1235, 'X'),
        isA<UsbTransferCancelledException>(),
      );
    });
    test('off-table codes → UsbUnknownException carrying the code', () {
      final e = mapWinControlError(5, 'X');
      expect(e, isA<UsbUnknownException>());
      expect(e.osErrorCode, 5);
    });
  });

  group('mapWinAltSettingError (nusb set_alt_setting isomorphism)', () {
    test('ERROR_NOT_FOUND → NotFound；ERROR_BAD_COMMAND → Disconnected', () {
      expect(mapWinAltSettingError(1168, 'X'), isA<UsbNotFoundException>());
      expect(mapWinAltSettingError(22, 'X'), isA<UsbDisconnectedException>());
    });
    test(
      'the rest go through the shared control-path mapping (disconnect / unknown fallback)',
      () {
        expect(
          mapWinAltSettingError(1167, 'X'),
          isA<UsbDisconnectedException>(),
        );
        expect(mapWinAltSettingError(87, 'X'), isA<UsbUnknownException>());
      },
    );
    test(
      'GEN_FAILURE split delegation: in-place parent UsbStallException does not leak the marker',
      () {
        // setAltSetting is outside the UsbControlException family (the
        // controlTransfer* surface) — GEN_FAILURE must not be translated
        // into a control subtype on this path.
        final e = mapWinAltSettingError(31, 'X');
        expect(e, isA<UsbStallException>());
        expect(e, isNot(isA<UsbControlStallException>()));
        expect(e, isNot(isA<UsbControlException>()));
      },
    );
    test(
      'existing leak residue pinned (deliberate deviation upheld as final)',
      () {
        // Known documented residual: SEM_TIMEOUT(121)/1460 delegate to
        // ControlTimeout and the ABORTED family (995/1235) to Cancelled —
        // both carry the UsbControlException marker, so a setAltSetting
        // failure can surface as either marked type. Pinned so the leak
        // surface is neither widened nor narrowed unintentionally.
        final e1 = mapWinAltSettingError(121, 'X');
        expect(e1, isA<UsbControlTimeoutException>());
        expect(
          e1,
          isA<UsbControlException>(),
          reason: 'current residue state: the leak carries the marker',
        );
        expect(
          mapWinAltSettingError(1460, 'X'),
          isA<UsbControlTimeoutException>(),
        );
        final e2 = mapWinAltSettingError(995, 'X');
        expect(e2, isA<UsbTransferCancelledException>());
        expect(
          e2,
          isA<UsbControlException>(),
          reason: 'current residue state: the leak carries the marker',
        );
        expect(
          mapWinAltSettingError(1235, 'X'),
          isA<UsbTransferCancelledException>(),
        );
      },
    );
  });

  group('mapWinTransferCompletionError (Windows column full table)', () {
    test(
      'ERROR_GEN_FAILURE → ambiguousStall (only this code surfaces as the subtype)',
      () {
        expect(
          mapWinTransferCompletionError(31),
          BackendTransferError.ambiguousStall,
        );
      },
    );
    test('disconnect three codes → disconnected', () {
      expect(
        mapWinTransferCompletionError(2),
        BackendTransferError.disconnected,
      );
      expect(
        mapWinTransferCompletionError(1167),
        BackendTransferError.disconnected,
      );
      expect(
        mapWinTransferCompletionError(433),
        BackendTransferError.disconnected,
      );
    });
    test(
      'cancel dual codes → cancelled (convenience-layer timeout typed via the core Timer + this category)',
      () {
        expect(
          mapWinTransferCompletionError(995),
          BackendTransferError.cancelled,
        );
        expect(
          mapWinTransferCompletionError(1235),
          BackendTransferError.cancelled,
        );
      },
    );
    test(
      'off-table codes (incl. control-transfer kernel timeout codes 121/1460) → unknown fallback carrying the code',
      () {
        // 121/1460 are device-level control codes (not in the transfer
        // table); with the pipe timeout policy zeroed they should never
        // appear here — if they do, unknown keeps the real code.
        expect(
          mapWinTransferCompletionError(121),
          BackendTransferError.unknown,
        );
        expect(
          mapWinTransferCompletionError(1460),
          BackendTransferError.unknown,
        );
        expect(mapWinTransferCompletionError(8), BackendTransferError.unknown);
      },
    );
  });

  group('mapWinSubmitError (submission-side failure classification)', () {
    test(
      'disconnect codes → disconnected (closes new submits after disconnect)',
      () {
        expect(mapWinSubmitError(2), BackendTransferError.disconnected);
        expect(mapWinSubmitError(1167), BackendTransferError.disconnected);
        expect(mapWinSubmitError(433), BackendTransferError.disconnected);
        // ERROR_BAD_COMMAND: disconnected on the submit side (the submit
        // set is wider than the completion set — 22 is off-table there).
        expect(mapWinSubmitError(22), BackendTransferError.disconnected);
      },
    );
    test('truly unknown (ENOMEM etc.) → other (transfer never left)', () {
      // errorNotEnoughMemory (the submit-side libc malloc failure code):
      // pinned via both the constant and the bare 8.
      expect(mapWinSubmitError(8), BackendTransferError.other);
      expect(
        mapWinSubmitError(errorNotEnoughMemory),
        BackendTransferError.other,
      );
      expect(mapWinSubmitError(31), BackendTransferError.other);
    });
  });

  group(
    'mapWinControlCompletion (completion-side typing — timedOut flag × completion code)',
    () {
      // A user-space timeout is a timer-driven CancelIoEx completing with
      // the same code 995 as a close/release cancel — the only typing
      // discriminator is the timedOut flag (first trigger wins).
      test(
        '995 + timedOut → ControlTimeout (userland timer cancel surface)',
        () {
          final e = mapWinControlCompletion(
            995,
            timedOut: true,
            what: 'control IN(…)',
          );
          expect(e, isA<UsbControlTimeoutException>());
          // Timeout exceptions carry no osErrorCode — a user-space cancel has
          // no kernel timeout code (121/1460 are kernel-path only and cannot
          // appear in this form).
          expect(e.osErrorCode, isNull);
        },
      );
      test(
        '995/1235 + not timedOut → Cancelled (close / release cancel surface)',
        () {
          expect(
            mapWinControlCompletion(995, timedOut: false, what: 'w'),
            isA<UsbTransferCancelledException>(),
          );
          expect(
            mapWinControlCompletion(1235, timedOut: false, what: 'w'),
            isA<UsbTransferCancelledException>(),
          );
        },
      );
      test(
        '1235 + timedOut → ControlTimeout (the other half of the dual-code set)',
        () {
          // The predicate is (timedOut && (995 || 1235)): 995+timedOut is
          // pinned above; this pins the ||'s second operand — narrowing the
          // code set turns this red.
          expect(
            mapWinControlCompletion(1235, timedOut: true, what: 'w'),
            isA<UsbControlTimeoutException>(),
          );
        },
      );
      test(
        'timedOut does not hijack non-cancel codes (success is not typed as timeout; error codes go through the original mapping)',
        () {
          // Success short-circuits before mapping (submitControl onCompleted
          // branch) — this pins that the flag affects only the two cancel
          // codes: a real error like STALL 31 keeps its original type.
          expect(
            mapWinControlCompletion(31, timedOut: true, what: 'w'),
            isA<UsbStallException>(),
          );
          expect(
            mapWinControlCompletion(2, timedOut: true, what: 'w'),
            isA<UsbDisconnectedException>(),
          );
        },
      );
      test(
        'kernel timeout codes 121/1460 → ControlTimeout (mapping table unchanged)',
        () {
          expect(
            mapWinControlCompletion(121, timedOut: false, what: 'w'),
            isA<UsbControlTimeoutException>(),
          );
          expect(
            mapWinControlCompletion(1460, timedOut: false, what: 'w'),
            isA<UsbControlTimeoutException>(),
          );
        },
      );
    },
  );

  group(
    'control-transfer id range (isolated from the pipe IO table — macOS refcon range isomorphism)',
    () {
      test(
        'base with high bit 1 + monotonic allocator; 2^31 wraparound stays in range',
        () {
          expect(kWindowsControlIdBase, 0x80000000);
          expect(nextWindowsControlId(0), 0x80000000);
          expect(nextWindowsControlId(1), 0x80000001);
          // Wrap boundary: the seq is masked and re-based — always within [0x80000000, 0xFFFFFFFF].
          expect(nextWindowsControlId(0x7fffffff), 0xffffffff);
          expect(nextWindowsControlId(0x80000000), 0x80000000);
          // Disjoint from the core registry's transferId space (monotonic
          // small ints from 1): no small id ever lands inside the control
          // interval (the high bit stays clear).
          for (final registryId in [1, 2, 1000, 0x7fffffff]) {
            expect(
              registryId & kWindowsControlIdBase,
              0,
              reason:
                  'registry id $registryId must not fall into the control range',
            );
          }
        },
      );
    },
  );

  // -------------------------------------------------------------------------
  // Pure-function surface: decision helpers / constant pins / convergence logic.
  // -------------------------------------------------------------------------

  group('B5 presence triple convergence (probeDevicePresence)', () {
    test('present on first sight → a single probe concludes true', () {
      var calls = 0;
      final present = probeDevicePresence(
        42,
        probeOnce: (_) {
          calls++;
          return true;
        },
      );
      expect(present, isTrue);
      expect(calls, 1, reason: 'converges on presence — no second call');
    });

    test(
      'transient busy first-fail then success → one retry converges to true',
      () {
        var calls = 0;
        final present = probeDevicePresence(
          42,
          probeOnce: (_) {
            calls++;
            return calls == 1
                ? false
                : true; // first call fails (transient), second succeeds
          },
        );
        expect(present, isTrue);
        expect(calls, 2);
      },
    );

    test('both attempts fail → concluded absent', () {
      var calls = 0;
      final present = probeDevicePresence(
        42,
        probeOnce: (_) {
          calls++;
          return false;
        },
      );
      expect(present, isFalse);
      expect(
        calls,
        2,
        reason: 'one retry is the cap — two failures converge to absent',
      );
    });
  });

  group('B6 instanceId dual-path resolution (resolveInstanceId)', () {
    test('regex fast-path hit → zero property reads', () {
      var reads = 0;
      final id = resolveInstanceId(
        r'\\?\usb#vid_046d&pid_c077#5&2cf64626&0&6#{g}',
        propertyReader: (_) {
          reads++;
          return null;
        },
      );
      expect(id, r'usb\vid_046d&pid_c077\5&2cf64626&0&6');
      expect(reads, 0, reason: 'fast-path hit does not touch the FFI fallback');
    });

    test('regex miss (non-standard shape) → property-read fallback', () {
      final id = resolveInstanceId(
        r'\\?\swd#cm_win32ows#...',
        propertyReader: (p) => p.isEmpty ? null : r'USB\VID_0951\ABC',
      );
      expect(id, r'USB\VID_0951\ABC');
    });

    test('both paths miss → null (skipped on the enumeration surface)', () {
      expect(
        resolveInstanceId(
          r'\\?\swd#cm_win32ows#...',
          propertyReader: (_) => null,
        ),
        isNull,
      );
    });
  });

  group('B4 force gates and keep-alive (teardownForceDue)', () {
    test('neither gate crossed → no forcing (wait-level continues)', () {
      expect(
        teardownForceDue(
          turns: 100,
          elapsed: const Duration(seconds: 10),
          maxTurns: 2000,
          maxWait: const Duration(seconds: 60),
        ),
        isFalse,
      );
    });

    test(
      'wall-clock crossed → force (leading gate — anchor ~38s < 60s coverage window)',
      () {
        expect(
          teardownForceDue(
            turns: 100,
            elapsed: const Duration(seconds: 60),
            maxTurns: 2000,
            maxWait: const Duration(seconds: 60),
          ),
          isTrue,
        );
      },
    );

    test('round count crossed → force (fallback gate)', () {
      expect(
        teardownForceDue(
          turns: 2000,
          elapsed: const Duration(seconds: 1),
          maxTurns: 2000,
          maxWait: const Duration(seconds: 60),
        ),
        isTrue,
      );
    });

    test('default arguments = production gate values (2000 rounds / 60s)', () {
      expect(
        teardownForceDue(turns: 1999, elapsed: const Duration(seconds: 59)),
        isFalse,
      );
      expect(
        teardownForceDue(turns: 2000, elapsed: const Duration(seconds: 0)),
        isTrue,
      );
      expect(
        teardownForceDue(turns: 0, elapsed: const Duration(seconds: 60)),
        isTrue,
      );
    });
  });

  group('B9 release free decision (releaseFreeDecision)', () {
    test(
      'group-head handle → groupOwned (group close frees uniformly, in-flight irrelevant)',
      () {
        expect(
          releaseFreeDecision(isGroupFirst: true, hasOwnedInFlight: true),
          ReleaseFreeDecision.groupOwned,
        );
        expect(
          releaseFreeDecision(isGroupFirst: true, hasOwnedInFlight: false),
          ReleaseFreeDecision.groupOwned,
        );
      },
    );

    test(
      'derived handle with in-flight transfers on this interface → deferred (immediate free = dangling UB)',
      () {
        expect(
          releaseFreeDecision(isGroupFirst: false, hasOwnedInFlight: true),
          ReleaseFreeDecision.deferred,
        );
      },
    );

    test(
      'derived handle without in-flight transfers → immediate (normal path unchanged)',
      () {
        expect(
          releaseFreeDecision(isGroupFirst: false, hasOwnedInFlight: false),
          ReleaseFreeDecision.immediate,
        );
      },
    );
  });

  group('constant pins (B3 RAW_IO / B7 action enum)', () {
    test('RAW_IO pipe policy = 0x07 (SDK winusbio.h:53)', () {
      expect(rawIoPolicy, 0x07);
    });

    test(
      'CM_NOTIFY_ACTION enum values: ARRIVAL=0 / REMOVAL=1 (post-erratum ABI surface)',
      () {
        expect(cmNotifyActionDeviceInterfaceArrival, 0);
        expect(cmNotifyActionDeviceInterfaceRemoval, 1);
      },
    );
  });

  group(
    'ioctl code literal pins (CTL_CODE expansion — independent source of truth)',
    () {
      // CTL_CODE(DeviceType, Function, Method, Access) =
      //   DeviceType<<16 | Access<<14 | Function<<2 | Method
      // FILE_DEVICE_USB = 0x22, METHOD_BUFFERED = 0, FILE_ANY_ACCESS = 0.
      // The literals are derived independently from the expansion (the
      // same discipline as the Linux ioctl golden-vector group,
      // linux_usbfs_layout_test.dart).
      test(
        'three hub ioctl codes expand via CTL_CODE(0x22, fn, BUFFERED, ANY)',
        () {
          expect(
            ioctlUsbGetNodeConnectionInformationEx,
            0x220000 | (0x112 << 2),
          );
          expect(
            ioctlUsbGetDescriptorFromNodeConnection,
            0x220000 | (0x104 << 2),
          );
          expect(
            ioctlUsbGetNodeConnectionInformationExV2,
            0x220000 | (0x117 << 2),
          );
          // The expansion results themselves (a second-level pin against <<2 slips):
          expect(ioctlUsbGetNodeConnectionInformationEx, 0x220448);
          expect(ioctlUsbGetDescriptorFromNodeConnection, 0x220410);
          expect(ioctlUsbGetNodeConnectionInformationExV2, 0x22045c);
        },
      );

      test('_V2 input/output bits and caps', () {
        expect(usbProtocolsV2Input, 0x07); // USB110|USB200|USB300 = 0b111
        expect(v2FlagOperatingAtSuperSpeedOrHigher, 0x01);
        expect(v2FlagSuperSpeedCapableOrHigher, 0x02);
        expect(v2FlagOperatingAtSuperSpeedPlusOrHigher, 0x04);
        expect(v2FlagSuperSpeedPlusCapableOrHigher, 0x08);
        expect(hubDescriptorMaxLength, 4095); // 12-byte header + 4083 data cap
      });
    },
  );

  group(
    '_EX packed offset literal pins (independent source of truth for the struct layout)',
    () {
      // USB_NODE_CONNECTION_INFORMATION_EX layout (usbioctl.h, packed):
      //   ConnectionIndex ULONG@0(4) → DeviceDescriptor@4(18) →
      //   CurrentConfigurationValue UCHAR@22 → Speed UCHAR@23 →
      //   DeviceIsHub UCHAR@24 → DeviceAddress USHORT@25 →
      //   NumberOfOpenPipes ULONG@27 → ConnectionStatus ULONG@31 →
      //   PipeList@35 (11 bytes each).
      // Round-tripping vectors built from the same constants would stay
      // green if the constants shifted; this group pins the layout with
      // independently derived literals.
      test(
        'eight offset constants = values derived from the struct definition',
        () {
          expect(exOffsetDeviceDescriptor, 4);
          expect(exOffsetCurrentConfigurationValue, 22); // 4 + 18
          expect(exOffsetSpeed, 23); // +1 (UCHAR)
          expect(exOffsetDeviceIsHub, 24); // +1 (UCHAR)
          expect(exOffsetDeviceAddress, 25); // +1 (UCHAR); USHORT takes 2
          expect(exOffsetNumberOfOpenPipes, 27); // 25 + 2
          expect(exOffsetConnectionStatus, 31); // 27 + 4 (ULONG)
          expect(exOffsetPipeList, 35); // 31 + 4 (ULONG)
        },
      );
    },
  );

  group('WinUsbSetupPacket by-value ABI layout (winusb.h pragma pack(1))', () {
    // 8 bytes by value with offsets 0/1/2/4/6 and no padding — a
    // misaligned layout does not crash but silently sends wrong packets
    // (the by-value ABI failure mode), so field placement must be pinned.
    test('sizeOf = 8; five fields land at offsets 0/1/2/4/6', () {
      expect(sizeOf<WinUsbSetupPacket>(), 8);
      final p = ffi.calloc<WinUsbSetupPacket>();
      addTearDown(() => ffi.calloc.free(p));
      p.ref
        ..requestType = 0x80
        ..request = 0x06
        ..value = 0x0304
        ..index = 0x0409
        ..length = 0x00ff;
      final bytes = p.cast<Uint8>().asTypedList(8);
      // Little-endian byte placement: requestType@0 / request@1 /
      // value@2-3 / index@4-5 / length@6-7.
      expect(bytes.sublist(0, 2), [0x80, 0x06]);
      expect(bytes[2] | (bytes[3] << 8), 0x0304);
      expect(bytes[4] | (bytes[5] << 8), 0x0409);
      expect(bytes[6] | (bytes[7] << 8), 0x00ff);
    });
  });
}
