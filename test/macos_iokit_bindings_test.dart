// macOS FFI binding constant regressions (guards against sign mistakes):
// IOReturn is a signed 32-bit kern_return_t, and FFI Int32 returns sign-
// extend into a Dart int — the constants must be written as negative
// values, or switch/== comparisons never match (ExclusiveAccess would
// fall into the Unknown fallback and the NotPermitted/NoDevice/Stall/
// Timeout mappings would all break). The constants are pure literals and
// touch no dylib (top-level bindings are lazily evaluated), so this runs
// in CI on all platforms.
import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart' as ffi;
import 'package:dusb/src/backend/macos/iokit_c.dart';
import 'package:dusb/src/backend/macos/macos_probe.dart';
import 'package:dusb/src/backend/macos/macos_registry.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:test/test.dart';

void main() {
  test(
    'IOReturn family constants written signed (0xE000 range negative, Success zero)',
    () {
      const signedFamily = [
        kIOReturnNoDevice,
        kIOReturnNoResources,
        kIOReturnNotPermitted,
        kIOReturnUnsupported,
        kIOReturnBadArgument,
        kIOReturnExclusiveAccess,
        kIOReturnNotOpen,
        kIOReturnUnderrun,
        kIOReturnNotFound,
        kIOUSBPipeStalled,
        kIOUSBTransactionTimeout,
      ];
      for (final kr in signedFamily) {
        expect(
          kr,
          lessThan(0),
          reason: '0x${kr.toRadixString(16)} must be negative',
        );
      }
      expect(kIOReturnSuccess, 0);
    },
  );

  test(
    'signed values consistent with the 32-bit unsigned form (conversion self-consistent)',
    () {
      // 0xE00002C5 <-> -536870203 (observed as -0x1FFFFD3B from a real
      // USBInterfaceOpen call).
      expect(kIOReturnExclusiveAccess, 0xe00002c5 - 0x100000000);
      expect(kIOReturnExclusiveAccess, -536870203);
    },
  );

  test(
    'NotPermitted and Unsupported numerically distinct (checked against SDK IOReturn.h)',
    () {
      // 0xE00002E2 = kIOReturnNotPermitted; 0xE00002C7 = kIOReturnUnsupported
      // (a user-client rejection actually returns the latter) — both map to
      // PermissionDenied in that context, but the constants must not be
      // conflated.
      expect(kIOReturnNotPermitted, 0xe00002e2 - 0x100000000);
      expect(kIOReturnUnsupported, 0xe00002c7 - 0x100000000);
      expect(kIOReturnNotPermitted, isNot(kIOReturnUnsupported));
    },
  );

  group('mapSpeed ("Device Speed" value range → UsbSpeed)', () {
    // A missing property must not fabricate full speed: a missing or
    // out-of-range value reports unknown (fabricated data is worse than
    // missing data). This pure-function group covers the value range;
    // the missing-property path (the is-int check) lives at the
    // probeUsbDevice assembly site.
    test('0-5 value range fully mapped', () {
      expect(mapSpeed(0), UsbSpeed.low);
      expect(mapSpeed(1), UsbSpeed.full);
      expect(mapSpeed(2), UsbSpeed.high);
      expect(mapSpeed(3), UsbSpeed.superSpeed);
      expect(mapSpeed(4), UsbSpeed.superSpeedPlus);
      expect(mapSpeed(5), UsbSpeed.superSpeedPlus);
    });
    test('out of range → unknown', () {
      expect(mapSpeed(6), UsbSpeed.unknown);
      expect(mapSpeed(0xff), UsbSpeed.unknown);
      expect(mapSpeed(-1), UsbSpeed.unknown);
    });
  });

  group('macosBusIdFromLocationId (locationID high byte as two-digit hex)', () {
    // Two-digit hex of the locationID high byte, shared by the device
    // side and the bus side (constructively guarantees the same-domain
    // join). Controllers observed on real machines carry high bytes
    // "00"/"01".
    test('high byte two-digit hex (zero padding included)', () {
      expect(macosBusIdFromLocationId(0x00000000), '00');
      expect(macosBusIdFromLocationId(0x01000000), '01');
      expect(macosBusIdFromLocationId(0xff000000), 'ff');
    });
    test('low 24 bits (port-chain domain) do not participate', () {
      expect(macosBusIdFromLocationId(0x08400000), '08');
      expect(
        macosBusIdFromLocationId(0xff875000),
        macosBusIdFromLocationId(0xff000000),
      );
    });
  });

  group('hasRequiredProbeProps (required set = the full rebuild key set)', () {
    // Validation of the "enumerable subset of openable" invariant:
    // required = the full rebuild key set (descriptorRebuildKeys — the
    // field surface of the open path's _rebuildDeviceDescriptor) plus
    // locationID / USB Address (the two view-assembly keys). The base
    // vector holds only required keys (the optional-key surface is
    // separately asserted not to block).
    final base = <String, Object?>{
      'locationID': 0x08400000,
      'idVendor': 0xcafe,
      'idProduct': 0x4002,
      'USB Address': 3,
      'bcdUSB': 0x0200,
      'bcdDevice': 0x0100,
      'bDeviceClass': 0xff,
      'bDeviceSubClass': 0,
      'bDeviceProtocol': 0,
      'bMaxPacketSize0': 64,
      'iManufacturer': 1,
      'iProduct': 2,
      'iSerialNumber': 3,
      'bNumConfigurations': 1,
    };

    test(
      'all required present → true (all optional keys absent does not block — tightening must not overshoot)',
      () {
        expect(hasRequiredProbeProps(base), isTrue);
      },
    );

    test(
      'each required key missing → false (14-key skip matrix, nusb filter_map parity)',
      () {
        for (final key in [
          'locationID',
          'USB Address',
          ...descriptorRebuildKeys,
        ]) {
          final props = Map<String, Object?>.of(base)..remove(key);
          expect(
            hasRequiredProbeProps(props),
            isFalse,
            reason: 'an entry missing the required key "$key" must be skipped',
          );
        }
      },
    );

    test('required key type not int (CFString form) → false', () {
      // The is-int check pairs with readRegistryProperties' _cfToDart
      // exit: numeric keys stored as CFString read back as String
      // (non-null) — a non-int value must be blocked too, not waved
      // through.
      final props = Map<String, Object?>.of(base)..['bcdUSB'] = '0x0200';
      expect(hasRequiredProbeProps(props), isFalse);
    });

    test('descriptorRebuildKeys ⊆ probeKeys (typo guard)', () {
      // If a rebuild key were absent from probeKeys, readRegistryProperties
      // would never read it -> hasRequiredProbeProps would always be
      // false -> enumeration would go empty. The two key sets are spelled
      // out independently, so this assertion is the only structural
      // guard.
      for (final key in descriptorRebuildKeys) {
        expect(
          probeKeys,
          contains(key),
          reason: '"$key" not in probeKeys — that key would never be read',
        );
      }
    });
  });

  group('usleep real-sleep smoke test', () {
    // macOS-gated: touches libSystem.dylib for real (the other cases here
    // are pure constants runnable on all platforms; this group is the
    // exception). The binding surface is the verification surface: sleep
    // 2ms and assert the elapsed time is >= 2ms (a real sleep took
    // effect) and < 100ms (no order-of-magnitude anomaly).
    test(
      'sleep 2ms: elapsed ≥2ms with a normal magnitude',
      () {
        if (!Platform.isMacOS) return; // libSystem binding exists on macOS only
        final sw = Stopwatch()..start();
        usleepUs(2000);
        sw.stop();
        expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(2));
        expect(sw.elapsedMilliseconds, lessThan(100));
      },
      onPlatform: {
        'windows': const Skip('macOS only'),
        'linux': const Skip('macOS only'),
      },
    );
  });

  group('parseLocationId (doc-borne vectors previously untested)', () {
    // portChain is one of the three hotplug identity elements — a parsing
    // mistake would silently mismatch BackendDeviceId. Vectors below are
    // the reference self-check values plus the 32-bit truncation
    // boundary.
    test('four nusb self-check vectors', () {
      expect(parseLocationId(0xff875000), [8, 7, 5]);
      expect(parseLocationId(0x08400000), [4]);
      expect(parseLocationId(0x02040100), [0, 4, 0, 1]);
      expect(parseLocationId(0), []);
    });
    test(
      '>32-bit input truncated as UInt32 (Dart int 64-bit emulation surface)',
      () {
        // Bits above 32 must be dropped by (id << 8) & 0xffffffff — without
        // the truncation the first >> 28 shift would pick up garbage high
        // bits.
        expect(parseLocationId(0x1ff875000), [8, 7, 5]); // 33 bits
        expect(parseLocationId(0x100000000), []);
      },
    );
  });

  group(
    'FFI struct layout pins (the macOS counterpart of the Linux per-offset discipline)',
    () {
      // Pure FFI memory operations (calloc touches no dylib), runnable on
      // all platforms. Offset expectations come from natural-alignment
      // derivation of the C definitions plus on-machine verification
      // (arm64/x64 agree).
      test('IOUsbDevRequestTO: size 32; field offsets 0/1/2/4/6/8/16/20/24', () {
        expect(sizeOf<IOUsbDevRequestTO>(), 32);
        final p = ffi.calloc<IOUsbDevRequestTO>();
        addTearDown(() => ffi.calloc.free(p));
        p.ref
          ..bmRequestType = 0x80
          ..bRequest = 0x06
          ..wValue = 0x0304
          ..wIndex = 0x0409
          ..wLength = 0x00ff
          ..wLenDone = 0x11223344
          ..noDataTimeout = 50
          ..completionTimeout = 0;
        final b = p.cast<Uint8>().asTypedList(32);
        expect(b[0], 0x80, reason: 'bmRequestType@0');
        expect(b[1], 0x06, reason: 'bRequest@1');
        expect(b[2] | (b[3] << 8), 0x0304, reason: 'wValue@2 (LE)');
        expect(b[4] | (b[5] << 8), 0x0409, reason: 'wIndex@4 (LE)');
        expect(b[6] | (b[7] << 8), 0x00ff, reason: 'wLength@6 (LE)');
        // pData pointer @8 (8-aligned — exactly zero padding between
        // wLength and pData).
        expect(b[8], 0, reason: 'pData@8 start (null zero)');
        expect(
          b[16] | (b[17] << 8) | (b[18] << 16) | (b[19] << 24),
          0x11223344,
          reason:
              'wLenDone@16 (LE) — the actual accounting field of the ep0 control chain',
        );
        expect(b[20] | (b[21] << 8), 50, reason: 'noDataTimeout@20');
        expect(b[24], 0, reason: 'completionTimeout@24');
        expect(
          b.sublist(28),
          everyElement(0),
          reason: 'trailing 4-byte alignment padding',
        );
      });
      test(
        'IOUsbFindInterfaceRequest: size 8; four UInt16s field by field',
        () {
          expect(sizeOf<IOUsbFindInterfaceRequest>(), 8);
          final p = ffi.calloc<IOUsbFindInterfaceRequest>();
          addTearDown(() => ffi.calloc.free(p));
          p.ref
            ..bInterfaceClass = 0xffff
            ..bInterfaceSubClass = 0xffff
            ..bInterfaceProtocol = 0xffff
            ..bAlternateSetting = 0xffff;
          final b = p.cast<Uint8>().asTypedList(8);
          expect(
            b,
            everyElement(0xff),
            reason: 'all DontCare = 0xFFFF matches everything',
          );
        },
      );
      test(
        'IOUsbConfigurationDescriptorStruct: field offsets 0-8 agree with the packed form',
        () {
          // size is always 10 (natural Struct alignment, UInt16 aligned to 2)
          // — the kernel-side 9-byte packed overlay and this mirror agree on
          // offsets 0-8. The struct only serves as a field-read view (the
          // getConfigurationDescriptor out parameter) and takes part in no
          // size arithmetic, so the trailing pad byte has no ABI impact.
          // Pinning the field offsets and the size as they stand.
          expect(sizeOf<IOUsbConfigurationDescriptorStruct>(), 10);
          final p = ffi.calloc<IOUsbConfigurationDescriptorStruct>();
          addTearDown(() => ffi.calloc.free(p));
          p.ref
            ..bLength = 9
            ..bDescriptorType = 2
            ..wTotalLength = 0x1234
            ..bNumInterfaces = 1
            ..bConfigurationValue = 1
            ..iConfiguration = 0
            ..bmAttributes = 0x80
            ..maxPower = 25;
          final b = p.cast<Uint8>().asTypedList(10);
          expect(b[0], 9, reason: 'bLength@0');
          expect(b[1], 2, reason: 'bDescriptorType@1');
          expect(b[2] | (b[3] << 8), 0x1234, reason: 'wTotalLength@2 (LE)');
          expect(b[4], 1, reason: 'bNumInterfaces@4');
          expect(b[5], 1, reason: 'bConfigurationValue@5');
          expect(b[7], 0x80, reason: 'bmAttributes@7');
          expect(b[8], 25, reason: 'maxPower@8');
        },
      );
      test('CFUUIDBytes: size 16 (array slot)', () {
        expect(sizeOf<CFUUIDBytes>(), 16);
      });
    },
  );
}
