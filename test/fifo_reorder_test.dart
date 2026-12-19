// FIFO reorder regression: script-injected out-of-order arrivals must be
// delivered in submission order.
//
// The reorder buffer lives in the core delivery layer (platform-neutral,
// shared by all three backends; Windows is the platform that actually
// needs it). With the fake backend the script order is the delivery
// order: a step order different from the submission order is the
// out-of-order injection. Coverage:
// - out-of-order arrivals delivered in submission order (deliver only
//   when the head arrives, cascading flush, data lands on the right
//   future);
// - death notifications skip the queue (cancelled / timedOut settle
//   immediately — a timed call must not be dragged down by a pending
//   head on the same endpoint);
// - acceptance failures take no FIFO slot (a submission whose acceptance
//   signal is false settles immediately);
// - disconnect / cancelAll bulk settlement x the reorder buffer (already
//   established real completions are never rewritten; every snapshot
//   member settles, nothing hangs).
//
// Fake injection, all through the public API; resetBackend resets
// transfer ids to a deterministic sequence.
import 'dart:async';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (flash-drive vector: interface 0 bulk IN 0x81 + bulk OUT 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Boilerplate: open + claim + endpoint pickup (same as bulk_transfer_test).
Future<
  (FakeUsbBackend, UsbDeviceHandle, UsbInterface, UsbInEndpoint, UsbOutEndpoint)
>
_open(FakeDevice device) async {
  final fake = FakeUsbBackend(devices: [device]);
  debugBackend = fake;
  final handle = await (await listDevices()).single.open();
  final iface = await handle.claimInterface(0);
  return (
    fake,
    handle,
    iface,
    iface.endpoint(0x81) as UsbInEndpoint,
    iface.endpoint(0x02) as UsbOutEndpoint,
  );
}

void main() {
  setUp(resetBackend);
  tearDown(resetBackend);

  group('out-of-order arrivals delivered in submission order', () {
    test(
      'fully reversed arrivals: deliver only when the head arrives, cascading flush',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final order = <int>[];
        final f1 = inEp
            .submit(512)
            .then(
              (r) => order
                ..add(1)
                ..add(r.data[0]),
            );
        final f2 = inEp
            .submit(512)
            .then(
              (r) => order
                ..add(2)
                ..add(r.data[0]),
            );
        final f3 = inEp
            .submit(512)
            .then(
              (r) => order
                ..add(3)
                ..add(r.data[0]),
            );
        // Script order is delivery order: 3 → 2 → 1, fully reversed.
        fake.script([
          complete(3, data: [30]),
          complete(2, data: [20]),
          complete(1, data: [10]),
        ]);
        await Future.wait([f1, f2, f3]);

        // Delivery order = submission order (1, 2, 3), with data landing on the right future.
        expect(order, [1, 10, 2, 20, 3, 30]);
      },
    );

    test(
      'early arrivals wait: successor futures do not settle while the head is pending',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final f1 = inEp.submit(512);
        final f2 = inEp.submit(512);
        fake.script([
          complete(
            2,
            data: [20],
          ), // 2 arrives first — 1 is in flight, holding it back
        ]);
        await fake.idle();
        var f2Settled = false;
        f2.then((_) => f2Settled = true);
        await Future<void>.delayed(Duration.zero);
        expect(
          f2Settled,
          isFalse,
          reason:
              'head 1 unfinished — 2 waits (deliver only when the head arrives)',
        );

        fake.script([
          complete(1, data: [10]), // 1 arrives — cascade delivers 1 and 2
        ]);
        expect((await f1).data, [10]);
        expect((await f2).data, [20]);
      },
    );

    test(
      'partial disorder (2 and 3 arrive first, 1 finishes) + the pending count advances with delivery',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final f1 = inEp.submit(512);
        final f2 = inEp.submit(512);
        final f3 = inEp.submit(512);
        fake.script([
          complete(2, data: [20]),
          complete(3, data: [30]),
        ]);
        await fake.idle();
        expect(
          inEp.pending,
          3,
          reason:
              'completion arrived but undelivered — still in flight (future unsettled)',
        );

        fake.script([
          complete(1, data: [10]),
        ]);
        expect((await f1).data, [10]);
        expect((await f2).data, [20]);
        expect((await f3).data, [30]);
        expect(inEp.pending, 0);
      },
    );

    test(
      'OUT endpoint, same rule: out-of-order ACKs delivered in submission order',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final order = <int>[];
        final f1 = outEp
            .submit(Uint8List.fromList(List.filled(100, 1)))
            .then((n) => order.add(n));
        final f2 = outEp
            .submit(Uint8List.fromList(List.filled(100, 2)))
            .then((n) => order.add(n));
        fake.script([
          complete(2, actualLength: 100),
          complete(1, actualLength: 50),
        ]);
        await Future.wait([f1, f2]);
        expect(order, [50, 100]); // 1's ACK first, 2's after
      },
    );

    test(
      'cross-endpoint independence: a held head on endpoint A does not affect endpoint B delivery (no constraint between endpoints)',
      () async {
        final (fake, _, _, inEp, outEp) = await _open(_bulkDevice());

        final heldIn = inEp.submit(
          512,
        ); // IN head held pending (no script step)
        final out1 = outEp.submit(Uint8List.fromList([1]));
        fake.script([
          complete(2, actualLength: 1), // OUT completes first
        ]);
        expect(
          await out1,
          1,
          reason:
              'no mutual constraint between endpoints — OUT is not held back by IN',
        );

        fake.script([
          complete(1, data: [9]),
        ]);
        expect((await heldIn).data, [9]);
      },
    );

    test(
      'stream data-face disorder: chunks emitted in submission order (pipeline-internal submissions follow the same rule)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <int>[];
        final sub = inEp.stream().listen((data) => chunks.add(data[0]));
        // The first two internal submissions are ids 1 and 2; completing them in reverse still yields chunks in submission order.
        await fake.idle(); // wait for the first two submissions to land
        final ids = fake.submissions.map((s) => s.transferId).toList();
        fake.script([
          complete(ids[1], data: [20]),
          complete(ids[0], data: [10]),
        ]);
        // Event-loop determinism instead of a real sleep: chunk delivery
        // is a microtask chain and needs no wall-clock time.
        await fake.idle();
        await Future<void>.delayed(Duration.zero);
        expect(chunks.take(2), [10, 20]);
        await sub.cancel();
      },
    );
  });

  group(
    'death notifications skip the queue (a synthesized corollary of timeout deadlines × reorder)',
    () {
      test(
        'a timed read is not dragged down by a held head on the same endpoint: the timeout lands on its deadline',
        () async {
          final (fake, _, _, inEp, _) = await _open(_bulkDevice());

          final held = inEp.submit(
            512,
          ); // head held pending (no script step = NAK-style)
          final timed = inEp.read(
            512,
            timeout: const Duration(milliseconds: 30),
          );
          await expectLater(timed, throwsA(isA<UsbTimeoutException>()));
          expect(
            inEp.pending,
            1,
            reason:
                'only the head remains in flight — the timed read already settled out of queue',
          );

          // The head later completes normally (not killed by mistake).
          fake.script([
            complete(1, data: [6]),
          ]);
          expect((await held).data, [6]);
        },
      );

      test(
        'skip-settle releases buffered successors; an unfinished head still holds back the rest',
        () async {
          final (fake, _, _, inEp, _) = await _open(_bulkDevice());

          final held = inEp.submit(512); // 1: held head
          final buffered = inEp.submit(
            512,
          ); // 2: its completion arrives first (buffered)
          final timed = inEp.read(
            512,
            timeout: const Duration(milliseconds: 30),
          ); // 3
          fake.script([
            complete(2, data: [20]), // 2 arrives — 1 holds it, waiting
          ]);
          await fake.idle();
          await expectLater(timed, throwsA(isA<UsbTimeoutException>()));
          // After 3 skips out of the queue: 1 still holds 2 back (skipping does not deliver buffered data out of order).
          var buffered2Settled = false;
          final probe = buffered.then((_) => buffered2Settled = true);
          await Future<void>.delayed(Duration.zero);
          expect(buffered2Settled, isFalse);

          fake.script([
            complete(1, data: [10]),
          ]); // head arrives — cascade 1 and 2
          expect((await held).data, [10]);
          expect((await buffered).data, [20]);
          await probe;
        },
      );
    },
  );

  group('acceptance failures take no slot (acceptance-signal face)', () {
    test(
      'submit syscall failure (ENOMEM shape): immediate Other settlement, not held back by the head',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final held = inEp.submit(512); // head held pending
        fake.failNextSubmissions = 1;
        final failed = inEp.submit(
          512,
        ); // acceptance failure — takes no FIFO slot
        await expectLater(failed, throwsA(isA<UsbOtherException>()));
        expect(
          inEp.pending,
          1,
          reason:
              'an unaccepted transfer takes no slot — only the head in flight',
        );

        fake.script([
          complete(1, data: [10]),
        ]); // the head delivers as usual
        expect((await held).data, [10]);
      },
    );
  });

  group(
    'bulk settlement × reorder buffer (compatible — settlements neither lost nor scrambled)',
    () {
      test(
        'disconnect: head settlement releases buffered real completions (facts established first are not rewritten)',
        () async {
          final device = _bulkDevice();
          final (fake, _, _, inEp, _) = await _open(device);

          final held = inEp.submit(512); // 1: held head
          final buffered = inEp.submit(
            512,
          ); // 2: its real completion arrives first
          fake.script([
            complete(2, data: [20]),
          ]);
          await fake.idle();
          var bufferedSettled = false;
          buffered.then((_) => bufferedSettled = true);
          await Future<void>.delayed(Duration.zero);
          expect(
            bufferedSettled,
            isFalse,
            reason: 'before the disconnect, 2 waits behind the head',
          );

          fake.unplug(
            device,
          ); // bulk settlement: 1 gets a synthetic disconnected, 2's real completion already stands
          await expectLater(
            held,
            throwsA(isA<UsbTransferDisconnectedException>()),
          );
          expect(
            (await buffered).data,
            [20],
            reason:
                'completion already arrived (fake already resolved) — cancellation is a no-op on it, the real completion delivers',
          );
        },
      );

      test(
        'cancelAll: every snapshot member settles without hanging; arrived real completions are not rewritten',
        () async {
          final (fake, _, _, inEp, _) = await _open(_bulkDevice());

          final held = inEp.submit(512); // 1: held head
          final buffered = inEp.submit(
            512,
          ); // 2: real completion first (buffered)
          final tail = inEp.submit(512); // 3: pending
          fake.script([
            complete(2, data: [20]),
          ]);
          await fake.idle();

          // Attach assertions first (an error completing before its listener
          // becomes an unhandled async error — same convention as
          // bulk_transfer_test).
          final heldDone = expectLater(
            held,
            throwsA(isA<UsbTransferCancelledException>()),
          );
          final tailDone = expectLater(
            tail,
            throwsA(isA<UsbTransferCancelledException>()),
          );
          await inEp.cancelAll(); // snapshot {1, 2, 3} — wait for all to settle
          expect(
            (await buffered).data,
            [20],
            reason:
                'race ruling: the completion landed before cancellation (already resolved) — not rewritten',
          );
          await heldDone;
          await tailDone;
          expect(inEp.pending, 0);
        },
      );
    },
  );
}
