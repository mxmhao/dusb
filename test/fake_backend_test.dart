// Fake backend self-test: behavioral regression at the contract layer
// (lib/src/backend.dart).
//
// This file covers the fake's own readiness; semantic regressions of the
// library core (registry, FIFO reorder, exclusivity, stream/sink teardown)
// live in their own suites.
//
// Timing assertion convention: a completion callback must never arrive in
// submit's synchronous section; equal-delay deliveries arrive in script
// order (FIFO); errors surface from the completion side. Waits use
// Completers precisely — no sleeps.
import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:dusb/src/transfer.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

/// Shared helper: IN submission + completion-order recording (for the
/// FIFO / out-of-order / delay cases).
void submitTracked(FakeInterfaceHandle iface, List<int> order, int id) {
  iface.submitIn(
    transferId: id,
    endpointAddress: 0x81,
    endpointType: UsbEndpointType.bulk,
    buffer: calloc<Uint8>(64),
    length: 64,
    onCompleted: (c) => order.add(c.transferId),
  );
}

/// Shared helper: IN submission + a completion Completer (for
/// teardown-shape cases).
Completer<BackendTransferCompletion> submitInto(
  FakeInterfaceHandle iface,
  int id, {
  int length = 64,
}) {
  final got = Completer<BackendTransferCompletion>();
  iface.submitIn(
    transferId: id,
    endpointAddress: 0x81,
    endpointType: UsbEndpointType.bulk,
    buffer: calloc<Uint8>(length),
    length: length,
    onCompleted: got.complete,
  );
  return got;
}

void main() {
  group('script DSL: delivery timing', () {
    late FakeUsbBackend fake;
    late FakeInterfaceHandle iface;

    setUp(() async {
      fake = FakeUsbBackend(devices: [demoAnchor()]);
      final handle = await fake.openDevice(fake.devices.single.info.id);
      iface = await handle.claimInterface(0) as FakeInterfaceHandle;
    });

    tearDown(() {
      // Leftover script steps mean an orchestration error (the target was
      // never submitted or a cancel swallowed the step) — surfaced here.
      fake.checkDrained();
    });

    Pointer<Uint8> alloc(int n) => calloc<Uint8>(n);

    test(
      'completions arrive asynchronously: no delivery inside the submit synchronous section, arrival after an event-loop turn',
      () async {
        final buf = alloc(64);
        final got = Completer<BackendTransferCompletion>();
        iface.submitIn(
          transferId: 1,
          endpointAddress: 0x81,
          endpointType: UsbEndpointType.bulk,
          buffer: buf,
          length: 64,
          onCompleted: got.complete,
        );
        // Synchronous section: nothing delivered yet (contract: the backend
        // must not call back inside submit).
        expect(got.isCompleted, isFalse);
        fake.script([
          complete(1, data: [0xaa, 0xbb]),
        ]);
        final done = await got.future;
        expect(done, isA<BackendTransferSucceeded>());
        done as BackendTransferSucceeded;
        expect(done.actualLength, 2);
        expect(buf.asTypedList(64).take(2), [0xaa, 0xbb]);
      },
    );

    test(
      'FIFO: equal delays deliver in script order (= submission order)',
      () async {
        final order = <int>[];
        submitTracked(iface, order, 1);
        submitTracked(iface, order, 2);
        submitTracked(iface, order, 3);
        fake.script([complete(1), complete(2), complete(3)]);
        await fake.idle();
        expect(order, [1, 2, 3]);
      },
    );

    test(
      'out-of-order completions: script order differs from submission order, delivered in script order (injection face for the FIFO reorder regression)',
      () async {
        final order = <int>[];
        submitTracked(iface, order, 1);
        submitTracked(iface, order, 2);
        submitTracked(iface, order, 3);
        fake.script([complete(3), complete(1), complete(2)]);
        await fake.idle();
        expect(order, [3, 1, 2]);
      },
    );

    test(
      'per-step delays: delays decide the order, independent of script order',
      () async {
        final order = <int>[];
        submitTracked(iface, order, 1);
        submitTracked(iface, order, 2);
        fake.script([
          complete(1, delay: const Duration(milliseconds: 40)),
          complete(2, delay: const Duration(milliseconds: 1)),
        ]);
        await fake.idle();
        expect(order, [2, 1]);
      },
    );

    test(
      'failWith: error category and platform code come out on the completion side',
      () async {
        final got = Completer<BackendTransferCompletion>();
        iface.submitIn(
          transferId: 7,
          endpointAddress: 0x81,
          endpointType: UsbEndpointType.bulk,
          buffer: alloc(64),
          length: 64,
          onCompleted: got.complete,
        );
        fake.script([
          failWith(7, BackendTransferError.stall, platformCode: 0x20),
        ]);
        final done = await got.future;
        expect(done, isA<BackendTransferFailed>());
        done as BackendTransferFailed;
        expect(done.error, BackendTransferError.stall);
        expect(done.platformCode, 0x20);
      },
    );

    test(
      'partialData: a failing step writes partial bytes and carries partialLength (script step semantics)',
      () async {
        final buf = alloc(64);
        final got = Completer<BackendTransferCompletion>();
        iface.submitIn(
          transferId: 9,
          endpointAddress: 0x81,
          endpointType: UsbEndpointType.bulk,
          buffer: buf,
          length: 64,
          onCompleted: got.complete,
        );
        fake.script([
          failWith(
            9,
            BackendTransferError.disconnected,
            partialData: [1, 2, 3, 4, 5],
          ),
        ]);
        final done = await got.future;
        done as BackendTransferFailed;
        expect(done.partialLength, 5);
        expect(buf.asTypedList(64).take(5), [1, 2, 3, 4, 5]);
      },
    );

    test(
      'submission failure path: ENOMEM settles asynchronously as other, submit does not throw synchronously',
      () async {
        final got = Completer<BackendTransferCompletion>();
        expect(() {
          iface.submitIn(
            transferId: 11,
            endpointAddress: 0x81,
            endpointType: UsbEndpointType.bulk,
            buffer: calloc<Uint8>(64),
            length: 64,
            onCompleted: got.complete,
          );
        }, returnsNormally);
        fake.script([failWith(11, BackendTransferError.other)]);
        final done = await got.future;
        expect(
          (done as BackendTransferFailed).error,
          BackendTransferError.other,
        );
      },
    );

    test(
      'OUT transfers: actualLength is scriptable; length = 0 is a ZLP that settles normally',
      () async {
        final out = Completer<BackendTransferCompletion>();
        iface.submitOut(
          transferId: 21,
          endpointAddress: 0x02,
          endpointType: UsbEndpointType.bulk,
          buffer: calloc<Uint8>(4),
          length: 4,
          onCompleted: out.complete,
        );
        final zlp = Completer<BackendTransferCompletion>();
        iface.submitOut(
          transferId: 22,
          endpointAddress: 0x02,
          endpointType: UsbEndpointType.bulk,
          buffer: calloc<Uint8>(0),
          length: 0,
          onCompleted: zlp.complete,
        );
        fake.script([complete(21, actualLength: 4), complete(22)]);
        final outDone = await out.future as BackendTransferSucceeded;
        final zlpDone = await zlp.future as BackendTransferSucceeded;
        expect(outDone.actualLength, 4);
        expect(zlpDone.actualLength, 0);
      },
    );

    test('short read: actualLength = byte count < requested length', () async {
      final got = Completer<BackendTransferCompletion>();
      iface.submitIn(
        transferId: 31,
        endpointAddress: 0x81,
        endpointType: UsbEndpointType.bulk,
        buffer: calloc<Uint8>(64),
        length: 64,
        onCompleted: got.complete,
      );
      fake.script([
        complete(31, data: [9, 9, 9]),
      ]);
      expect((await got.future as BackendTransferSucceeded).actualLength, 3);
    });

    test(
      'checkDrained: reports a scripting error when script steps were not consumed by submissions',
      () {
        fake.script([complete(999)]);
        expect(fake.checkDrained, throwsStateError);
        fake.cancelScript(); // clears the queue so tearDown can pass
      },
    );

    test(
      'autoComplete: submissions with no script step pointing at them succeed automatically',
      () async {
        final auto = FakeUsbBackend(
          devices: [demoAnchor()],
          autoComplete: true,
          autoCompleteData: (n) => Uint8List.fromList(List.filled(n, 0x7e)),
        );
        final iface2 =
            await (await auto.openDevice(
                  auto.devices.single.info.id,
                )).claimInterface(0)
                as FakeInterfaceHandle;
        final buf = calloc<Uint8>(16);
        final got = Completer<BackendTransferCompletion>();
        iface2.submitIn(
          transferId: 1,
          endpointAddress: 0x81,
          endpointType: UsbEndpointType.bulk,
          buffer: buf,
          length: 16,
          onCompleted: got.complete,
        );
        expect(
          got.isCompleted,
          isFalse,
          reason: 'autoComplete must not deliver synchronously either',
        );
        final done = await got.future as BackendTransferSucceeded;
        expect(done.actualLength, 16);
        expect(buf.asTypedList(16), List.filled(16, 0x7e));
      },
    );
  });

  group('enumeration and hotplug injection', () {
    test(
      'listDevices snapshot changes with plug/unplug; the permission-denied path throws PermissionDenied',
      () async {
        final fake = FakeUsbBackend();
        expect(await fake.listDevices(), isEmpty);
        final a = demoAnchor();
        fake.plug(a);
        expect((await fake.listDevices()).single.vendorId, 0x0951);
        fake.unplug(a);
        expect(await fake.listDevices(), isEmpty);

        final denied = FakeUsbBackend(enumerationDenied: true);
        expect(
          denied.listDevices,
          throwsA(isA<UsbPermissionDeniedException>()),
        );
      },
    );

    test('watch: raw plug/unplug events arrive asynchronously', () async {
      final fake = FakeUsbBackend();
      final events = <BackendHotplugEvent>[];
      fake.watchDevices(onEvent: events.add);
      final a = demoAnchor();
      fake.plug(a);
      expect(
        events,
        isEmpty,
        reason:
            'events must be delivered asynchronously (the contract timing invariant)',
      );
      fake.unplug(a);
      await fake.idle();
      expect(events, hasLength(2));
      expect(events[0], isA<BackendDeviceArrived>());
      expect(events[1], isA<BackendDeviceLeft>());
      expect((events[0] as BackendDeviceArrived).info.vendorId, 0x0951);
      expect(
        (events[1] as BackendDeviceLeft).id,
        a.info.id,
        reason: 'leave events carry only the id',
      );
    });

    test(
      'events arriving after stop() are dropped; stop affects only its own registration '
      '(the original title second half "in-flight events before deregistration still arrive" contradicted what was tested — the plug fires '
      'after stop, so the event was never in flight)',
      () async {
        final fake = FakeUsbBackend();
        final events = <BackendHotplugEvent>[];
        final h = fake.watchDevices(onEvent: events.add);
        fake.plug(demoAnchor());
        h.stop();
        await fake.idle();
        expect(
          events,
          isEmpty,
          reason: 'events arriving after cancel are dropped (contract)',
        );

        final events2 = <BackendHotplugEvent>[];
        fake.watchDevices(onEvent: events2.add);
        fake.plug(demoAnchor());
        await fake.idle();
        expect(
          events2,
          hasLength(1),
          reason: 'stop affects only its own registration',
        );
      },
    );

    test(
      'same-state events are not filtered: two consecutive arrivals each emit their own Arrived (normalization belongs to the core)',
      () async {
        final fake = FakeUsbBackend();
        final events = <BackendHotplugEvent>[];
        fake.watchDevices(onEvent: events.add);
        fake.plug(demoAnchor());
        fake.plug(demoAnchor());
        await fake.idle();
        expect(events.whereType<BackendDeviceArrived>(), hasLength(2));
      },
    );

    test(
      'invalidateWatch: the ENOBUFS reset signal is delivered, later events deliver as usual',
      () async {
        final fake = FakeUsbBackend();
        final events = <BackendHotplugEvent>[];
        fake.watchDevices(onEvent: events.add);
        fake.invalidateWatch();
        fake.plug(demoAnchor());
        await fake.idle();
        expect(events[0], isA<BackendWatchInvalidated>());
        expect(events[1], isA<BackendDeviceArrived>());
      },
    );

    test('after unplug, open / getDescriptorFor fall back to Disconnected', () {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      final a = fake.devices.single;
      fake.unplug(a);
      expect(
        fake.openDevice(a.info.id),
        throwsA(isA<UsbDisconnectedException>()),
      );
      expect(
        () => fake.getDescriptorFor(
          a.info.id,
          descriptorType: 1,
          descriptorIndex: 0,
        ),
        throwsA(isA<UsbDisconnectedException>()),
      );
    });
  });

  group('handle chain and teardown', () {
    late FakeUsbBackend fake;
    late FakeDevice device;
    late FakeDeviceHandle handle;

    setUp(() async {
      device = FakeDevice(info: demoAnchor().info);
      fake = FakeUsbBackend(devices: [device]);
      handle = await fake.openDevice(device.info.id) as FakeDeviceHandle;
    });

    tearDown(() => fake.checkDrained());

    test('open permission denial (open side)', () {
      final deniedDevice = FakeDevice(
        info: demoAnchor(nativeKey: 6).info,
        openDenied: true,
      );
      fake.plug(deniedDevice);
      expect(
        fake.openDevice(deniedDevice.info.id),
        throwsA(isA<UsbPermissionDeniedException>()),
      );
    });

    test('claim error paths: busy / nonexistent interface', () async {
      final busy = FakeDevice(
        info: demoAnchor(nativeKey: 7).info,
        interfaces: {0: FakeInterfaceSpec(claim: FakeClaimBehavior.busy)},
      );
      fake.plug(busy);
      final h = await fake.openDevice(busy.info.id);
      expect(h.claimInterface(0), throwsA(isA<UsbBusyException>()));
      expect(h.claimInterface(5), throwsA(isA<UsbNotFoundException>()));
    });

    test(
      'claim error path: wrong Windows driver (not triggered by the CLI, the only regression landing point)',
      () async {
        final winLike = FakeDevice(
          info: demoAnchor(nativeKey: 8).info,
          interfaces: {
            0: FakeInterfaceSpec(
              claim: FakeClaimBehavior.incompatibleDriver,
              incompatibleDriverName: 'USBSTOR',
              incompatibleHints: const [UsbDriverRemediation.useZadig],
            ),
          },
        );
        fake.plug(winLike);
        final h = await fake.openDevice(winLike.info.id);
        Object? caught;
        try {
          await h.claimInterface(0);
        } on UsbIncompatibleDriverException catch (e) {
          caught = e;
        }
        expect(caught, isA<UsbIncompatibleDriverException>());
        final e = caught as UsbIncompatibleDriverException;
        expect(e.driverName, 'USBSTOR');
        expect(e.hints, [UsbDriverRemediation.useZadig]);
        // Distinct type: not an Unsupported subclass — programs discriminate
        // via fields, never by parsing message text.
        expect(e, isNot(isA<UsbUnsupportedException>()));
        expect(e.message, contains('windows-drivers'));
      },
    );

    test(
      'claim error path: driver query failure (branch 2 — driverName=null with constant hints)',
      () async {
        final winLike = FakeDevice(
          info: demoAnchor(nativeKey: 12).info,
          interfaces: {
            0: FakeInterfaceSpec(claim: FakeClaimBehavior.incompatibleDriver),
          },
        );
        fake.plug(winLike);
        final h = await fake.openDevice(winLike.info.id);
        Object? caught;
        try {
          await h.claimInterface(0);
        } on UsbIncompatibleDriverException catch (e) {
          caught = e;
        }
        final e = caught as UsbIncompatibleDriverException;
        // Delegated to the constructors: query failure gives driverName=null,
        // a constant [useVendorInf, useZadig] hint order, and a message that
        // steers toward retrying first.
        expect(e.driverName, isNull);
        expect(e.hints, [
          UsbDriverRemediation.useVendorInf,
          UsbDriverRemediation.useZadig,
        ]);
        expect(e.message, contains('retry before any repair action'));
        // No destructive warning here (branch 2 has no rebinding
        // recommendation context).
        expect(e.message, isNot(contains('Rebinding')));
      },
    );

    test(
      'disconnect batch settlement: in-flight disconnected, new submits classified on the submission side',
      () async {
        final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
        final inFlight = submitInto(iface, 1);
        fake.unplug(device);
        final done1 = await inFlight.future as BackendTransferFailed;
        expect(done1.error, BackendTransferError.disconnected);

        final after = submitInto(iface, 2);
        expect(
          (await after.future as BackendTransferFailed).error,
          BackendTransferError.disconnected,
          reason:
              'a new submit after disconnect must not throw synchronously; it settles as Disconnected on the completion side',
        );
      },
    );

    test(
      'disconnect teardown of an in-flight control transfer: device-level Disconnected future error',
      () async {
        final heldDevice = FakeDevice(
          info: demoAnchor(nativeKey: 9).info,
          holdControlTransfers: true,
        );
        fake.plug(heldDevice);
        final h = await fake.openDevice(heldDevice.info.id);
        final ctrl = h.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0,
          ),
          2,
        );
        fake.unplug(heldDevice);
        await expectLater(ctrl, throwsA(isA<UsbDisconnectedException>()));
      },
    );

    test(
      'cancelEndpoint snapshot semantics: cancels the in-flight set, later new submissions work as usual',
      () async {
        final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
        final a = submitInto(iface, 1);
        final b = submitInto(iface, 2);
        iface.cancelEndpoint(0x81);
        final doneA = await a.future as BackendTransferFailed;
        final doneB = await b.future as BackendTransferFailed;
        expect(doneA.error, BackendTransferError.cancelled);
        expect(doneB.error, BackendTransferError.cancelled);

        final fresh = submitInto(iface, 3);
        fake.script([
          complete(3, data: [1]),
        ]);
        expect(
          (await fresh.future as BackendTransferSucceeded).actualLength,
          1,
          reason:
              'snapshot semantics: the cancel does not chase later new submissions',
        );
      },
    );

    test(
      'cancelTransfer cancels a single transfer; untargeted ones are unaffected',
      () async {
        final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
        final a = submitInto(iface, 1);
        final b = submitInto(iface, 2);
        iface.cancelTransfer(1);
        fake.script([
          complete(2, data: [5, 6]),
        ]);
        expect(
          (await a.future as BackendTransferFailed).error,
          BackendTransferError.cancelled,
        );
        expect((await b.future as BackendTransferSucceeded).actualLength, 2);
      },
    );

    test(
      'cancel vs script-step race: a cancel established first is not rewritten by later script steps',
      () async {
        final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
        fake.script([
          complete(1, data: [9]),
        ]); // scheduled, but its delivery time has not arrived yet
        final a = submitInto(iface, 1);
        iface.cancelEndpoint(0x81); // lands before the delivery
        expect(
          (await a.future as BackendTransferFailed).error,
          BackendTransferError.cancelled,
        );
      },
    );

    test(
      'reset teardown: in-flight invalidated, control transfer TransferInvalidated, '
      'new submit invalidated, device-level HandleInvalidated — type separation',
      () async {
        final heldDevice = FakeDevice(
          info: demoAnchor(nativeKey: 9).info,
          holdControlTransfers: true,
        );
        fake.plug(heldDevice);
        final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
        final iface = await h.claimInterface(0) as FakeInterfaceHandle;
        final inFlight = submitInto(iface, 1);
        final ctrl = h.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.vendor,
            recipient: UsbRecipient.device,
            request: 0x55,
          ),
        );
        final resetting = h.reset();
        // ctrl errors via completeError within reset()'s synchronous
        // section — the listener must be attached before the first await.
        final ctrlExpect = expectLater(
          ctrl,
          throwsA(isA<UsbTransferInvalidatedException>()),
        );
        final done = await inFlight.future as BackendTransferFailed;
        expect(done.error, BackendTransferError.invalidated);
        expect(
          done.error,
          isNot(BackendTransferError.disconnected),
          reason:
              'isomorphic to disconnect with type separation — at the category level it must not surface as Disconnected',
        );
        await ctrlExpect;
        await resetting;
        // After reset takes effect: the teardown shape of new submissions
        // and device-level operations.
        final after = submitInto(iface, 2);
        expect(
          (await after.future as BackendTransferFailed).error,
          BackendTransferError.invalidated,
        );
        await expectLater(
          h.controlTransferIn(
            UsbControlRequest(
              type: UsbRequestType.standard,
              recipient: UsbRecipient.device,
              request: 0,
            ),
            2,
          ),
          throwsA(isA<UsbHandleInvalidatedException>()),
        );
      },
    );

    test(
      'setConfiguration precondition violation: already claimed → Busy',
      () async {
        await handle.claimInterface(0);
        await expectLater(
          handle.setConfiguration(1),
          throwsA(isA<UsbBusyException>()),
        );
      },
    );

    test(
      'setConfiguration effective teardown: in-flight control transfer TransferInvalidated, '
      'then device-level HandleInvalidated',
      () async {
        final heldDevice = FakeDevice(
          info: demoAnchor(nativeKey: 9).info,
          holdControlTransfers: true,
        );
        fake.plug(heldDevice);
        final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
        final iface = await h.claimInterface(0) as FakeInterfaceHandle;
        iface
            .release(); // precondition: not held (claim -> Busy is the previous case)
        // Note: bulk in-flight + setConfiguration is unreachable through the
        // Busy precondition (a claim must exist, and release reaps in-flight
        // transfers as Cancelled first), so this case asserts only the
        // reachable surface.
        final ctrl = h.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 6,
          ),
          8,
        );
        final reconfiguring = h.setConfiguration(1);
        final ctrlExpect = expectLater(
          ctrl,
          throwsA(isA<UsbTransferInvalidatedException>()),
        );
        await ctrlExpect;
        await reconfiguring;
        await expectLater(
          h.getDescriptor(descriptorType: 1, descriptorIndex: 0),
          throwsA(isA<UsbHandleInvalidatedException>()),
        );
      },
    );

    test(
      'close teardown: in-flight Cancelled, in-flight control transfer Cancelled',
      () async {
        final heldDevice = FakeDevice(
          info: demoAnchor(nativeKey: 9).info,
          holdControlTransfers: true,
        );
        fake.plug(heldDevice);
        final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
        final iface = await h.claimInterface(0) as FakeInterfaceHandle;
        final inFlight = submitInto(iface, 1);
        final ctrl = h.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0,
          ),
          2,
        );
        h.cancelPendingControlTransfers(); // step 1 of the core's close orchestration
        final ctrlExpect = expectLater(
          ctrl,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        h.dispose(); // step 3
        expect(
          (await inFlight.future as BackendTransferFailed).error,
          BackendTransferError.cancelled,
        );
        await ctrlExpect;
      },
    );

    test(
      'release defensive close-out: leftover submissions after release settle as Cancelled',
      () async {
        final iface = await handle.claimInterface(0) as FakeInterfaceHandle;
        final inFlight = submitInto(iface, 1);
        iface.release();
        expect(
          (await inFlight.future as BackendTransferFailed).error,
          BackendTransferError.cancelled,
        );
      },
    );

    test(
      'release targeted-cancel of interface-originated in-flight control — other interfaces / device-level are not collateral',
      () async {
        // Dual-interface held device: the contract-layer counterpart of
        // origin bookkeeping — release cancels only that interface's
        // in-flight control transfers; the fake models the canonical shape.
        final heldDevice = FakeDevice(
          info: demoAnchor(nativeKey: 11).info,
          interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
          holdControlTransfers: true,
        );
        fake.plug(heldDevice);
        final h = await fake.openDevice(heldDevice.info.id) as FakeDeviceHandle;
        final ifaceA = await h.claimInterface(0) as FakeInterfaceHandle;
        final ifaceB = await h.claimInterface(1) as FakeInterfaceHandle;

        final req = UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 0,
        );
        final ctrlA = ifaceA.controlTransferIn(req, 2);
        final ctrlB = ifaceB.controlTransferIn(req, 2);
        final ctrlDev = h.controlTransferIn(req, 2);
        final aExpect = expectLater(
          ctrlA,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        // Cross-fire probes (flags attached first — they flip if wrongly
        // reaped, so both outcomes are distinguishable).
        var bSettled = false;
        var devSettled = false;
        unawaited(ctrlB.then((_) {}, onError: (_) => bSettled = true));
        unawaited(ctrlDev.then((_) {}, onError: (_) => devSettled = true));

        ifaceA.release(); // reaps only A-originated transfers
        await aExpect;
        await pumpEventQueue();
        expect(
          bSettled,
          isFalse,
          reason: 'in-flight control from another interface is not collateral',
        );
        expect(
          devSettled,
          isFalse,
          reason: 'device-level in-flight control is not collateral',
        );

        // Close teardown (cancelPendingControlTransfers, full sweep)
        // settles the remainder.
        h.cancelPendingControlTransfers();
        await expectLater(ctrlB, throwsA(isA<UsbTransferCancelledException>()));
        await expectLater(
          ctrlDev,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        h.dispose();
      },
    );
  });

  group('descriptors and the string three-state', () {
    test(
      'getDescriptorFor: hit yields bytes, missing STALLs, strings encoded per the table',
      () async {
        final deviceDesc = Uint8List.fromList([
          0x12,
          0x01,
          0x00,
          0x02,
          0x00,
          0x00,
          0x00,
          0x40,
          0x34,
          0x12,
          0x78,
          0x56,
          0x00,
          0x01,
          0x01,
          0x02,
          0x03,
          0x01,
        ]);
        final device = FakeDevice(
          info: demoAnchor().info,
          descriptors: {(1, 0): deviceDesc},
          strings: const {1: 'Kingston'},
        );
        final fake = FakeUsbBackend(devices: [device]);
        final got = await fake.getDescriptorFor(
          device.info.id,
          descriptorType: 1,
          descriptorIndex: 0,
        );
        expect(got, deviceDesc);

        await expectLater(
          fake.getDescriptorFor(
            device.info.id,
            descriptorType: 2,
            descriptorIndex: 0,
          ),
          throwsA(isA<UsbControlStallException>()),
          reason:
              'a missing descriptor settles as STALL (read-failure state; control subtype)',
        );

        final str = await fake.getDescriptorFor(
          device.info.id,
          descriptorType: 3,
          descriptorIndex: 1,
        );
        final units = 'Kingston'.length;
        expect(str.length, 2 + units * 2);
        expect(str[0], 2 + units * 2);
        expect(str[1], 0x03);
        // Decode UTF-16LE back to the original text.
        final decoded = String.fromCharCodes(
          List.generate(units, (i) => str[2 + i * 2] | (str[3 + i * 2] << 8)),
        );
        expect(decoded, 'Kingston');

        final langid = await fake.getDescriptorFor(
          device.info.id,
          descriptorType: 3,
          descriptorIndex: 0,
        );
        expect(langid, [0x04, 0x03, 0x09, 0x04]);
      },
    );

    test(
      'string three-state, read-failure leg: unprovided index STALLs',
      () async {
        final device = FakeDevice(
          info: demoAnchor().info,
          strings: const {1: 'A'},
        );
        final fake = FakeUsbBackend(devices: [device]);
        expect(
          fake.getDescriptorFor(
            device.info.id,
            descriptorType: 3,
            descriptorIndex: 2,
          ),
          throwsA(isA<UsbControlStallException>()),
        );
      },
    );

    test(
      'control transfer auto-success paths: IN zero-filled, OUT full ACK',
      () async {
        final fake = FakeUsbBackend(devices: [demoAnchor()]);
        final h = await fake.openDevice(fake.devices.single.info.id);
        final inData = await h.controlTransferIn(
          UsbControlRequest(
            type: UsbRequestType.standard,
            recipient: UsbRecipient.device,
            request: 0,
          ),
          4,
        );
        expect(inData, Uint8List(4));
        final acked = await h.controlTransferOut(
          UsbControlRequest(
            type: UsbRequestType.vendor,
            recipient: UsbRecipient.device,
            request: 1,
          ),
          data: Uint8List.fromList([1, 2, 3]),
        );
        expect(acked, 3);
      },
    );
  });

  group(
    'release endpoint-settlement interface-level predicate + released guard (three-platform parity)',
    () {
      late FakeUsbBackend fake;
      late BackendDeviceHandle handle;
      late FakeInterfaceHandle ifaceA;
      late FakeInterfaceHandle ifaceB;

      setUp(() async {
        fake = FakeUsbBackend(
          devices: [
            FakeDevice(
              info: demoAnchor().info,
              interfaces: {0: FakeInterfaceSpec(), 1: FakeInterfaceSpec()},
            ),
          ],
        );
        handle = await fake.openDevice(fake.devices.single.info.id);
        // dispose hoisted into teardown (reverse order, before the group's
        // checkDrained — same ordering as the existing hand-written trailing
        // dispose); test bodies no longer write it by hand.
        addTearDown(handle.dispose);
        ifaceA = await handle.claimInterface(0) as FakeInterfaceHandle;
        ifaceB = await handle.claimInterface(1) as FakeInterfaceHandle;
      });

      tearDown(() => fake.checkDrained());

      test(
        'A release settles only A in-flight endpoint transfers — B on the same handle is not collateral, the script still completes',
        () async {
          final gotA = submitInto(ifaceA, 1);
          final gotB = submitInto(ifaceB, 2);

          ifaceA.release();

          final doneA = await gotA.future;
          expect(
            doneA,
            isA<BackendTransferFailed>(),
            reason: 'A in-flight transfers settle as Cancelled',
          );
          doneA as BackendTransferFailed;
          expect(doneA.error, BackendTransferError.cancelled);

          // Reverse anchor: if the predicate were handle-scoped (the old
          // shape), B's submission would already be resolved — the complete(2)
          // script step would be silently swallowed and B would end Cancelled,
          // turning this assertion red. Matches the real backends'
          // release-scoped endpoint finalization granularity
          // (finalizeIo(identical(owner, this)) on macOS/Linux; the Windows
          // group does not split to zero here).
          fake.script([
            complete(2, data: [0x42]),
          ]);
          final doneB = await gotB.future;
          expect(
            doneB,
            isA<BackendTransferSucceeded>(),
            reason: 'B in-flight transfers are not collateral to A release',
          );
        },
      );

      test(
        'released guard: control transfers throw synchronously (the three-platform _guardReleased spectrum — the public layer is intercepted by the core _guardAlive first; this is backend-seam fool-proofing)',
        () async {
          ifaceA.release();
          expect(
            () => ifaceA.controlTransferIn(
              UsbControlRequest(
                type: UsbRequestType.standard,
                recipient: UsbRecipient.interface,
                request: 0,
              ),
              2,
            ),
            throwsStateError,
          );
          expect(
            () => ifaceA.controlTransferOut(
              UsbControlRequest(
                type: UsbRequestType.vendor,
                recipient: UsbRecipient.interface,
                request: 1,
              ),
            ),
            throwsStateError,
          );
        },
      );

      test(
        'released guard: async members are rejected via the future (queryAltSetting / setAltSetting / clearHalt)',
        () async {
          ifaceA.release();
          await expectLater(ifaceA.queryAltSetting(), throwsStateError);
          await expectLater(ifaceA.setAltSetting(1), throwsStateError);
          await expectLater(ifaceA.clearHalt(0x81), throwsStateError);
        },
      );
    },
  );

  group(
    'knob contract self-tests (fake ownership face of the delivery-machinery knobs)',
    () {
      // Ownership note: the two capability knobs (interruptTimedExclusive,
      // bufferDmaDirect) have their contract surface in their consuming
      // suites (interrupt_exclusive_test, buffer_pool_test's isZeroCopy
      // assertions) and are not repeated here; this group covers the three
      // delivery-mechanics knobs plus the failNextSubmissions family's
      // class parameter.
      late FakeUsbBackend fake;
      late FakeInterfaceHandle iface;

      setUp(() async {
        fake = FakeUsbBackend(devices: [demoAnchor()]);
        final handle = await fake.openDevice(fake.devices.single.info.id);
        iface = await handle.claimInterface(0) as FakeInterfaceHandle;
      });

      test(
        'failNextSubmissions: a failed acceptance stays out of the books, the knob is consumed exactly once (default other)',
        () async {
          fake.failNextSubmissions = 1;
          submitInto(iface, 1); // completion-side delivery needs no consumption

          // submitIn is void (acceptance signal is not on the contract
          // surface) — acceptance failure is asserted via bookkeeping: absent
          // from submissions, and the knob consumed exactly once; the
          // completion-side class is the next test's subject.
          expect(fake.submissions, isEmpty);
          expect(fake.failNextSubmissions, 0);
        },
      );

      test(
        'failNextSubmissionsError = disconnected: submission-side disconnect classification',
        () async {
          fake.failNextSubmissions = 1;
          fake.failNextSubmissionsError = BackendTransferError.disconnected;
          final got = Completer<BackendTransferCompletion>();
          iface.submitIn(
            transferId: 7,
            endpointAddress: 0x81,
            endpointType: UsbEndpointType.bulk,
            buffer: calloc<Uint8>(64),
            length: 64,
            onCompleted: got.complete,
          );
          final c = await got.future;
          expect(
            (c as BackendTransferFailed).error,
            BackendTransferError.disconnected,
            reason:
                'the submission failure delivers per the knob category on the completion side (the classification source behind the public UsbTransferDisconnected'
                'Exception)',
          );
        },
      );

      test(
        'singleCancelDeliveryDelay: the single-transfer cancel completion arrives after a delay (endpoint-level cancels '
        'are not subject to this knob — snapshot semantics take effect immediately)',
        () async {
          fake.singleCancelDeliveryDelay = const Duration(milliseconds: 200);
          final got = submitInto(iface, 1);
          final sw = Stopwatch()..start();
          iface.cancelTransfer(
            1,
          ); // the knob's scope is the single-transfer cancel path (not cancelEndpoint)
          final c = await got.future;
          sw.stop();
          expect(
            (c as BackendTransferFailed).error,
            BackendTransferError.cancelled,
          );
          expect(
            sw.elapsedMilliseconds,
            greaterThanOrEqualTo(150),
            reason:
                'the delay window takes effect (a generous lower bound guards against scheduling jitter)',
          );

          // Contrast half: endpoint-level cancel is delivered immediately
          // (the knob does not apply).
          fake.singleCancelDeliveryDelay = const Duration(milliseconds: 5000);
          final got2 = submitInto(iface, 2);
          final sw2 = Stopwatch()..start();
          iface.cancelEndpoint(0x81);
          final c2 = await got2.future;
          sw2.stop();
          expect(
            (c2 as BackendTransferFailed).error,
            BackendTransferError.cancelled,
          );
          expect(
            sw2.elapsedMilliseconds,
            lessThan(4000),
            reason:
                'endpoint-level cancels are not affected by the knob (otherwise this test would wait 5s)',
          );
        },
      );

      test(
        'endpointCancelPartialData: the cancel carries partial bytes (only written for IN submissions)',
        () async {
          fake.endpointCancelPartialData = [1, 2, 3];
          final got = submitInto(iface, 1);
          iface.cancelEndpoint(0x81);
          final c = await got.future;
          expect(
            c.partialLength,
            3,
            reason: 'the cancel completion carries a partial length',
          );
          expect(
            (c as BackendTransferFailed).error,
            BackendTransferError.cancelled,
          );
        },
      );
    },
  );
}
