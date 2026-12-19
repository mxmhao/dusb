// macOS control-plane helper: error-mapping pure functions plus host
// protocol regressions.
//
// Pure Dart layer (no dylib touched: iokit_c.dart top-level bindings are
// lazily evaluated, the mapping functions are pure logic, and the helper
// body makes no FFI calls for the no-op family (detach/attach)), so this
// runs in CI on all platforms. Owning-side state machine regressions
// (guards/sweeps/mutex protocol) live in macos_control_backend_test.dart
// (macOS-gated: attaching an event source to the pump needs a real
// CFRunLoopSource).
import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:dusb/src/backend/macos/iokit_c.dart'
    show
        kIOReturnExclusiveAccess,
        kIOReturnNoDevice,
        kIOReturnNotOpen,
        kIOReturnNotFound,
        kIOReturnNoResources,
        kIOReturnNotPermitted,
        kIOReturnUnsupported;
import 'package:dusb/src/backend/macos/macos_control_plane.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  group(
    'Error mapping (pure functions — lifted as-is from macos_backend / macos_device_handle; messages and types aligned)',
    () {
      test(
        'open chain user-client creation: NotPermitted/Unsupported both map to permission denial',
        () {
          for (final kr in [kIOReturnNotPermitted, kIOReturnUnsupported]) {
            final e = mapOpenCreateFailure(kr);
            expect(
              e,
              isA<UsbPermissionDeniedException>(),
              reason: '0x${kr.toRadixString(16)}',
            );
            expect(e.osErrorCode, kr);
          }
        },
      );

      test(
        'open chain user-client creation: NoDevice → disconnected, rest Unknown',
        () {
          expect(
            mapOpenCreateFailure(kIOReturnNoDevice),
            isA<UsbDisconnectedException>(),
          );
          expect(mapOpenCreateFailure(-12345), isA<UsbUnknownException>());
        },
      );

      test(
        'USBInterfaceOpen: ExclusiveAccess → Busy, NoDevice → disconnected, rest Unknown',
        () {
          expect(
            mapClaimOpenFailure(kIOReturnExclusiveAccess, 2),
            isA<UsbBusyException>(),
          );
          expect(
            mapClaimOpenFailure(kIOReturnNoDevice, 2),
            isA<UsbDisconnectedException>(),
          );
          expect(mapClaimOpenFailure(-9999, 2), isA<UsbUnknownException>());
        },
      );

      test(
        'interface service missing → NotFound (unconfigured device has no interface surface)',
        () {
          expect(claimInterfaceNotFound(3), isA<UsbNotFoundException>());
        },
      );

      test(
        'lazy exclusive reopen: ExclusiveAccess → Busy, NoDevice/NotOpen → disconnected',
        () {
          expect(
            mapExclusiveReopenFailure(kIOReturnExclusiveAccess, 'reset'),
            isA<UsbBusyException>(),
          );
          expect(
            mapExclusiveReopenFailure(kIOReturnNoDevice, 'reset'),
            isA<UsbDisconnectedException>(),
          );
          expect(
            mapExclusiveReopenFailure(kIOReturnNotOpen, 'setConfiguration(1)'),
            isA<UsbDisconnectedException>(),
          );
          expect(
            mapExclusiveReopenFailure(-777, 'reset'),
            isA<UsbUnknownException>(),
          );
        },
      );

      test(
        'SetConfiguration: four-way dispatch (disconnected/NotFound/Busy/Unknown)',
        () {
          expect(
            mapSetConfigurationFailure(kIOReturnNoDevice, 1),
            isA<UsbDisconnectedException>(),
          );
          expect(
            mapSetConfigurationFailure(kIOReturnNotFound, 5),
            isA<UsbNotFoundException>(),
          );
          expect(
            mapSetConfigurationFailure(kIOReturnExclusiveAccess, 1),
            isA<UsbBusyException>(),
          );
          expect(
            mapSetConfigurationFailure(-4242, 1),
            isA<UsbUnknownException>(),
          );
        },
      );

      test(
        'ReEnumerate / alt family / clearHalt: disconnected code family and Unknown fallback',
        () {
          expect(
            mapResetFailure(kIOReturnNoDevice),
            isA<UsbDisconnectedException>(),
          );
          expect(
            mapResetFailure(kIOReturnNotOpen),
            isA<UsbDisconnectedException>(),
          );
          expect(mapResetFailure(-1), isA<UsbUnknownException>());
          expect(
            mapQueryAltFailure(kIOReturnNotOpen, 1),
            isA<UsbDisconnectedException>(),
          );
          expect(mapQueryAltFailure(-2, 1), isA<UsbUnknownException>());
          expect(
            mapSetAltFailure(kIOReturnNoDevice, 1, 2),
            isA<UsbDisconnectedException>(),
          );
          expect(mapSetAltFailure(-3, 1, 2), isA<UsbUnknownException>());
          expect(
            mapClearHaltFailure(kIOReturnNotOpen, 0x81),
            isA<UsbDisconnectedException>(),
          );
          expect(mapClearHaltFailure(-4, 0x81), isA<UsbUnknownException>());
        },
      );

      test(
        'disconnected family: both codes of the double-case lines pinned (the other half of the per-code switch cases)',
        () {
          // IOReturn codes are discrete and the double-case lines are written
          // per code: testing only one code leaves a missing second case
          // green. This adds the previously untested code to each of the four
          // functions (mapResetFailure already had both as the control).
          expect(
            mapSetConfigurationFailure(kIOReturnNotOpen, 1),
            isA<UsbDisconnectedException>(),
            reason: 'setConfig previously tested only NoDevice',
          );
          expect(
            mapQueryAltFailure(kIOReturnNoDevice, 1),
            isA<UsbDisconnectedException>(),
            reason: 'queryAlt previously tested only NotOpen',
          );
          expect(
            mapSetAltFailure(kIOReturnNotOpen, 1, 2),
            isA<UsbDisconnectedException>(),
            reason: 'setAlt previously tested only NoDevice',
          );
          expect(
            mapClearHaltFailure(kIOReturnNoDevice, 0x81),
            isA<UsbDisconnectedException>(),
            reason: 'clearHalt previously tested only NotOpen',
          );
        },
      );

      test('single-branch constructors (hex message format pinned)', () {
        // mapDeviceOpenFailure / mapInterfaceCreateFailure are single-branch
        // with no other references — pin the type and osErrorCode
        // passthrough.
        final e1 = mapDeviceOpenFailure(kIOReturnNoDevice);
        expect(e1, isA<UsbDisconnectedException>());
        expect(e1.osErrorCode, kIOReturnNoDevice);
        final e2 = mapInterfaceCreateFailure(kIOReturnNoResources);
        expect(e2, isA<UsbUnknownException>());
        expect(e2.osErrorCode, kIOReturnNoResources);
        // The code segment is formatted by formatOsErrorCode for the current
        // platform (hex with unsigned zero-padding for negative codes on
        // macOS, decimal elsewhere) — asserting against it pins the wiring
        // contract. A literal hex string would bake "current platform =
        // macOS" into the assertion and go red on non-mac CI.
        expect(
          e2.toString(),
          contains(
            formatOsErrorCode(kIOReturnNoResources, Platform.operatingSystem),
          ),
          reason:
              'toString code segment formatted by formatOsErrorCode for the current platform',
        );
      });

      test(
        'source-create failure family: device / interface — Unknown carrying the code',
        () {
          expect(
            mapDeviceSourceCreateFailure(-100),
            isA<UsbUnknownException>(),
          );
          expect(
            mapInterfaceSourceCreateFailure(-200, 4),
            isA<UsbUnknownException>(),
          );
        },
      );
    },
  );

  group(
    'guess fallback (pure functions aligned with nusb guess_active_config + its validity gates)',
    () {
      /// Minimal valid single-configuration descriptor (9-byte header;
      /// bConfigurationValue at offset 5; wTotalLength defaults to the full
      /// length — a valid default).
      Uint8List configBlob({int value = 1, int length = 18, int? totalLen}) {
        final b = Uint8List(length)
          ..[1] =
              2 // bDescriptorType = CONFIGURATION
          ..[0] =
              9 // bLength
          ..[5] = value;
        final t = totalLen ?? length;
        b[2] = t & 0xff;
        b[3] = t >> 8;
        return b;
      }

      test(
        'single config + interface nub present → descriptor bConfigurationValue (offset 5)',
        () {
          expect(guessActiveConfiguration([configBlob(value: 1)], true), 1);
          expect(
            guessActiveConfiguration([configBlob(value: 0x2a)], true),
            0x2a,
          );
          // Zero is also a legal guess (an unconfigured single-config device's
          // descriptor value is the configuration value, not a live one).
          expect(guessActiveConfiguration([configBlob(value: 0)], true), 0);
        },
      );

      test(
        'multiple configs / no interface nub (unconfigured) → null (nothing to guess from)',
        () {
          expect(
            guessActiveConfiguration([
              configBlob(),
              configBlob(value: 2),
            ], true),
            isNull,
            reason: 'configs.len() != 1 (nusb device.rs:52-54)',
          );
          expect(guessActiveConfiguration([configBlob()], false), isNull);
          expect(guessActiveConfiguration(<Uint8List>[], true), isNull);
        },
      );

      test(
        'verdict after malformed descriptor items are dropped (nusb ConfigurationDescriptor::new gates)',
        () {
          final short = Uint8List(5)..[1] = 2; // shorter than the 9-byte header
          final badLength = configBlob()..[0] = 5; // bLength < 9
          final badType = configBlob()..[1] = 1; // not CONFIGURATION
          // wTotalLength consistency gate: values < bLength or > the buffer
          // length are both dropped.
          final badTotalShort = configBlob(totalLen: 8); // < bLength(9)
          final badTotalLong = configBlob(totalLen: 999); // > blob.length
          // One valid + one malformed: exactly one valid item remains -> still
          // guessable (same filtering shape).
          expect(
            guessActiveConfiguration([configBlob(value: 7), short], true),
            7,
          );
          // Only malformed items -> zero valid ones -> null.
          expect(
            guessActiveConfiguration([
              short,
              badLength,
              badType,
              badTotalShort,
              badTotalLong,
            ], true),
            isNull,
          );
        },
      );
    },
  );

  group(
    'host protocol (real helper isolate + no-op family — no FFI touched, cross-platform safe; routed via shard/enumeration queues)',
    () {
      test(
        'request-response round trip: no-op family executed via the helper, reply always delivered',
        () async {
          final host = MacOsControlHost();
          addTearDown(host.dispose);
          final r1 = await host
              .forDevice(0x11)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          expect(r1, isA<ControlVoidDone>());
          final r2 = await host
              .forDevice(0x11)
              .call(const ControlAttachKernelDriver(interfaceNumber: 1));
          expect(r2, isA<ControlVoidDone>());
        },
      );

      test(
        'FIFO ordering + sequence accounting: 20 concurrent replies sealed back in send order',
        () async {
          final host = MacOsControlHost();
          addTearDown(host.dispose);
          final device = host.forDevice(0x22);
          final replies = <int>[];
          final futures = [
            for (var i = 0; i < 20; i++)
              device
                  .call(ControlDetachKernelDriver(interfaceNumber: i))
                  .then((_) => replies.add(i)),
          ];
          await Future.wait(futures);
          expect(replies, [
            for (var i = 0; i < 20; i++) i,
          ], reason: 'replies in request order (serial helper within a shard)');
        },
      );

      test(
        'in-flight count reaching zero extinguishes (helper exits naturally) → shard eviction → respawn on next touch',
        () async {
          final host = MacOsControlHost();
          addTearDown(host.dispose);
          final pending = host
              .forDevice(0x33)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          final helper = host
              .deviceQueuesForTesting[0x33]!
              .helperForTesting!; // grab the member reference while in flight
          await pending;
          // Count back to zero: the queue synchronously leaves the table
          // (shard eviction) — the stop command is enqueued at the tail and
          // the exited flag lands asynchronously.
          expect(
            host.deviceQueuesForTesting[0x33],
            isNull,
            reason: 'zero count evicts the shard synchronously',
          );
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (!helper.exitedForTesting) {
            if (DateTime.now().isAfter(deadline)) {
              fail('helper exit not landed within 5s (exited never arrived)');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          // Respawn: a new request lands a fresh queue with a new-generation
          // helper via the shard table — the slot is non-empty during the
          // in-flight window (new-generation member) and is evicted again
          // once it drains.
          final pending2 = host
              .forDevice(0x33)
              .call(const ControlAttachKernelDriver(interfaceNumber: 0));
          final helper2 = host.deviceQueuesForTesting[0x33]!.helperForTesting!;
          final r = await pending2;
          expect(r, isA<ControlVoidDone>());
          expect(
            helper2,
            isNot(same(helper)),
            reason: 'respawn = new instance (spawn is millisecond-scale)',
          );
          expect(
            host.deviceQueuesForTesting[0x33],
            isNull,
            reason: 'evicted again at zero count',
          );
        },
      );

      test(
        'dispose force-teardown: in-flight requests settle as ControlFailed (Unknown) without hanging',
        () async {
          final host = MacOsControlHost();
          final pending = host
              .forDevice(0x44)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          host.dispose();
          final r = await pending;
          expect(r, isA<ControlFailed>());
          expect((r as ControlFailed).error, isA<UsbUnknownException>());
          // Requests after disposal fail without throwing (a dead channel
          // yields a uniform ControlFailed carrier) — both the device shard
          // and the enumeration lane.
          final afterDevice = await host
              .forDevice(0x44)
              .call(const ControlAttachKernelDriver(interfaceNumber: 0));
          expect(afterDevice, isA<ControlFailed>());
          final afterProbe = await host.probes.call(
            const ControlProbeArrived(service: 0),
          );
          expect(afterProbe, isA<ControlFailed>());
        },
      );

      test(
        'notExecuted criterion — queued but never sent is true (owning side reaps)',
        () async {
          // Queued but never sent: dispose runs in the synchronous section
          // right after call (the async helper spawn is not ready yet, so the
          // request is still in the outbox) — the helper never saw it.
          final host1 = MacOsControlHost();
          final queued = host1
              .forDevice(0x55)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          host1.dispose();
          final rQueued = await queued;
          expect(rQueued, isA<ControlFailed>());
          expect(
            (rQueued as ControlFailed).notExecuted,
            isTrue,
            reason:
                'queued but never sent — the helper-side finally release never happens, the yielded resource is reaped by the caller',
          );

          // Note: the "already sent in flight -> notExecuted: false" half
          // cannot be constructed deterministically — the no-op family
          // executes in microseconds and the in-flight count drains between
          // the two awaits, extinguishing the helper before dispose could
          // catch a "sent but unanswered" window. That surface is carried
          // structurally by dispose's outbox/pending split (a sent request's
          // stop command is FIFO-ordered behind it, so the helper still
          // executes and releases).
        },
      );

      test(
        'dead channel (request after teardown) → notExecuted: true',
        () async {
          final host = MacOsControlHost();
          host.dispose();
          final r = await host
              .forDevice(0x66)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          expect(r, isA<ControlFailed>());
          expect((r as ControlFailed).notExecuted, isTrue);
        },
      );
    },
  );

  group(
    'queue separation (shard isolation + standalone enumeration lane — real helper, no-op family)',
    () {
      test(
        'shard routing: same key always the same shard, different keys different shards, enumeration lane distinct from both',
        () {
          final host = MacOsControlHost();
          addTearDown(host.dispose);
          expect(
            identical(host.forDevice(0x1), host.forDevice(0x1)),
            isTrue,
            reason: 'same key always the same shard (mutual-exclusion surface)',
          );
          expect(
            identical(host.forDevice(0x1), host.forDevice(0x2)),
            isFalse,
            reason:
                'each key its own shard (a single hung device blocks only itself)',
          );
          expect(
            identical(host.probes, host.forDevice(0x1)),
            isFalse,
            reason: 'enumeration-lane queue separate from device shards',
          );
        },
      );

      test(
        'shard isolation: a device shard spawning does not affect the enumeration lane or other-key shards',
        () async {
          final host = MacOsControlHost();
          addTearDown(host.dispose);
          // Device 0x11 in flight: its shard helper is alive, nothing else
          // spawned.
          final pending = host
              .forDevice(0x11)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          expect(
            host.deviceQueuesForTesting[0x11]!.helperForTesting,
            isNotNull,
          );
          expect(
            host.deviceQueuesForTesting.containsKey(0x22),
            isFalse,
            reason: 'untouched different key does not spawn',
          );
          expect(
            host.probeQueueForTesting.helperForTesting,
            isNull,
            reason: 'untouched enumeration lane does not spawn',
          );
          await pending;
          // After draining: the shard is evicted while the enumeration lane
          // stays reachable (the probes channel is always the same instance).
          expect(host.deviceQueuesForTesting, isEmpty);
          expect(identical(host.probes, host.probes), isTrue);

          // Enumeration lane in flight: the probe queue helper is alive while
          // the device shard table stays empty.
          final probePending = host.probes.call(
            const ControlProbeLeft(service: 0),
          );
          expect(host.probeQueueForTesting.helperForTesting, isNotNull);
          expect(host.deviceQueuesForTesting, isEmpty);
          await probePending;
          expect(
            host.probeQueueForTesting.helperForTesting,
            isNull,
            reason:
                'enumeration-lane queue extinguishes by the same counting (the probe queue has no resident shard surface)',
          );
        },
      );

      test(
        'concurrent in-flight always the same shard (eviction only when fully idle — structural premise of the mutual-exclusion surface)',
        () async {
          final host = MacOsControlHost();
          addTearDown(host.dispose);
          // Two requests for the same key issued back to back in the
          // synchronous section: both in flight -> carried by a single shard
          // (the first call creates it, the second hits the table entry);
          // eviction only after all settle.
          final p1 = host
              .forDevice(0x77)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          final p2 = host
              .forDevice(0x77)
              .call(const ControlDetachKernelDriver(interfaceNumber: 1));
          expect(
            host.deviceQueuesForTesting[0x77],
            isNotNull,
            reason: 'shard resident while in flight (not evicted)',
          );
          await Future.wait([p1, p2]);
          expect(
            host.deviceQueuesForTesting.containsKey(0x77),
            isFalse,
            reason: 'evicted at zero count after both settle',
          );
        },
      );

      test(
        'dispose full teardown: enumeration lane + all device shards settle their in-flight requests together',
        () async {
          final host = MacOsControlHost();
          final d1 = host
              .forDevice(0x1)
              .call(const ControlDetachKernelDriver(interfaceNumber: 0));
          final d2 = host
              .forDevice(0x2)
              .call(const ControlDetachKernelDriver(interfaceNumber: 1));
          final probe = host.probes.call(const ControlProbeArrived(service: 0));
          host.dispose();
          final results = await Future.wait([d1, d2, probe]);
          for (final r in results) {
            expect(
              r,
              isA<ControlFailed>(),
              reason:
                  'all queues force-torn-down and settled (resetBackend surface)',
            );
          }
        },
      );
    },
  );
}
