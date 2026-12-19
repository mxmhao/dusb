// Hotplug core regression: per-id alternate normalization (same-state
// Detached dropped, same-state Connected passed through with its
// arrival-time view), orphan Detached passed through, re-enumeration
// pairs delivered in full, watch-reset clearing the whole table, the
// watch-then-list two-leg model (putIfAbsent merge, event-view
// replacement, snapshot-window tombstones preventing revival), the four
// merged-mode scenarios (synthetic Connected / window tombstone /
// state-machine snapshot initial state / snapshot-leg failure, the last
// one including delivery-before-error order via the asyncSnapshotLeg
// knob), registration failures surfacing as stream errors, lazy
// registration, cancel releasing resources, and the disconnect ordering
// guarantee (in-flight transfers settle before the event is delivered).
//
// Fake injected, everything through the public API (debug counters via
// the @visibleForTesting exports of src/hotplug_core.dart). Per-case
// isolation as in bulk_transfer_test: resetBackend before and after.
import 'dart:async';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/handle.dart' show finalizeDisconnectedHandles;
import 'package:dusb/src/hotplug_core.dart'
    show
        debugDroppedDetachedTotal,
        debugWatchResetTotal,
        resetHotplugDebugCounters;
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

/// Bulk device (the disconnect group needs a full vector device for
/// open/claim/submit).
FakeDevice _bulkDevice() => fakeDeviceFromVector(
  loadDescriptorVectors().singleWhere(
    (v) => v.name == 'golden-usb-flash-datatraveler-3.0',
  ),
);

/// Same vector with control transfers held (the injection carrier for
/// device-level in-flight work — built directly via FakeDevice since
/// fakeDeviceFromVector has no such parameter).
FakeDevice _heldBulkDevice() {
  final v = loadDescriptorVectors().singleWhere(
    (v) => v.name == 'golden-usb-flash-datatraveler-3.0',
  );
  final plain = fakeDeviceFromVector(v);
  return FakeDevice(
    info: plain.info,
    descriptors: {
      (1, 0): v.deviceDescriptor,
      for (final (i, cfg) in v.configurations.indexed) (2, i): cfg.$2,
    },
    strings: v.strings,
    holdControlTransfers: true,
  );
}

/// Event collector: waits for the stream to go quiet (two event-loop
/// turns with no new events) before snapshotting.
Future<List<UsbHotplugEvent>> _drain(Stream<UsbHotplugEvent> stream) async {
  final events = <UsbHotplugEvent>[];
  final sub = stream.listen(events.add);
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
  await sub.cancel();
  return events;
}

void main() {
  setUp(() {
    resetBackend();
    resetHotplugDebugCounters();
  });
  tearDown(() {
    resetBackend();
    resetHotplugDebugCounters();
  });

  group('lifecycle', () {
    test(
      'lazy registration: without listen no registration is held; listening activates it',
      () async {
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final stream = watchDevices(); // return value not subscribed
        expect(
          fake.watcherCount,
          0,
          reason: 'no subscription means zero resources held',
        );
        final sub = stream.listen((_) {});
        expect(fake.watcherCount, 1);
        await sub.cancel();
        expect(
          fake.watcherCount,
          0,
          reason: 'cancel releases all registration resources',
        );
      },
    );

    test(
      'incremental stream: subscription replays no existing stock',
      () async {
        final fake = FakeUsbBackend(devices: [demoAnchor()]);
        debugBackend = fake;
        final events = await _drain(watchDevices());
        expect(events, isEmpty);
      },
    );

    test(
      'registration failure (synchronous-throw channel): delivered as a stream error then close, no rethrow',
      () async {
        debugBackend = _WatchFailsBackend();
        final events = <UsbHotplugEvent>[];
        final errors = <Object>[];
        final done = Completer<void>();
        final sub = watchDevices().listen(
          events.add,
          onError: (Object e) => errors.add(e),
          onDone: done.complete,
        );
        await done.future;
        await sub.cancel();
        expect(events, isEmpty);
        expect(errors, hasLength(1));
        expect(errors.single, isA<UsbUnknownException>());
      },
    );

    test(
      'registration failure (BackendWatchFailed channel, async-orchestration backends)',
      () async {
        final backend = _WatchFailsLateBackend();
        debugBackend = backend;
        final errors = <Object>[];
        final done = Completer<void>();
        final sub = watchDevices().listen(
          (_) {},
          onError: (Object e) => errors.add(e),
          onDone: done.complete,
        );
        await done.future;
        await sub.cancel();
        expect(errors.single, isA<StateError>());
      },
    );
  });

  group('normalization state machine', () {
    test(
      'plug/unplug strictly alternate, one each (P5 criterion face)',
      () async {
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final a = demoAnchor();
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices().listen(events.add);
        fake.plug(a);
        fake.unplug(a);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        expect(events, hasLength(2));
        expect(events[0], isA<UsbDeviceConnected>());
        expect(events[1], isA<UsbDeviceDisconnected>());
        expect(debugDroppedDetachedTotal, 0);
      },
    );

    test('same-state Detached silently dropped + debug counters', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final a = demoAnchor();
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.unplug(a); // orphan passed through
      fake.unplug(a); // same-state drop
      fake.unplug(a); // same-state drop
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
      expect(debugDroppedDetachedTotal, 2);
    });

    test(
      'same-state Connected passed through, each carrying its arrival-time view',
      () async {
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final v1 = demoAnchor();
        final v2 = FakeDevice(
          info: fakeLinuxInfo(
            id: v1.info.id, // same id (same nativeKey), fresh view
            deviceAddress: 3,
            vendorId: v1.info.vendorId,
            productId: v1.info.productId,
            deviceClass: 0,
            deviceSubclass: 0,
            deviceProtocol: 0,
            usbVersion: 0x0210,
            deviceVersion: 0x0100,
            speed: UsbSpeed.high,
            product: 'DataTraveler 3.0 (renamed)',
          ),
        );
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices().listen(events.add);
        fake.plug(v1);
        fake.plug(v2);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        final connected = events.whereType<UsbDeviceConnected>().toList();
        expect(connected, hasLength(2));
        expect(connected[0].device.product, 'DataTraveler 3.0');
        expect(
          connected[1].device.product,
          'DataTraveler 3.0 (renamed)',
          reason:
              'repeated Connected events carry their own arrival-time views',
        );
      },
    );

    test('orphan Detached passed through, not treated as an error', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.unplug(demoAnchor());
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events.single, isA<UsbDeviceDisconnected>());
    });

    test(
      're-enumeration pair delivered in full, not collapsed (Disconnected + Connected)',
      () async {
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final old = demoAnchor(nativeKey: 1);
        final renewed = demoAnchor(
          nativeKey: 2,
        ); // re-enumeration = new registry entry ID
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices().listen(events.add);
        fake.plug(old);
        await Future<void>.delayed(Duration.zero);
        fake.unplug(old);
        fake.plug(renewed);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        expect(events, hasLength(3));
        expect(events[0], isA<UsbDeviceConnected>());
        expect(events[1], isA<UsbDeviceDisconnected>());
        expect(events[2], isA<UsbDeviceConnected>());
        expect(
          (events[2] as UsbDeviceConnected).device.id,
          isNot((events[0] as UsbDeviceConnected).device.id),
          reason:
              're-enumeration gets a fresh id (guaranteed different on macOS)',
        );
      },
    );

    test(
      'ENOBUFS full-table reset: the first event after it passes through as unknown state + reset counter',
      () async {
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final a = demoAnchor();
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices().listen(events.add);
        fake.plug(a);
        fake.invalidateWatch();
        fake.unplug(
          a,
        ); // first event after reset in unknown state → passed through
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
        expect(debugWatchResetTotal, 1);
        expect(debugDroppedDetachedTotal, 0);
      },
    );

    test(
      'discriminating face of the reset semantics (test-review batch: the original test pinned only the counter, green whether or not the table is cleared)'
      ': a detached-state id passing through reset must admit another Detached',
      () async {
        // Discriminating sequence: plug → unplug (state = detached, first
        // event delivered) → invalidate (table cleared) → unplug again.
        // Cleared table = unknown-state orphan passed through (second event
        // delivered, zero drops); uncleared table = same-state Detached
        // dropped (one event, one drop).
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final a = demoAnchor();
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices().listen(events.add);
        fake.plug(a);
        fake.unplug(a);
        fake.invalidateWatch();
        fake.unplug(a);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        expect(
          events.whereType<UsbDeviceDisconnected>(),
          hasLength(2),
          reason:
              'reset clears the table: the second Detached passes through as unknown state (same-state drop if the table is uncleared)',
        );
        expect(debugDroppedDetachedTotal, 0);
        expect(debugWatchResetTotal, 1);
      },
    );

    test(
      'first Connected after reset carries a fresh view (multi-report window'
      ' add→add interleaving, library-side counterpart, test-review batch)',
      () async {
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final v1 = demoAnchor();
        final v2 = FakeDevice(
          info: fakeLinuxInfo(
            id: v1.info.id,
            deviceAddress: 3,
            vendorId: v1.info.vendorId,
            productId: v1.info.productId,
            deviceClass: 0,
            deviceSubclass: 0,
            deviceProtocol: 0,
            usbVersion: 0x0210,
            deviceVersion: 0x0100,
            speed: UsbSpeed.high,
            product: 'DataTraveler 3.0 (post-reset)',
          ),
        );
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices().listen(events.add);
        fake.plug(v1);
        fake.invalidateWatch();
        fake.plug(
          v2,
        ); // first event after reset in unknown state → passed through
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        final connected = events.whereType<UsbDeviceConnected>().toList();
        expect(connected, hasLength(2));
        expect(connected[1].device.product, 'DataTraveler 3.0 (post-reset)');
        expect(debugWatchResetTotal, 1);
      },
    );

    test(
      'cancel destroys the state table, discriminating face (test-review batch: the resubscription first event differs between'
      ' "table destroyed" and "table left over")',
      () async {
        // Discriminating sequence: plug → unplug (state = detached) →
        // cancel → resubscribe → unplug again. Table destroyed on cancel =
        // unknown-state orphan passed through (Detached delivered); table
        // left over = same-state drop (not delivered, drop counter +1).
        final fake = FakeUsbBackend();
        debugBackend = fake;
        final a = demoAnchor();
        final events1 = <UsbHotplugEvent>[];
        final sub1 = watchDevices().listen(events1.add);
        fake.plug(a);
        fake.unplug(a);
        await Future<void>.delayed(Duration.zero);
        await sub1.cancel();

        final events2 = <UsbHotplugEvent>[];
        final sub2 = watchDevices().listen(events2.add);
        fake.unplug(
          a,
        ); // new session: first event passed through as unknown state
        await Future<void>.delayed(Duration.zero);
        await sub2.cancel();
        expect(
          events2.whereType<UsbDeviceDisconnected>(),
          hasLength(1),
          reason:
              'the state table is destroyed with the subscription — a leftover table would drop same-state',
        );
        expect(debugDroppedDetachedTotal, 0);
      },
    );
  });

  group('two-leg model and official recipe behavior', () {
    test(
      'watch then list: overlap replaced by the event view + putIfAbsent merge',
      () async {
        final fake = FakeUsbBackend(devices: [demoAnchor()]);
        debugBackend = fake;

        // The canonical consumer recipe, verbatim (event views replace
        // unconditionally + putIfAbsent).
        final devices = <UsbDeviceId, UsbDevice>{};
        final deadDuringSnapshot = <UsbDeviceId>{};
        UsbDeviceId? renewedEventId;
        final sub = watchDevices().listen((e) {
          switch (e) {
            case UsbDeviceConnected(:final device):
              devices[device.id] = device;
              renewedEventId ??= device.id;
              deadDuringSnapshot.remove(device.id);
            case UsbDeviceDisconnected(:final id):
              devices.remove(id);
              deadDuringSnapshot.add(id);
          }
        });
        // A Connected arrives inside the window (before the snapshot
        // returns — the snapshot merge must not overwrite its view).
        final renewed = demoAnchor(nativeKey: 9);
        fake.plug(renewed);
        await Future<void>.delayed(Duration.zero);
        for (final d in await listDevices()) {
          devices.putIfAbsent(d.id, () => d);
        }
        deadDuringSnapshot.forEach(devices.remove);
        deadDuringSnapshot.clear();
        await sub.cancel();

        expect(devices.length, 2);
        expect(
          devices[renewedEventId]?.deviceAddress,
          renewed.info.deviceAddress,
          reason: 'the window event view wins (putIfAbsent does not overwrite)',
        );
      },
    );

    test(
      'tombstone anti-revival ordering: the unplug event arrives first, the later snapshot merge must not revive',
      () async {
        final fake = FakeUsbBackend(devices: [demoAnchor()]);
        debugBackend = fake;
        final a = fake.devices.single;

        final devices = <UsbDeviceId, UsbDevice>{};
        final deadDuringSnapshot = <UsbDeviceId>{};
        final sub = watchDevices().listen((e) {
          switch (e) {
            case UsbDeviceConnected(:final device):
              devices[device.id] = device;
              deadDuringSnapshot.remove(device.id);
            case UsbDeviceDisconnected(:final id):
              devices.remove(id);
              deadDuringSnapshot.add(id);
          }
        });
        // The snapshot data was taken during listen's synchronous section
        // (including a); the unplug happens in the synchronous window before
        // event delivery — the recipe's tombstone interleaving.
        fake.unplug(a);
        for (final d in await listDevices()) {
          devices.putIfAbsent(d.id, () => d); // snapshot no longer contains a
        }
        deadDuringSnapshot.forEach(devices.remove);
        deadDuringSnapshot.clear();
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(
          devices,
          isEmpty,
          reason:
              'unplug first + snapshot returning later: tombstone plus immediate table removal doubly guard against revival',
        );
      },
    );
  });

  group('merged mode', () {
    test(
      'scenario 1: one synthetic Connected per snapshot id (snapshot view)',
      () async {
        final a = demoAnchor(nativeKey: 1);
        final b = demoAnchor(nativeKey: 2);
        final fake = FakeUsbBackend(devices: [a, b]);
        debugBackend = fake;
        final events = await _drain(watchDevices(includeExisting: true));
        final connected = events.whereType<UsbDeviceConnected>().toList();
        expect(
          connected,
          hasLength(2),
          reason: 'exactly one synthetic event per present device',
        );
        expect(connected.map((e) => e.device.deviceAddress).toSet(), {
          a.info.deviceAddress,
          b.info.deviceAddress,
        });
      },
    );

    test(
      'scenario 2: window tombstone — a snapshot id with a window Detached is not synthesized (a later re-plug passes through normally)',
      () async {
        final fake = FakeUsbBackend(devices: [demoAnchor()]);
        debugBackend = fake;
        final a = fake.devices.single;
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices(includeExisting: true).listen(events.add);
        // Snapshot data already taken (listen's synchronous section includes
        // a); a window-period unplug → the Detached enters the buffer.
        fake.unplug(a);
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(
          events.whereType<UsbDeviceConnected>(),
          isEmpty,
          reason:
              'a snapshot id with a window event is not synthesized (internalized tombstone)',
        );
        expect(
          events.whereType<UsbDeviceDisconnected>(),
          hasLength(1),
          reason: 'real window-period events deliver as usual',
        );

        // A later re-plug is passed through normally (the tombstone does
        // not swallow subsequent real events).
        final events2 = <UsbHotplugEvent>[];
        final sub2 = watchDevices().listen(events2.add);
        fake.plug(a);
        await Future<void>.delayed(Duration.zero);
        await sub2.cancel();
        expect(events2.whereType<UsbDeviceConnected>(), hasLength(1));
      },
    );

    test(
      'scenario 2 continued: a snapshot id with a window Connected is not synthesized, the real event view wins',
      () async {
        final fake = FakeUsbBackend(devices: [demoAnchor(nativeKey: 1)]);
        debugBackend = fake;
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices(includeExisting: true).listen(events.add);
        // A fresh view arriving inside the window (same id arriving twice).
        final fresh = demoAnchor(nativeKey: 1);
        fake.plug(
          FakeDevice(
            info: fakeLinuxInfo(
              id: fresh.info.id,
              deviceAddress: 7,
              vendorId: fresh.info.vendorId,
              productId: fresh.info.productId,
              deviceClass: 0,
              deviceSubclass: 0,
              deviceProtocol: 0,
              usbVersion: 0x0210,
              deviceVersion: 0x0100,
              speed: UsbSpeed.high,
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        final connected = events.whereType<UsbDeviceConnected>().toList();
        expect(
          connected,
          hasLength(1),
          reason:
              'synthesis suppressed (the window has events) — only the real event appears',
        );
        expect(
          connected.single.device.deviceAddress,
          7,
          reason: 'the real event view wins',
        );
      },
    );

    test(
      'scenario 3: state-machine snapshot initial state — a later Detached for a baselined id passes through',
      () async {
        final fake = FakeUsbBackend(devices: [demoAnchor()]);
        debugBackend = fake;
        final a = fake.devices.single;
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices(includeExisting: true).listen(events.add);
        await Future<void>.delayed(Duration.zero);
        // The synthetic event has been delivered and the state machine
        // records attached → the unplug is passed through by alternation
        // (a wrong detached initial state would drop this event — the
        // tombstone discriminator).
        fake.unplug(a);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
        expect(debugDroppedDetachedTotal, 0);
      },
    );

    test(
      'scenario 4: snapshot-leg failure — the stream delivers the error and closes',
      () async {
        final fake = FakeUsbBackend(enumerationDenied: true);
        debugBackend = fake;
        final errors = <Object>[];
        final done = Completer<void>();
        final sub = watchDevices(includeExisting: true).listen(
          (_) {},
          onError: (Object e) => errors.add(e),
          onDone: done.complete,
        );
        await done.future;
        await sub.cancel();
        expect(errors.single, isA<UsbPermissionDeniedException>());
        expect(
          fake.watcherCount,
          0,
          reason:
              'closing the stream releases the registration (no half-merged state)',
        );
        // Note: with the default (asyncSnapshotLeg off) the snapshot is a
        // synchronous primitive — the failure happens inside listen's
        // synchronous section and no window event can be injected; the
        // delivery-order criterion is carried by the knob-on case below.
        // This case pins the knob-off contract (stream closes, resources
        // released).
      },
    );

    test('scenario 4 (asyncSnapshotLeg on): snapshot-leg failure — window events deliver first,'
        ' then the stream closes with the error (delivery order)', () async {
      final fake = FakeUsbBackend(enumerationDenied: true)
        ..asyncSnapshotLeg = true;
      debugBackend = fake;
      final fresh = demoAnchor(nativeKey: 7);
      final log =
          <
            String
          >[]; // delivery order: window event first, erroring close second
      final connected = <UsbDeviceConnected>[];
      final errors = <Object>[];
      final done = Completer<void>();
      final sub = watchDevices(includeExisting: true).listen(
        (e) {
          log.add('event');
          if (e is UsbDeviceConnected) connected.add(e);
        },
        onError: (Object e) {
          log.add('error');
          errors.add(e);
        },
        onDone: done.complete,
      );
      // Window injection: arrives within the event-loop turn the snapshot
      // yields — it enters the window buffer first (the delayed Timer is
      // created after listen's synchronous section, so this injection's
      // delivery Timer expires first).
      fake.plug(fresh);
      await done.future;
      await sub.cancel();

      expect(
        log,
        ['event', 'error'],
        reason:
            'verbatim criterion: buffered window events deliver first,'
            ' then the stream closes with the error (real hotplug events do not evaporate with the stream)',
      );
      expect(connected, hasLength(1));
      expect(
        connected.single.device.id.portChain,
        fresh.info.id.portChain,
        reason:
            'what is delivered is the real window event (view = event leg, not snapshot synthesis;'
            ' public id view = portChain)',
      );
      expect(errors.single, isA<UsbPermissionDeniedException>());
      expect(
        fake.watcherCount,
        0,
        reason:
            'closing the stream releases the registration (no half-merged state)',
      );
    });
  });

  group('disconnect ordering guarantee', () {
    test(
      'core-side batch settlement: finalizeDisconnectedHandles synthesizes settlement of in-flight transfers',
      () async {
        final fake = FakeUsbBackend(devices: [_bulkDevice()]);
        debugBackend = fake;
        final a = fake.devices.single;
        final device = (await listDevices()).single;
        final handle = await device.open();
        final iface = await handle.claimInterface(0);
        final inEp = iface.endpoint(0x81) as UsbInEndpoint;
        final pending = inEp.submit(
          512,
        ); // no script step: stays pending (512 = mps-aligned)

        // Hits the core-side synthetic settlement directly (the first step
        // the hotplug core takes on BackendDeviceLeft — the fallback when a
        // real platform's terminated completions lag behind NoDevice).
        finalizeDisconnectedHandles(a.info.id);
        await expectLater(
          pending,
          throwsA(isA<UsbTransferDisconnectedException>()),
        );
        await handle.close();
      },
    );

    test(
      'full chain (unplug): handle in-flight settlement + event delivery, the ordering holds',
      () async {
        final fake = FakeUsbBackend(devices: [_bulkDevice()]);
        debugBackend = fake;
        final a = fake.devices.single;
        final device = (await listDevices()).single;
        final handle = await device.open();
        final iface = await handle.claimInterface(0);
        final inEp = iface.endpoint(0x81) as UsbInEndpoint;
        final pending = inEp.submit(512);
        // Settlement probe: the completion microtask runs before the event
        // (a Timer macrotask) — reading true inside the event handler means
        // "settled first" holds. onError swallows to avoid unhandled
        // errors.
        var settled = false;
        pending.then<void>(
          (_) {},
          onError: (_) {
            settled = true;
          },
        );
        var settledAtEvent = false;
        final events = <UsbHotplugEvent>[];
        final sub = watchDevices().listen((e) {
          if (e is UsbDeviceDisconnected) settledAtEvent = settled;
          events.add(e);
        });

        fake.unplug(a);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
        expect(
          settledAtEvent,
          true,
          reason:
              'in-flight futures must have settled before the event handler runs',
        );
        await expectLater(
          pending,
          throwsA(isA<UsbTransferDisconnectedException>()),
        );
      },
    );

    test(
      'core-side settlement wiring, discriminating face (test-review batch): with backend-side batch settlement turned off,'
      ' in-flight transfers still settle before the event',
      () async {
        // fake.unplug's backendSideFinalize=false knob hands settlement
        // responsibility over — finalizeDisconnectedHandles inside the
        // hotplug_core event handler (the core-side last line of defense)
        // becomes the sole settlement source. The fake's double settlement
        // used to mask this wiring.
        final fake = FakeUsbBackend(devices: [_bulkDevice()]);
        debugBackend = fake;
        final a = fake.devices.single;
        final device = (await listDevices()).single;
        final handle = await device.open();
        final iface = await handle.claimInterface(0);
        final inEp = iface.endpoint(0x81) as UsbInEndpoint;
        final pending = inEp.submit(512);
        var settled = false;
        pending.then<void>(
          (_) {},
          onError: (_) {
            settled = true;
          },
        );
        var settledAtEvent = false;
        final sub = watchDevices().listen((e) {
          if (e is UsbDeviceDisconnected) settledAtEvent = settled;
        });

        fake.unplug(a, backendSideFinalize: false);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(
          settledAtEvent,
          true,
          reason:
              'with core-side finalize as the sole settlement source, settle-before-event still holds',
        );
        await expectLater(
          pending,
          throwsA(isA<UsbTransferDisconnectedException>()),
        );
      },
    );

    test('settlement carrier for device-level in-flight (held control) = the two backend signal sources (extended'
        ' design boundary, test-review batch)', () async {
      // Design boundary note: the core's finalizeDisconnectedHandles only
      // covers the transfer registry; device-level in-flight work (here a
      // controlTransferIn held by holdControlTransfers) is settled by
      // backend signals (a real platform = kernel completion codes; the
      // fake's default unplug _settleControls models them). This test
      // pins the default shape: the backend signal lands before the event
      // with the device-level UsbDisconnectedException type.
      final held = _heldBulkDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final a = fake.devices.single;
      final device = (await listDevices()).single;
      final handle = await device.open();

      final ctrl = handle.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 0,
        ),
        2,
        timeout: null,
      );
      var settled = false;
      ctrl.then<void>(
        (_) {
          settled = true;
        },
        onError: (_) {
          settled = true;
        },
      );
      var settledAtEvent = false;
      final sub = watchDevices().listen((e) {
        if (e is UsbDeviceDisconnected) settledAtEvent = settled;
      });

      fake.unplug(
        a,
      ); // default knob: backend-side _settleControls models the kernel completion
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(
        settledAtEvent,
        true,
        reason:
            'backend signal model: device-level in-flight settles before the event',
      );
      await expectLater(
        ctrl,
        throwsA(
          isA<UsbDisconnectedException>().having(
            (e) => e,
            'device-level type (not the transfer family)',
            isNot(isA<UsbTransferDisconnectedException>()),
          ),
        ),
      );
    });

    test('core delivers: with backend-side settlement turned off, device-level in-flight still settles'
        ' first — the core ledger is the fallback settlement source', () async {
      // The handle layer's device-level operation ledger synthesizes
      // UsbDisconnectedException during disconnect batch settlement
      // (first settlement wins, late real callbacks discarded) — the
      // previous test pins the backend-signal carrier with the knob on
      // default; this test turns the knob off so the core ledger is the
      // sole settlement source.
      final held = _heldBulkDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final a = fake.devices.single;
      final device = (await listDevices()).single;
      final handle = await device.open();

      // Two device-level in-flight legs: IN + OUT control transfers (the
      // hold gate applies to them; the getDescriptor family reads
      // directly in the fake and is not gated — the open chain depends
      // on it).
      final req = UsbControlRequest(
        type: UsbRequestType.standard,
        recipient: UsbRecipient.device,
        request: 0,
      );
      final ctrl = handle.controlTransferIn(req, 2, timeout: null);
      final ctrlOut = handle.controlTransferOut(req, timeout: null);
      var ctrlSettled = false;
      var outSettled = false;
      ctrl.then<void>((_) {}, onError: (_) => ctrlSettled = true);
      ctrlOut.then<void>((_) {}, onError: (_) => outSettled = true);
      var ctrlAtEvent = false;
      var outAtEvent = false;
      final sub = watchDevices().listen((e) {
        if (e is UsbDeviceDisconnected) {
          ctrlAtEvent = ctrlSettled;
          outAtEvent = outSettled;
        }
      });

      fake.unplug(
        a,
        backendSideFinalize: false,
      ); // backend-side settlement yields
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(
        ctrlAtEvent,
        true,
        reason:
            'core ledger: control transfers settle before the event (safe-cleanup promise)',
      );
      expect(
        outAtEvent,
        true,
        reason:
            'both-direction control transfers get the same settle-first treatment (the ledger registers per operation)',
      );
      await expectLater(
        ctrl,
        throwsA(
          isA<UsbDisconnectedException>().having(
            (e) => e,
            'device-level type (not the transfer family)',
            isNot(isA<UsbTransferDisconnectedException>()),
          ),
        ),
      );
      await expectLater(ctrlOut, throwsA(isA<UsbDisconnectedException>()));
    });
  });
}

// ---------------------------------------------------------------------------
// Test-local backends (injection surfaces for the two registration-failure
// channels)
// ---------------------------------------------------------------------------

/// The watchDevices primitive throws synchronously (the Linux netlink
/// socket-creation failure shape).
class _WatchFailsBackend implements UsbBackend {
  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) => throw const UsbUnknownException('test: registration fails');

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unexpected: ${invocation.memberName}');
}

/// watchDevices returns a handle normally, then asynchronously delivers
/// BackendWatchFailed (the macOS shape where registration fails after the
/// pump is ready).
class _WatchFailsLateBackend implements UsbBackend {
  final FakeUsbBackend inner = FakeUsbBackend();

  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) {
    final reg = _RawReg();
    Timer.run(
      () => onEvent(
        BackendWatchFailed(StateError('test: late registration failure')),
      ),
    );
    return reg;
  }

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unexpected: ${invocation.memberName}');
}

class _RawReg implements BackendWatchHandle {
  @override
  void stop() {}
}
