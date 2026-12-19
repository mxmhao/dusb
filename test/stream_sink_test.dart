// Public-API regression suite for the stream / sink assembly layer: stream
// subscription cancellation, cancelAll teardown of live pipelines, slow
// consumer pause / resume refill behavior, unbounded sink add queuing,
// default batching and flush-on-full, close flushing and
// terminateWithZeroLengthPacket, sink exclusivity rejections and ZLP
// endpoint-type boundaries, release / close / disconnect / reset /
// setConfiguration outcome typing for live pipelines, and the one-shot
// mixed-submission-face debug hint. All tests drive the public API over
// the injected fake backend; resetBackend yields deterministic transfer
// ids (the first submission = 1).
import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/debug_hints.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (flash-drive vector: interface 0 bulk IN 0x81 + bulk OUT 0x02, mps 512).
FakeDevice _bulkDevice() =>
    fakeDeviceFromVector(_vector('golden-usb-flash-datatraveler-3.0'));

/// Interrupt device (HID vector: interface 0 interrupt IN 0x81 + OUT 0x02, mps 64).
FakeDevice _interruptDevice() =>
    fakeDeviceFromVector(_vector('golden-hid-gamepad'));

Future<
  (FakeUsbBackend, UsbDeviceHandle, UsbInterface, UsbInEndpoint, UsbOutEndpoint)
>
_open(FakeDevice device, {bool interruptTimedExclusive = false}) async {
  final fake = FakeUsbBackend(devices: [device]);
  fake.interruptTimedExclusive = interruptTimedExclusive;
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

Uint8List _bytes(int n, [int fill = 7]) =>
    Uint8List.fromList(List.filled(n, fill));

void main() {
  setUp(() {
    resetBackend();
    resetDebugLogs();
  });
  tearDown(resetBackend);

  group('stream assembly baseline', () {
    test(
      'subscribing keeps numTransfers in flight; completions refill',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final sub = inEp
            .stream(transferSize: 512, numTransfers: 2)
            .listen(chunks.add);
        expect(
          fake.submissions.length,
          2,
          reason: 'onListen fills in-flight slots synchronously',
        );

        fake.script([
          complete(1, data: [1, 2, 3]),
        ]);
        await fake.idle();
        expect(chunks, [
          [1, 2, 3],
        ]);
        expect(
          fake.submissions.length,
          3,
          reason: 'refills after completion (keeps 2 in flight)',
        );
        await sub.cancel();
      },
    );

    test('transferSize default = min(maxPacketSize × 16, 64 KiB)', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final sub = inEp.stream().listen((_) {});
      expect(fake.submissions.first.length, 512 * 16, reason: 'mps 512 → 8192');
      await sub.cancel();
    });

    test(
      'parameter domain: invalid numTransfers / transferSize throws ArgumentError synchronously',
      () async {
        final (_, _, _, inEp, _) = await _open(_bulkDevice());
        expect(() => inEp.stream(numTransfers: 0), throwsArgumentError);
        expect(
          () => inEp.stream(transferSize: 100), // 100 % 512 != 0
          throwsArgumentError,
        );
      },
    );

    test(
      'splitOnShortPacket=false: one chunk per transfer (chunk boundary is implementation freedom)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final sub = inEp
            .stream(transferSize: 512, numTransfers: 2)
            .listen(chunks.add);
        fake.script([
          complete(1, data: _bytes(512, 1)),
          complete(2, data: [9, 9]), // short read
        ]);
        await fake.idle();
        expect(chunks.map((c) => c.length), [512, 2]);
        await sub.cancel();
      },
    );

    test(
      'splitOnShortPacket=true: full transfers accumulate, split at the short packet',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final sub = inEp
            .stream(
              transferSize: 512,
              numTransfers: 2,
              splitOnShortPacket: true,
            )
            .listen(chunks.add);
        fake.script([
          complete(
            1,
            data: _bytes(512, 1),
          ), // full-size: accumulated, not delivered
          complete(
            2,
            data: [5, 6],
          ), // short packet: splits out the 512+2 message
        ]);
        await fake.idle();
        expect(chunks.length, 1);
        expect(chunks.single.length, 514);
        expect(chunks.single[511], 1);
        expect(chunks.single[512], 5);
        expect(chunks.single[513], 6);
        await sub.cancel();
      },
    );

    test(
      'splitOnShortPacket=true: single-transfer short packet = single-chunk fast path '
      '(message boundary exactly at the transfer boundary)',
      () async {
        // Fast path for carry.length == 1 (direct delivery of the single
        // carried chunk): pins independent per-message delivery when every
        // message is exactly one transfer.
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final sub = inEp
            .stream(
              transferSize: 512,
              numTransfers: 1,
              splitOnShortPacket: true,
            )
            .listen(chunks.add);
        fake.script([
          complete(
            1,
            data: [1, 2, 3],
          ), // first message (short packet is the boundary)
        ]);
        await fake.idle();
        // Second message once the refill lands.
        fake.script([
          complete(2, data: [4]),
        ]);
        await fake.idle();
        expect(chunks, hasLength(2));
        expect(chunks[0], [1, 2, 3]);
        expect(chunks[1], [4]);
        await sub.cancel();
      },
    );

    test(
      'transfer error (STALL) → stream closes with the same error',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final errors = <Object>[];
        final done = Completer<void>();
        final sub = inEp
            .stream(transferSize: 512)
            .listen(
              (_) {},
              onError: (Object e) {
                errors.add(e);
                done.complete();
              },
              onDone: done.complete,
            );
        fake.script([failWith(1, BackendTransferError.stall)]);
        await done.future;
        expect(errors.single, isA<UsbStallException>());
        await sub.cancel();
      },
    );
  });

  group('subscription cancel', () {
    test(
      'cancel subscription = library cancels in-flight transfers and awaits settlement; delivered chunks are not retracted',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final sub = inEp
            .stream(transferSize: 512, numTransfers: 2)
            .listen(chunks.add);
        fake.script([
          complete(1, data: [8]),
        ]);
        await fake.idle();
        expect(chunks, [
          [8],
        ]);

        // In flight now are the two refills (ids 2 and 3); the cancel future
        // completes only after both settle (the await surface of onCancel).
        await sub.cancel();
        expect(
          inEp.pending,
          0,
          reason: 'stream in-flight count is zero after subscription cancel',
        );
        expect(fake.submissions.where((s) => !s.resolved), isEmpty);
        expect(chunks, [
          [8],
        ], reason: 'delivered chunks are not retracted');
      },
    );

    test(
      'snapshot semantics not involved: new submits after cancel deliver as usual',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final sub = inEp.stream(transferSize: 512).listen((_) {});
        await sub.cancel();

        final future = inEp.submit(512);
        // Submission ids are derived: submit registers synchronously, so
        // .last is this transfer — drift fails visibly instead of hanging.
        final newId = fake.submissions.last.transferId;
        fake.script([
          complete(newId, data: [3]),
        ]);
        expect((await future).data, [3]);
      },
    );
  });

  group('slow consumer', () {
    test(
      'pause stops in-flight refill (no resubmit once collected); resume resumes refills',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        // Data received while paused stays buffered by the subscription; it is delivered only after resume.
        final chunks = <Uint8List>[];
        final sub = inEp
            .stream(transferSize: 512, numTransfers: 2)
            .listen(chunks.add);
        sub.pause();
        // The two in-flight transfers at pause time complete without
        // refills (a paused subscription still counts as a live pipeline;
        // see the interrupt group for that criterion).
        fake.script([
          complete(1, data: [1]),
          complete(2, data: [2]),
        ]);
        await fake.idle();
        expect(
          fake.submissions.length,
          2,
          reason: 'no resubmission after collecting',
        );
        expect(
          chunks,
          isEmpty,
          reason: 'staged data is not delivered while paused',
        );

        // onResume is scheduled through the event loop (async controller) — wait a turn before asserting.
        sub.resume();
        await Future<void>.delayed(Duration.zero);
        expect(
          fake.submissions.length,
          4,
          reason: 'resume refills immediately',
        );
        expect(chunks, [
          [1],
          [2],
        ], reason: 'staged data is delivered after resume');
        await sub.cancel();
      },
    );

    test(
      'sink add queues without bound or observation: pending is the in-flight count, excluding the internal queue',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink(bufferSize: 1024);
        expect(outEp.pending, 0);
        sink.add(
          _bytes(600),
        ); // batch not full yet: internal buffer only, nothing submitted
        expect(
          outEp.pending,
          0,
          reason: 'sink internal queue is not counted in pending',
        );
        expect(fake.submissions, isEmpty);
        sink.add(
          _bytes(600),
        ); // flush-on-full (the remaining 176 stays buffered)
        expect(outEp.pending, 1);
        expect(fake.submissions.single.length, 1024);
        fake.script([
          complete(1, actualLength: 1024),
          complete(
            2,
            actualLength: 176,
          ), // close-flush batch (step waits for its submission)
        ]);
        await sink.close();
      },
    );

    test(
      'add of empty data: synchronous ArgumentError (ZLP belongs to terminateWithZeroLengthPacket)',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();
        expect(() => sink.add(Uint8List(0)), throwsArgumentError);
        await sink.close();
      },
    );
  });

  group('cancelAll × live pipelines', () {
    test(
      'live stream closes with a Cancelled error; endpoint remains usable (new subscriptions work)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final errors = <Object>[];
        final done = Completer<void>();
        final sub = inEp
            .stream(transferSize: 512)
            .listen(
              (_) {},
              onError: (Object e) {
                errors.add(e);
              },
              onDone: done.complete,
            );
        await inEp.cancelAll();
        await done.future;
        expect(errors.single, isA<UsbTransferCancelledException>());

        // The endpoint is unaffected: later submits work and a new
        // subscription can be established (its submissions start after the
        // pre-subscription count).
        final chunks = <Uint8List>[];
        // Refills submit during listen's synchronous section (onListen is
        // synchronous), so [priorCount] is the new pipeline's first transfer.
        final priorCount = fake.submissions.length;
        final sub2 = inEp.stream(transferSize: 512).listen(chunks.add);
        fake.script([
          complete(fake.submissions[priorCount].transferId, data: [4]),
        ]);
        await fake.idle();
        expect(chunks, [
          [4],
        ]);
        await sub.cancel();
        await sub2.cancel();
      },
    );

    test(
      'live sink: done fails with Cancelled, internal queue discarded',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink(bufferSize: 1024);
        sink.add(_bytes(500)); // mid-batch (nothing in flight)
        final closing = expectLater(
          sink.done,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await outEp.cancelAll();
        await closing;
        // The queue is dropped: a later close() returns the already-failed done and submits nothing new.
        await expectLater(
          sink.close(),
          throwsA(isA<UsbTransferCancelledException>()),
        );
        expect(
          fake.submissions,
          isEmpty,
          reason: 'batch buffer discarded, never reached the system',
        );

        // The endpoint is unaffected: a fresh sink works.
        final fresh = outEp.sink();
        fresh.add(_bytes(4));
        fake.script([complete(1, actualLength: 4)]);
        await fresh.close();
      },
    );
  });

  group('sink assembly', () {
    test(
      'no batching by default: each add submits one transfer immediately',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.add(_bytes(300));
        sink.add(_bytes(10));
        expect(fake.submissions.map((s) => s.length), [300, 10]);
        fake.script([
          complete(1, actualLength: 300),
          complete(2, actualLength: 10),
        ]);
        await sink.close();
      },
    );

    test(
      'submit when a batch is full (submitted length = exactly one batch); overflow stays buffered for the next batch',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink(bufferSize: 1024);
        sink.add(_bytes(600));
        expect(fake.submissions, isEmpty);
        sink.add(_bytes(600)); // 600+600 → submit 1024, keep 176 buffered
        expect(fake.submissions.single.length, 1024);
        fake.script([complete(1, actualLength: 1024)]);
        await fake.idle();
        final closing = sink.close(); // flush 176 (id 2)
        expect(fake.submissions[1].length, 176);
        fake.script([complete(2, actualLength: 176)]);
        await closing;
      },
    );

    test(
      'close flushes a partial batch + terminateWithZeroLengthPacket appends a zero-length write',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink(terminateWithZeroLengthPacket: true);
        sink.add(_bytes(64));
        fake.script([complete(1, actualLength: 64)]);
        final closing = sink.close();
        await fake.idle();
        // The ZLP queues behind the submitted write (natural FIFO): after
        // the close() flush completes, a zero-length bulk OUT is submitted.
        expect(
          fake.submissions[1].length,
          0,
          reason: 'ZLP = zero-length OUT submission',
        );
        fake.script([complete(2, actualLength: 0)]);
        await closing;
        await sink.done;
      },
    );

    test(
      'close() is idempotent: a second call completes equally and does not flush '
      'again (the original identical assertion pinned the implementation shape; a conforming equal new Future would false-red)',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();
        sink.add(_bytes(64)); // one in flight (id 1)

        final first = sink.close();
        final second = sink.close();
        // The flushed write must settle first: after delivery, both awaits
        // complete normally with zero new submissions (no second flush).
        fake.script([complete(1, actualLength: 64)]);
        await second;
        await first;
        expect(
          fake.submissions,
          hasLength(1),
          reason: 'idempotent: no second flush submission',
        );
        await sink.done;
      },
    );
  });

  group('addStream (standard StreamSink member)', () {
    test(
      'normal path: source items enqueue one by one, flush, complete',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp
            .sink(); // no batching by default: one submission per add

        final controller = StreamController<Uint8List>();
        final done = sink.addStream(controller.stream);
        controller.add(_bytes(64, 1));
        controller.add(_bytes(64, 2));
        await controller.close();
        await Future<void>.delayed(
          Duration.zero,
        ); // let the source microtasks land
        expect(fake.submissions.map((s) => s.transferId), [
          1,
          2,
        ], reason: 'two source items each become one submission (no batching)');
        fake.script([
          complete(1, actualLength: 64),
          complete(2, actualLength: 64),
        ]);
        await done;
        expect(fake.submissions, hasLength(2));
        // The sink stays open after addStream completes: direct add / close still work.
        sink.add(_bytes(64, 3));
        fake.script([complete(3, actualLength: 64)]);
        await sink.close();
        await sink.done;
      },
    );

    test(
      'guards: direct add / second addStream / close during addStream all throw StateError',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();

        final controller = StreamController<Uint8List>();
        final done = sink.addStream(controller.stream);
        // The three guards while addStream is in progress (StreamSink contract).
        expect(
          () => sink.add(_bytes(64)),
          throwsStateError,
          reason: 'no direct add while addStream is in progress',
        );
        expect(
          () => sink.addStream(const Stream.empty()),
          throwsStateError,
          reason: 'addStream must not reenter',
        );
        expect(
          () => sink.close(),
          throwsStateError,
          reason: 'no close while addStream is in progress',
        );

        await controller.close();
        await done;
        await sink.close();
      },
    );

    test(
      'guard: addStream on a closed sink (done already settled) → StateError',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();
        await sink.close();
        expect(
          () => sink.addStream(const Stream.empty()),
          throwsStateError,
          reason: 'no addStream after done is settled',
        );
      },
    );

    test(
      'source error: addStream completes with the same error; later items are not enqueued (cancelOnError)',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();

        final controller = StreamController<Uint8List>();
        final done = sink.addStream(controller.stream);
        await Future<void>.delayed(
          Duration.zero,
        ); // let the subscription attach

        controller.addError(StateError('source failed'));
        await expectLater(done, throwsStateError);
        // The source closes after the error — enqueueing already stopped (the cancelOnError subscription is cancelled).
        await controller.close();
        expect(
          fake.submissions,
          isEmpty,
          reason: 'error precedes any data: zero enqueues',
        );
        await sink.close();
      },
    );

    test('source error (data-first variant): already-enqueued writes still land; addStream settles '
        'with the source error and a later close succeeds', () async {
      final (fake, _, _, _, outEp) = await _open(_bulkDevice());
      final sink = outEp.sink();

      final controller = StreamController<Uint8List>();
      final done = sink.addStream(controller.stream);
      await Future<void>.delayed(Duration.zero); // let the subscription attach

      // Data lands first, the source errors later: already-enqueued writes still reach the system.
      controller.add(_bytes(64));
      await Future<void>.delayed(
        Duration.zero,
      ); // let the source delivery microtask land (enqueue submits immediately)
      // Submission id derived dynamically (drift fails visibly instead of hanging).
      fake.script([
        complete(fake.submissions.last.transferId, actualLength: 64),
      ]);
      await fake.idle();
      controller.addError(StateError('source failed'));
      await expectLater(done, throwsStateError);
      await controller.close();
      expect(
        fake.submissions,
        hasLength(1),
        reason:
            'data enqueued before the error still lands (source error loses no writes)',
      );
      expect(fake.submissions.single.length, 64);
      // The sink remains usable (a failed addStream settles only that call): a later close succeeds.
      await sink.close();
    });
  });

  group('sink teardown classification', () {
    test('disconnect: live stream closes with a Disconnected error', () async {
      final device = _bulkDevice();
      final (fake, _, _, inEp, _) = await _open(device);

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      fake.unplug(device);
      await done.future;
      expect(errors.single, isA<UsbTransferDisconnectedException>());
      await sub.cancel();
    });

    test('handle close: live stream closes with a Cancelled error', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      await handle.close();
      await done.future;
      expect(errors.single, isA<UsbTransferCancelledException>());
      await sub.cancel();
    });

    test(
      'disconnect: in-flight write settles as Disconnected → done reports the error',
      () async {
        final device = _bulkDevice();
        final (fake, _, _, _, outEp) = await _open(device);

        final sink = outEp.sink();
        sink.add(_bytes(64));
        final closing = expectLater(
          sink.done,
          throwsA(isA<UsbTransferDisconnectedException>()),
        );
        fake.unplug(device);
        await closing;
      },
    );

    test('disconnect: close() flush fails with Disconnected', () async {
      final device = _bulkDevice();
      final (fake, _, _, _, outEp) = await _open(device);

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(64)); // mid-batch (not submitted)
      fake.unplug(device);
      await expectLater(
        sink.close(),
        throwsA(isA<UsbTransferDisconnectedException>()),
        reason:
            'flush submission is classified as Disconnected via the submission-side disconnect code',
      );
    });

    test('handle close: sink flush fails with Cancelled', () async {
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(64)); // in flight, pending (no script step)
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await handle.close();
      await closing;
    });
  });

  group('release vs live pipelines', () {
    test('live stream tears down with Cancelled (in-flight window)', () async {
      final (fake, _, iface, inEp, _) = await _open(_bulkDevice());

      final errors = <Object>[];
      final done = Completer<void>();
      final sub = inEp
          .stream(transferSize: 512)
          .listen(
            (_) {},
            onError: (Object e) {
              errors.add(e);
            },
            onDone: done.complete,
          );
      await iface.release();
      await done.future;
      expect(errors.single, isA<UsbTransferCancelledException>());
      await sub.cancel();
    });

    test(
      'paused stream with zero in-flight transfers tears down the same way (kill mechanism, pipeline half)',
      () async {
        final (fake, _, iface, inEp, _) = await _open(_bulkDevice());

        final errors = <Object>[];
        final finished = Completer<void>();
        final sub = inEp
            .stream(transferSize: 512, numTransfers: 2)
            .listen((_) {}, onError: errors.add, onDone: finished.complete);
        sub.pause();
        fake.script([
          complete(1, data: [1]),
          complete(2, data: [2]),
        ]);
        await fake.idle();
        expect(
          inEp.pending,
          0,
          reason: 'zero in flight after collecting (paused)',
        );

        await iface.release();
        sub.resume(); // deliver the error/completion events buffered while paused
        await finished.future;
        expect(
          errors.single,
          isA<UsbTransferCancelledException>(),
          reason:
              'the kill precedes in-flight cancellation — the zero-in-flight window does not depend on the transfer-settlement mechanism as a fallback',
        );
        await sub.cancel();
      },
    );

    test('live sink flush fails with Cancelled', () async {
      final (_, _, iface, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(100)); // mid-batch (not submitted, nothing in flight)
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      await iface.release();
      await closing;
    });

    test(
      'endpoint dead state after release: sink creation throws StateError synchronously, stream subscription gets a Cancelled error stream',
      () async {
        final (_, handle, iface, inEp, outEp) = await _open(_bulkDevice());

        await iface.release();
        expect(() => outEp.sink(), throwsStateError);

        final errors = <Object>[];
        final sub = inEp.stream().listen((_) {}, onError: errors.add);
        await Future<void>.delayed(Duration.zero);
        expect(errors.single, isA<UsbTransferCancelledException>());
        await sub.cancel();
        await handle.close();
      },
    );
  });

  group('reset / setConfiguration vs live pipelines', () {
    test(
      'setConfiguration precondition violation (already claimed) → Busy: pipelines are unaffected',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.add(_bytes(64)); // in flight, pending (no script step)
        await expectLater(
          handle.setConfiguration(0),
          throwsA(isA<UsbBusyException>()),
        );
        expect(
          outEp.pending,
          1,
          reason:
              'pipelines and in-flight transfers are unaffected on the precondition-violation path',
        );
        fake.script([complete(1, actualLength: 64)]);
        await sink.close();
      },
    );

    test(
      'reset: stream closes with an Invalidated error (type separation)',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());

        final errors = <Object>[];
        final done = Completer<void>();
        final sub = inEp
            .stream(transferSize: 512)
            .listen(
              (_) {},
              onError: (Object e) {
                errors.add(e);
              },
              onDone: done.complete,
            );
        await handle.reset();
        await done.future;
        expect(
          errors.single,
          isA<UsbTransferInvalidatedException>().having(
            (e) => e is! UsbTransferDisconnectedException,
            'cause separation',
            isTrue,
          ),
        );
        await sub.cancel();
      },
    );

    test('reset: sink done fails with Invalidated', () async {
      final (_, handle, _, _, outEp) = await _open(_bulkDevice());

      final sink = outEp.sink();
      sink.add(_bytes(64)); // in flight, pending
      final closing = expectLater(
        sink.done,
        throwsA(isA<UsbTransferInvalidatedException>()),
      );
      await handle.reset();
      await closing;
    });
  });

  group('interrupt exclusivity and ZLP endpoint boundary', () {
    test(
      'sink created while a timed transfer is in flight closes with Exclusive; enqueueing is rejected',
      () async {
        final (fake, _, _, _, outEp) = await _open(
          _interruptDevice(),
          interruptTimedExclusive: true,
        );

        final timed = outEp.write(
          _bytes(64),
          timeout: const Duration(seconds: 5),
        ); // timed exclusive placeholder (no script step = pending;
        // multi-second headroom so script delivery never races the timer)
        // Synchronous placeholder assertion (write-side counterpart of the
        // read side's immediate pending==1 check in
        // interrupt_exclusive_test — no event-loop turn needed).
        expect(
          outEp.pending,
          1,
          reason:
              'timed write criterion checked + placeholder completes synchronously',
        );
        await Future<void>.delayed(Duration.zero);

        final sink = outEp.sink();
        await expectLater(
          sink.done,
          throwsA(isA<UsbEndpointExclusiveException>()),
        );
        expect(
          () => sink.add(_bytes(64)),
          throwsStateError,
          reason: 'enqueueing rejected',
        );

        fake.script([complete(1, actualLength: 64)]);
        await timed;
      },
    );

    test(
      'stream subscribed while a timed transfer is in flight closes with an Exclusive error',
      () async {
        final (fake, _, _, inEp, _) = await _open(
          _interruptDevice(),
          interruptTimedExclusive: true,
        );

        final timed = inEp.read(
          64,
          timeout: const Duration(seconds: 5),
        ); // multi-second headroom so script delivery never races the timer
        expect(
          inEp.pending,
          1,
          reason:
              'timed read criterion checked + placeholder completes synchronously',
        );
        await Future<void>.delayed(Duration.zero);

        final errors = <Object>[];
        final done = Completer<void>();
        final sub = inEp.stream().listen(
          (_) {},
          onError: (Object e) {
            errors.add(e);
          },
          onDone: done.complete,
        );
        await done.future;
        expect(errors.single, isA<UsbEndpointExclusiveException>());
        expect(
          fake.submissions.length,
          1,
          reason: 'rejected subscription makes zero submissions',
        );

        fake.script([
          complete(1, data: [1]),
        ]);
        await timed;
        await sub.cancel();
      },
    );

    test(
      'direction-one criterion is pipeline-wide: a live sink alone rejects timed convenience calls',
      () async {
        final (fake, _, _, _, outEp) = await _open(
          _interruptDevice(),
          interruptTimedExclusive: true,
        );

        final sink = outEp.sink(bufferSize: 1024);
        sink.add(
          _bytes(64),
        ); // mid-batch: nothing in flight, live pipeline present
        await expectLater(
          outEp.write(_bytes(64), timeout: const Duration(seconds: 5)),
          throwsA(isA<UsbEndpointExclusiveException>()),
          reason:
              'the zero-in-flight window does not pass — prevents an endpoint-level cancel from killing a pre-existing innocent pipeline; '
              'synchronous rejection does not race, leaving seconds of margin',
        );
        // Finish the pipeline: land the flush and observe done — a dangling
        // live pipeline risks unhandled async errors.
        final closing = sink.close();
        fake.script([
          complete(fake.submissions.last.transferId, actualLength: 64),
        ]);
        await closing;
        await sink.done;
      },
    );

    test(
      'direction-one criterion includes paused subscriptions (positive assertion)',
      () async {
        final (fake, _, _, inEp, _) = await _open(
          _interruptDevice(),
          interruptTimedExclusive: true,
        );

        final sub = inEp.stream().listen((_) {});
        sub.pause();
        fake.script([
          complete(1, data: [1]),
          complete(2, data: [2]),
        ]);
        await fake.idle();
        expect(inEp.pending, 0, reason: 'paused collected: zero in flight');

        await expectLater(
          inEp.read(64, timeout: const Duration(seconds: 5)),
          throwsA(isA<UsbEndpointExclusiveException>()),
          reason:
              'criterion includes paused subscriptions — no "resuming a paused stream hits the wall" '
              'window; synchronous rejection does not race, leaving seconds of margin',
        );
        await sub.cancel();
      },
    );

    test('a flushing sink is also inside the criterion (boundary)', () async {
      final (fake, _, _, _, outEp) = await _open(
        _interruptDevice(),
        interruptTimedExclusive: true,
      );

      final sink = outEp.sink(bufferSize: 1024);
      sink.add(_bytes(64));
      final closing = sink.close(); // flush submission pending (no script step)
      await Future<void>.delayed(Duration.zero);
      await expectLater(
        outEp.write(_bytes(64), timeout: const Duration(seconds: 5)),
        throwsA(isA<UsbEndpointExclusiveException>()),
        reason:
            'a close flush that has started but not finished counts as a live pipeline; '
            'synchronous rejection does not race, leaving seconds of margin',
      );
      // The timed write settles as a simulated Exclusive failure (never
      // reaches the system); the script completes the flush transfer
      // (pipeline alive until done settles).
      fake.script([complete(1, actualLength: 64)]);
      await closing;
    });

    test(
      'terminateWithZeroLengthPacket on an interrupt endpoint: done fails with InvalidTransfer',
      () async {
        final (fake, _, _, _, outEp) = await _open(
          _interruptDevice(),
          interruptTimedExclusive: false,
        );

        final sink = outEp.sink(terminateWithZeroLengthPacket: true);
        sink.add(_bytes(64)); // id 1 pending
        final closing = sink.close();
        // Once the in-flight write settles, the ZLP stage fails via done
        // with an invalid-transfer error — ZLP is bulk-only semantics.
        fake.script([complete(1, actualLength: 64)]);
        await expectLater(closing, throwsA(isA<UsbInvalidTransferException>()));
      },
    );
  });

  group('mixed submission-face hints', () {
    test(
      'live sink present: a bare write triggers the one-shot Debug hint',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.add(_bytes(64));
        fake.script([complete(1, actualLength: 64)]);
        await sink.close();

        // After close the pipeline is deregistered — no further hint.
        final future = outEp.write(_bytes(64)); // id 2
        expect(debugHintLog, isNot(contains('mixed-submission-face')));

        // The hint fires only while a live sink exists (sink2's add is the bare write's counterpart).
        final sink2 = outEp.sink();
        sink2.add(_bytes(64)); // id 3
        final future2 = outEp.write(_bytes(64)); // id 4
        expect(debugHintLog, contains('mixed-submission-face'));
        fake.script([
          complete(2, actualLength: 64),
          complete(3, actualLength: 64),
          complete(4, actualLength: 64),
        ]);
        await future;
        await future2;
        await sink2.close();
      },
    );

    test(
      'submitZlp / submit mixed with a live sink fires the same hint',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink(bufferSize: 4096);
        sink.add(_bytes(64)); // mid-batch (live, nothing in flight)
        final zlp = outEp.submitZlp();
        expect(debugHintLog, contains('mixed-submission-face'));
        fake.script([complete(1, actualLength: 0)]);
        await zlp;
        final closing = sink.close(); // flush 64 (id 2)
        fake.script([complete(2, actualLength: 64)]);
        await closing;
      },
    );
  });

  group('stream runtime depth adjustment (nusb set_num_transfers read-side parity)', () {
    test(
      'additive return type: UsbStream is-a Stream (zero breakage for existing callers)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final s = inEp.stream(transferSize: 512);
        expect(
          s,
          isA<Stream<Uint8List>>(),
          reason:
              'narrowed return type does not break the Stream assignment surface',
        );
        final sub = s.listen((_) {});
        await sub.cancel();
      },
    );

    test('deepen: immediately refills to the new depth', () async {
      final (fake, _, _, inEp, _) = await _open(_bulkDevice());

      final s = inEp.stream(transferSize: 512, numTransfers: 1);
      final sub = s.listen((_) {});
      expect(fake.submissions.length, 1);
      s.setNumTransfers(3);
      expect(
        fake.submissions.length,
        3,
        reason: 'deepening refills to the new depth immediately',
      );
      await sub.cancel();
    });

    test(
      'reduce depth: only stops refills; in-flight count drains naturally with zero cancellations (data still delivers)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final s = inEp.stream(transferSize: 512, numTransfers: 3);
        final sub = s.listen(chunks.add);
        expect(fake.submissions.length, 3);
        s.setNumTransfers(1);
        expect(
          fake.submissions.length,
          3,
          reason: 'reducing depth does not cancel in-flight transfers',
        );
        fake.script([
          complete(1, data: [1]),
          complete(2, data: [2]),
          complete(3, data: [3]),
        ]);
        await fake.idle();
        expect(chunks, [
          [1],
          [2],
          [3],
        ], reason: 'in-flight data still delivers (no drop surface)');
        expect(
          fake.submissions.length,
          4,
          reason:
              'after draining to 0, refills exactly one per the new depth of 1',
        );
        await sub.cancel();
      },
    );

    test(
      'depth change while paused: only updates the target without refilling; resume refills to the new depth (orthogonal)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final s = inEp.stream(transferSize: 512, numTransfers: 2);
        final sub = s.listen(chunks.add);
        sub.pause();
        s.setNumTransfers(4);
        expect(
          fake.submissions.length,
          2,
          reason: 'no refill is triggered while paused',
        );
        fake.script([
          complete(1, data: [1]),
          complete(2, data: [2]),
        ]);
        await fake.idle();
        expect(
          fake.submissions.length,
          2,
          reason: 'still no refill after collecting (paused)',
        );
        sub.resume();
        await Future<void>.delayed(Duration.zero);
        expect(
          fake.submissions.length,
          6,
          reason: 'resume refills to the new depth of 4',
        );
        expect(chunks, [
          [1],
          [2],
        ], reason: 'staged data is delivered after resume');
        await sub.cancel();
      },
    );

    test(
      'setter before subscription only changes the initial value: subscribing fills to the new depth',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final s = inEp.stream(transferSize: 512, numTransfers: 1);
        s.setNumTransfers(3);
        expect(
          fake.submissions,
          isEmpty,
          reason:
              'no submissions before subscribing (register first, then submit)',
        );
        final sub = s.listen((_) {});
        expect(
          fake.submissions.length,
          3,
          reason: 'subscription fills to the adjusted depth',
        );
        await sub.cancel();
      },
    );

    test(
      'zero and negative values throw ArgumentError synchronously (stopping a stream goes through pause / cancelAll)',
      () async {
        final (_, _, _, inEp, _) = await _open(_bulkDevice());

        final s = inEp.stream(transferSize: 512);
        expect(() => s.setNumTransfers(0), throwsArgumentError);
        expect(() => s.setNumTransfers(-1), throwsArgumentError);
      },
    );

    test(
      'setter on a dead pipeline throws StateError synchronously (three shapes: cancelAll kill / subscription cancel / error close)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        // Form 1: cancelAll kill (dead once the stream closes with a Cancelled error).
        final errors = <Object>[];
        final done = Completer<void>();
        final s1 = inEp.stream(transferSize: 512);
        final sub1 = s1.listen(
          (_) {},
          onError: errors.add,
          onDone: done.complete,
        );
        await inEp.cancelAll();
        await done.future;
        expect(() => s1.setNumTransfers(2), throwsStateError);
        await sub1.cancel();

        // Form 2: subscription cancelled (the pipeline is dead after onCancel).
        final s2 = inEp.stream(transferSize: 512);
        final sub2 = s2.listen((_) {});
        await sub2.cancel();
        expect(() => s2.setNumTransfers(2), throwsStateError);

        // Form 3: error-closed (dead once a STALL closes the stream with the same error).
        final errors3 = <Object>[];
        final done3 = Completer<void>();
        final s3 = inEp.stream(transferSize: 512);
        // The new pipeline's first id is anchored on live state, not a
        // literal per-form count — drift fails visibly here, not by hanging.
        final priorCount = fake.submissions.length;
        final sub3 = s3.listen(
          (_) {},
          onError: (Object e) {
            errors3.add(e);
            done3.complete();
          },
          onDone: done3.complete,
        );
        fake.script([
          failWith(
            fake.submissions[priorCount].transferId,
            BackendTransferError.stall,
          ),
        ]);
        await done3.future;
        expect(errors3.single, isA<UsbStallException>());
        expect(() => s3.setNumTransfers(2), throwsStateError);
        await sub3.cancel();
      },
    );
  });

  group('sink runtime depth cap (nusb write-side set_num_transfers parity)', () {
    test(
      'additive return type: UsbStreamSink is-a StreamSink (zero breakage for existing callers)',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        expect(sink, isA<StreamSink<Uint8List>>());
        await sink.close();
      },
    );

    test(
      'cap takes effect: past the cap new adds enter the internal queue (not counted in pending); after settle, released FIFO up to the cap',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.setNumTransfers(2);
        sink.add(_bytes(30, 1)); // id 1
        sink.add(_bytes(20, 2)); // id 2 (cap reached)
        sink.add(_bytes(10, 3)); // queued
        sink.add(_bytes(5, 4)); // queued
        expect(fake.submissions.map((s) => s.transferId), [1, 2]);
        expect(fake.submissions.map((s) => s.length), [30, 20]);
        expect(
          outEp.pending,
          2,
          reason: 'queued adds are not counted in pending (same gauge)',
        );

        fake.script([complete(1, actualLength: 30)]);
        await fake.idle();
        expect(fake.submissions.map((s) => s.transferId), [
          1,
          2,
          3,
        ], reason: 'after settle the queue head is released up to the cap');
        fake.script([
          complete(2, actualLength: 20),
          complete(3, actualLength: 10),
        ]);
        await fake.idle();
        // FIFO (lengths recorded at submission — slot reuse later does not
        // disturb assertions): queued data releases in add order (10 then 5).
        expect(fake.submissions.map((s) => s.transferId), [1, 2, 3, 4]);
        expect(fake.submissions.map((s) => s.length), [
          30,
          20,
          10,
          5,
        ], reason: 'queued releases preserve order (FIFO)');
        fake.script([complete(4, actualLength: 5)]);
        await sink.close();
      },
    );

    test(
      'deepen: queued data is released to the new cap immediately',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.setNumTransfers(1);
        sink.add(_bytes(64, 1)); // id 1 submitted
        sink.add(_bytes(64, 2)); // queued
        expect(fake.submissions, hasLength(1));
        sink.setNumTransfers(3);
        expect(
          fake.submissions,
          hasLength(2),
          reason: 'deepening releases queued data to the new cap immediately',
        );
        fake.script([
          complete(1, actualLength: 64),
          complete(2, actualLength: 64),
        ]);
        await sink.close();
      },
    );

    test(
      'reduce depth: in-flight count drains naturally without cancellations; queued data is not lost',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.setNumTransfers(2);
        sink.add(_bytes(64, 1)); // id 1
        sink.add(_bytes(64, 2)); // id 2
        sink.add(_bytes(64, 3)); // queued
        sink.add(_bytes(64, 4)); // queued
        sink.setNumTransfers(1);
        expect(
          fake.submissions,
          hasLength(2),
          reason:
              'reducing depth leaves in-flight transfers untouched and uncanceled',
        );

        fake.script([complete(1, actualLength: 64)]);
        await fake.idle();
        expect(
          fake.submissions,
          hasLength(2),
          reason: 'in-flight 1 ≥ new cap 1: no release',
        );
        fake.script([complete(2, actualLength: 64)]);
        await fake.idle();
        expect(
          fake.submissions,
          hasLength(3),
          reason:
              'after draining to 0, exactly one is released per the new cap',
        );
        fake.script([complete(3, actualLength: 64)]);
        await fake.idle();
        expect(
          fake.submissions,
          hasLength(4),
          reason: 'queued data is not lost (release continues per the cap)',
        );
        fake.script([complete(4, actualLength: 64)]);
        await sink.close();
      },
    );

    test(
      'copy point: snapshot in the synchronous enqueue section (later modifications of data have no effect)',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.setNumTransfers(1);
        sink.add(
          _bytes(64, 7),
        ); // id 1 (submitted directly — copied in the synchronous section)
        final queued = _bytes(64, 9);
        sink.add(queued); // queued — snapshotted at enqueue time
        queued[0] = 42; // mutated afterwards

        fake.script([complete(1, actualLength: 64)]);
        await fake.idle();
        final submitted = fake.submissions[1].buffer.asTypedList(64);
        expect(
          submitted[0],
          9,
          reason:
              'snapshot in the synchronous enqueue section: later modifications have no effect',
        );
        fake.script([complete(2, actualLength: 64)]);
        await sink.close();
      },
    );

    test(
      'close flushes queued data: done completes after the queue drains and in-flight count reaches zero',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.setNumTransfers(1);
        sink.add(_bytes(64, 1)); // id 1
        sink.add(_bytes(64, 2)); // queued
        sink.add(_bytes(64, 3)); // queued
        final closing = sink.close();
        await fake.idle();
        expect(
          fake.submissions,
          hasLength(1),
          reason: 'close does not jump the cap to submit early',
        );

        fake.script([complete(1, actualLength: 64)]);
        await fake.idle();
        expect(fake.submissions, hasLength(2));
        fake.script([complete(2, actualLength: 64)]);
        await fake.idle();
        expect(fake.submissions, hasLength(3));
        fake.script([complete(3, actualLength: 64)]);
        await closing;
        await sink.done;
      },
    );

    test(
      'terminateWithZeroLengthPacket: ZLP is submitted after all queued data is written',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink(terminateWithZeroLengthPacket: true);
        sink.setNumTransfers(1);
        sink.add(_bytes(64)); // id 1
        sink.add(_bytes(64)); // queued
        final closing = sink.close();
        fake.script([complete(1, actualLength: 64)]);
        await fake.idle();
        fake.script([complete(2, actualLength: 64)]);
        await fake.idle();
        expect(
          fake.submissions,
          hasLength(3),
          reason: 'all queued writes sent + ZLP',
        );
        expect(
          fake.submissions[2].length,
          0,
          reason:
              'ZLP comes after the queued writes (all writes complete before the terminator)',
        );
        fake.script([complete(3, actualLength: 0)]);
        await closing;
        await sink.done;
      },
    );

    test(
      'kill discards: after cancelAll queued data never reaches the system',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.setNumTransfers(1);
        sink.add(_bytes(64)); // id 1
        sink.add(_bytes(64)); // queued
        final closing = expectLater(
          sink.done,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await outEp.cancelAll();
        await closing;
        expect(
          fake.submissions,
          hasLength(1),
          reason: 'queued data discarded, never reached the system',
        );
        expect(
          () => sink.setNumTransfers(2),
          throwsStateError,
          reason:
              'depth must not be adjusted in the kill-dead state (done already settled with an error)',
        );
        await expectLater(
          sink.close(),
          throwsA(isA<UsbTransferCancelledException>()),
        );
        expect(
          fake.submissions,
          hasLength(1),
          reason: 'dead sink submits nothing more',
        );
      },
    );

    test(
      'zero and negative values throw ArgumentError; during flush / after done is settled, StateError',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        expect(() => sink.setNumTransfers(0), throwsArgumentError);
        expect(() => sink.setNumTransfers(-2), throwsArgumentError);

        sink.add(_bytes(64)); // id 1 in flight
        final closing = sink.close();
        expect(
          () => sink.setNumTransfers(2),
          throwsStateError,
          reason: 'no adjustment after close has started (flushing)',
        );
        fake.script([complete(1, actualLength: 64)]);
        await closing;
        expect(
          () => sink.setNumTransfers(2),
          throwsStateError,
          reason: 'no adjustment after done is settled',
        );
      },
    );

    test(
      'setter after a kill throws StateError synchronously (done settling with an error means dead — dead-shape coverage completed)',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final sink = outEp.sink();
        sink.add(_bytes(64)); // id 1 in flight
        final closing = expectLater(
          sink.done,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await outEp.cancelAll();
        await closing;
        expect(
          fake.submissions,
          hasLength(1),
          reason: 'no further submissions after the kill',
        );
        expect(
          () => sink.setNumTransfers(2),
          throwsStateError,
          reason: 'pipeline is dead after the kill (done reports an error)',
        );
      },
    );
  });

  group('sink teardown race family', () {
    // Construction convention: always kill via outEp.cancelAll() — the
    // synchronous kill precedes in-flight cancellation, matching the
    // production disconnect ordering (deterministic kill-first). An unplug
    // without a watch session takes the transfer-error path where the
    // ZLP's async delivery settles done first — R1 does not reproduce.

    test(
      'R1: pipeline kill in the ZLP in-flight window — done settles exactly once, zero unhandled',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());

        final zoneErrors = <Object>[];
        await runZonedGuarded(() async {
          // The sink is created inside the zone (its done future belongs to
          // it) so every escaping surface lands in the bag below.
          final sink = outEp.sink(terminateWithZeroLengthPacket: true);
          // Close directly (nothing in flight or batched): _maybeFinishClose
          // submits the ZLP synchronously (id 1 pending, no script step);
          // the escape surface is the ZLP .then's second completion.
          final closingCheck = expectLater(
            sink.close(),
            throwsA(isA<UsbTransferCancelledException>()),
          );
          // Kill-first: pipelineShutdown settles done via _fail before the
          // in-flight cancellation ends the ZLP (its .then finds done set).
          await outEp.cancelAll();
          await closingCheck;
          // The discarded .then result future's unhandled report lands on
          // the microtask chain — pump two event-loop turns before asserting.
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
        }, (e, s) => zoneErrors.add(e));
        expect(
          zoneErrors,
          isEmpty,
          reason:
              'the StateError from the ZLP second complete must not escape into unhandled '
              'reports (current red = exactly one "Future already completed" in the bag)',
        );
        expect(
          fake.submissions,
          hasLength(1),
          reason: 'only the ZLP submission',
        );
      },
    );

    test(
      'R2: sink death aborts an in-flight addStream — a stalled source does not hang',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();

        var sourceCancelled = false;
        final controller = StreamController<Uint8List>(
          onCancel: () => sourceCancelled = true,
        );
        final adding = sink.addStream(
          controller.stream,
        ); // source never emits nor closes (stalled)
        // Listeners attach first (errors arrive right after the kill, keeping futures out of unhandled reports).
        final addingCheck = expectLater(
          adding,
          throwsA(isA<UsbTransferCancelledException>()),
          reason:
              'the sink cause of death propagates to the in-flight addStream (current red = completer '
              'never settles, test times out)',
        );
        final doneCheck = expectLater(
          sink.done,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await Future<void>.delayed(
          Duration.zero,
        ); // let the subscription attach

        await outEp.cancelAll(); // pipeline kill (kill-first)
        await addingCheck;
        await doneCheck;
        expect(
          sourceCancelled,
          isTrue,
          reason: 'source subscription was cancelled',
        );
        // A later close() is not stuck behind "addStream in progress": it returns the already-settled done (same error).
        await expectLater(
          sink.close(),
          throwsA(isA<UsbTransferCancelledException>()),
        );
      },
    );

    test(
      'R3: synchronous listen throw resets the in-progress flag — close is not stuck forever',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();

        final controller = StreamController<Uint8List>();
        controller.stream.listen(
          (_) {},
        ); // the single-subscription source is already taken
        expect(
          () => sink.addStream(controller.stream),
          throwsStateError,
          reason: '"Stream has already been listened to" throws synchronously',
        );
        // The synchronous throw must reset the in-progress flag: close()
        // flushes normally (nothing in flight or batched → done completes).
        await sink.close();
        await sink.done;
      },
    );

    test(
      'R4: addError during flush throws StateError synchronously; the done outcome is not rewritten by the injection',
      () async {
        final (fake, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();

        sink.add(_bytes(64)); // in flight, pending (no script step)
        final closing = sink.close(); // flush window (_active > 0)
        expect(
          () => sink.addError(StateError('injected during flush')),
          throwsStateError,
          reason:
              'injection during flush follows the same rule as add (current red = no throw, done outcome rewritten by the injection)',
        );

        fake.script([complete(1, actualLength: 64)]);
        await closing; // completes normally after the script step — the injection must not rewrite done's outcome
        await sink.done;
      },
    );

    test(
      'R5: addError stack passthrough — the non-transfer-family wrap path passes the injected stack to completeError',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();

        final testStack = StackTrace.current;
        late final Object caught;
        late final StackTrace caughtStack;
        sink.done.then(
          (_) {},
          onError: (Object e, StackTrace s) {
            caught = e;
            caughtStack = s;
          },
        );
        sink.addError(StateError('custom with stack'), testStack);
        await Future<void>.delayed(Duration.zero);

        expect(
          caught,
          isA<UsbOtherException>().having(
            (e) => e.message,
            'message',
            contains('custom with stack'),
          ),
          reason:
              'non-transfer family is rewrapped as UsbOtherException via error interpolation (existing behavior)',
        );
        expect(
          identical(caughtStack, testStack),
          isTrue,
          reason:
              'the injected stack must pass through to the done error (current red = StackTrace.empty)',
        );
      },
    );

    test(
      'R6: source onCancel reenters _fail synchronously — done is settled first, no second complete',
      () async {
        final (_, _, _, _, outEp) = await _open(_bulkDevice());
        final sink = outEp.sink();

        // onCancel kills the sink synchronously (a reentrancy window into
        // _fail): done must settle exactly once — the reentrant attempt
        // exits through the idempotent early-return (first setter wins, so
        // the kill wins) instead of throwing into the cancelAll chain.
        var reentered = false;
        final controller = StreamController<Uint8List>(
          onCancel: () {
            reentered = true;
            sink.addError(StateError('reentrant kill from onCancel'));
          },
        );
        final addingCheck = expectLater(
          sink.addStream(controller.stream),
          throwsA(isA<UsbTransferCancelledException>()),
        );
        final doneCheck = expectLater(
          sink.done,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await Future<void>.delayed(Duration.zero);

        await outEp
            .cancelAll(); // kill → _fail → source subscription cancelled → onCancel reentry
        await addingCheck;
        await doneCheck;
        expect(
          reentered,
          isTrue,
          reason: 'the reentry path indeed fires via onCancel',
        );
        await expectLater(
          sink.close(),
          throwsA(isA<UsbTransferCancelledException>()),
        );
      },
    );
  });

  group('endpoint-level primitives and pipeline interop', () {
    test(
      'stream coexists with bare submit: completions do not interfere (mixing only hints on the OUT side)',
      () async {
        final (fake, _, _, inEp, _) = await _open(_bulkDevice());

        final chunks = <Uint8List>[];
        final sub = inEp.stream(transferSize: 512).listen(chunks.add);
        final bare = inEp.submit(
          512,
        ); // bare submission (subscription refills submitted first — onListen is synchronous)
        // Pinning the derived id order: depth-2 refills first, bare submit
        // last — drift fails visibly instead of hanging on a script step.
        expect(fake.submissions.map((s) => s.transferId), [1, 2, 3]);
        fake.script([
          complete(1, data: [1]),
          complete(2, data: [2]),
          complete(fake.submissions.last.transferId, data: [9]),
        ]);
        await fake.idle();
        expect(chunks, [
          [1],
          [2],
        ]);
        expect((await bare).data, [9]);
        await sub.cancel();
      },
    );
  });
}
