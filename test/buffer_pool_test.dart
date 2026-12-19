// Buffer pool + lease-channel public-surface regression: the UsbBuffer
// state machine (ready/inFlight/dead, bytes stability), pool allocation
// (best-fit reuse, capacity == requested length, cross-endpoint use),
// lease IN (zero-copy delivery view, short-read view resize, streaming
// resubmit, aliasing rules), lease OUT (identical detection, explicit
// length capped at capacity, copy-in path), buffer-misuse completion-side
// simulation, zero-length in both directions, partialData always copied,
// bufferStats, the debug hint family, and the close leak report.
//
// Driven through the public API with the fake backend injected; the fake
// holds a real pool, so view/alias/resize behavior is real. Hint logs are
// asserted through the @visibleForTesting surface (no stderr capture).
import 'dart:ffi';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/buffer_pool.dart';
import 'package:dusb/src/debug_hints.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

DescriptorVector _vector(String name) =>
    loadDescriptorVectors().singleWhere((v) => v.name == name);

/// Bulk device (USB flash vector: interface 0, bulk IN 0x81 + bulk OUT
/// 0x02, mps 512).
FakeDevice _bulkDevice({int nativeKey = 1}) => fakeDeviceFromVector(
  _vector('golden-usb-flash-datatraveler-3.0'),
  nativeKey: nativeKey,
);

/// Boilerplate: open + claim + endpoint lookup; returns
/// (fake, handle, iface, IN, OUT).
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

/// Boilerplate: submit + a single-step script (transferId follows
/// submission order under the fake).
Future<UsbTransferInResult> _submitIn(
  FakeUsbBackend fake,
  UsbInEndpoint ep,
  int length,
  UsbBuffer buf,
  FakeStep step,
) {
  final future = ep.submit(length, buffer: buf);
  fake.script([step]);
  return future;
}

/// Forged buffer: a non-pool implementation must be rejected on the
/// completion side, same as a cross-handle buffer.
final class _ForgedBuffer extends UsbBuffer {
  @override
  Uint8List get bytes => throw UnimplementedError();
  @override
  int get capacity => 4096;
  @override
  void resetLength(int length) {}
  @override
  bool get isZeroCopy => false;
  @override
  void release() {}
}

/// The submission that reached the backend (by transferId) — the
/// assertion source for sent content/length.
FakeSubmission _sub(FakeUsbBackend fake, int id) =>
    fake.submissions.singleWhere((s) => s.transferId == id);

/// Grabs the three stats fields as strings (UsbBufferStats has no ==).
(String, String, String) _stats(UsbDeviceHandle h) => (
  '${h.bufferStats.leasedCount}',
  '${h.bufferStats.poolBytes}',
  '${h.bufferStats.freeSlots}',
);

void main() {
  setUp(() {
    resetBackend();
    resetDebugLogs();
  });
  tearDown(resetBackend);

  group('pool and state machine', () {
    test(
      'allocateBuffer dual entry: capacity ≡ requested length, bytes stability, initial view = capacity',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());

        final viaHandle = handle.allocateBuffer(1024);
        final viaEndpoint = inEp.allocateBuffer(512);
        expect(viaHandle.capacity, 1024);
        expect(
          viaHandle.bytes.length,
          1024,
          reason: 'initial view length = capacity',
        );
        expect(
          identical(viaHandle.bytes, viaHandle.bytes),
          isTrue,
          reason: 'bytes returns the same object within one ready state',
        );
        expect(viaEndpoint.capacity, 512);
        expect(
          viaHandle.isZeroCopy,
          isFalse,
          reason: 'fake capability flag defaults to false',
        );
        await handle.close();
      },
    );

    test(
      'isZeroCopy comes from the backend capability flag (the knob takes effect before open — the pool is assembled at open)',
      () async {
        final fake = FakeUsbBackend(devices: [_bulkDevice(nativeKey: 3)])
          ..bufferDmaDirect = true;
        debugBackend = fake;
        final handle = await (await listDevices()).single.open();
        expect(handle.allocateBuffer(64).isZeroCopy, isTrue);
        await handle.close();
      },
    );

    test(
      'bufferStats three fields: leased/returned/pool bytes never decrease + best-fit reuse',
      () async {
        final (_, handle, _, _, _) = await _open(_bulkDevice());

        expect(_stats(handle), ('0', '0', '0'));

        final a = handle.allocateBuffer(1024);
        expect(_stats(handle), ('1', '1024', '0'));

        a.release();
        expect(
          _stats(handle),
          ('0', '1024', '1'),
          reason:
              'release does not free memory — poolBytes never decreases (freeSlots counts returned slots)',
        );

        // Best-fit carve-out: reuses the 1024 slot with capacity == the new
        // requested length (physical slot size difference is unobservable).
        final b = handle.allocateBuffer(256);
        expect(b.capacity, 256);
        expect(_stats(handle), (
          '1',
          '1024',
          '0',
        ), reason: 'reuse does not grow pool bytes');

        // No satisfying slot -> fresh allocation.
        final c = handle.allocateBuffer(2048);
        expect(_stats(handle), ('2', '3072', '0'));
        b.release();
        c.release();
        expect(handle.bufferStats.freeSlots, 2);
        await handle.close();
      },
    );

    test(
      'allocateBuffer parameter domain: non-positive length rejected synchronously; StateError after close',
      () async {
        final (_, handle, _, _, _) = await _open(_bulkDevice());
        expect(() => handle.allocateBuffer(0), throwsRangeError);
        expect(() => handle.allocateBuffer(-8), throwsRangeError);
        await handle.close();
        expect(() => handle.allocateBuffer(64), throwsStateError);
        expect(() => handle.bufferStats, throwsStateError);
      },
    );

    test(
      'during inFlight, bytes / release / resetLength throw StateError synchronously; capacity does not throw',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        final future = inEp.submit(1024, buffer: buf);
        expect(() => buf.bytes, throwsStateError);
        expect(() => buf.release(), throwsStateError);
        expect(() => buf.resetLength(512), throwsStateError);
        expect(
          buf.capacity,
          1024,
          reason:
              'stable fact queries do not throw (only bytes/release are named)',
        );

        fake.script([
          complete(1, data: [1, 2, 3]),
        ]);
        await future;
        expect(
          buf.bytes.length,
          3,
          reason: 'back to ready after completion, bytes accessible',
        );
        await handle.close();
      },
    );

    test(
      'dead state: every member access throws StateError; pool memory valid until close',
      () async {
        final (_, handle, _, _, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);
        buf.bytes.setAll(0, [9, 9, 9]);
        final staleView = buf.bytes; // stale view alias taken before release
        buf.release();
        expect(() => buf.bytes, throwsStateError);
        expect(() => buf.capacity, throwsStateError);
        expect(() => buf.isZeroCopy, throwsStateError);
        expect(() => buf.resetLength(1), throwsStateError);
        expect(
          () => buf.release(),
          throwsStateError,
          reason:
              'a second release throws the same way (every member in dead state)',
        );

        // Memory not freed yet: the stale view stays readable and does not
        // crash (it reads old data).
        expect(staleView.sublist(0, 3), [9, 9, 9]);
        await handle.close();
      },
    );

    test(
      'resetLength: only legal in ready, rejects beyond capacity, restores the view',
      () async {
        final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        final r = await _submitIn(
          fake,
          inEp,
          1024,
          buf,
          complete(1, data: [1]),
        );
        expect(r.data.length, 1, reason: 'IN short-read re-layout');

        buf.resetLength(1024);
        expect(buf.bytes.length, 1024);
        expect(
          () => buf.resetLength(1025),
          throwsStateError,
          reason: 'beyond capacity (n ≤ capacity)',
        );
        expect(() => buf.resetLength(-1), throwsStateError);

        // Mixed-direction reuse: restore the view, write a frame, then send
        // a prefix with an explicit length.
        final frame = Uint8List.fromList(List.filled(300, 7));
        buf.bytes.setAll(0, frame);
        final sent = outEp.submit(buf.bytes, buffer: buf, length: 300);
        fake.script([complete(2, actualLength: 300)]);
        expect(await sent, 300);
        final sub = _sub(fake, 2);
        expect(sub.length, 300);
        expect(sub.buffer.asTypedList(300), frame);
        expect(
          debugHintLog,
          isEmpty,
          reason: 'length ≤ view length — no stale-tail hint',
        );
        await handle.close();
      },
    );

    test(
      'buffers cross endpoints: allocated via the handle owner entry, usable on any endpoint',
      () async {
        final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);
        buf.bytes.setAll(0, List.filled(512, 3));

        final sent = outEp.submit(buf.bytes, buffer: buf);
        fake.script([complete(1, actualLength: 512)]);
        await sent;

        final r = await _submitIn(
          fake,
          inEp,
          512,
          buf,
          complete(2, data: [5, 5, 5, 5]),
        );
        expect(r.data, [5, 5, 5, 5]);
        await handle.close();
      },
    );
  });

  group('lease IN', () {
    test(
      'zero-copy delivery: r.data is buf.bytes (identical), short-read re-layout, streaming resubmission with zero allocations',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        final r1 = await _submitIn(
          fake,
          inEp,
          1024,
          buf,
          complete(1, data: [1, 2, 3, 4]),
        );
        expect(r1.actualLength, 4);
        expect(
          identical(r1.data, buf.bytes),
          isTrue,
          reason: 'lease-channel IN is zero-copy — the view is the deliverable',
        );
        expect(r1.data, [1, 2, 3, 4]);

        // Streaming: resubmit with capacity, not the resized view length
        // (a short-packet view length is not an mps multiple and would be
        // rejected).
        final r2 = await _submitIn(
          fake,
          inEp,
          1024,
          buf,
          complete(2, data: [9]),
        );
        expect(r2.actualLength, 1);
        expect(identical(r2.data, buf.bytes), isTrue);
        expect(
          fake.submissions.where((s) => s.isIn).length,
          2,
          reason: 'the same buffer is recycled (zero allocation, zero copy)',
        );
        await handle.close();
      },
    );

    test(
      'aliasing rules: an old view reads new data across a resubmission without crashing; the saving ritual is fromList',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);

        final r1 = await _submitIn(
          fake,
          inEp,
          512,
          buf,
          complete(1, data: [1, 2, 3]),
        );
        final snapshot = Uint8List.fromList(r1.data); // the keep-ritual copy
        final staleAlias = r1.data;

        final r2 = await _submitIn(
          fake,
          inEp,
          512,
          buf,
          complete(2, data: [7, 7, 7, 7, 7, 7, 7]),
        );
        // Same backing memory: the stale alias (still length 3) reads the
        // new data within its length; the memory stays valid, no crash.
        expect(staleAlias, [7, 7, 7]);
        expect(r2.data, [7, 7, 7, 7, 7, 7, 7]);
        // The snapshot is unaffected by later submissions.
        expect(snapshot, [1, 2, 3]);
        await handle.close();
      },
    );

    test(
      'slot reuse after release: an old view reads the new tenant data',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final bufA = handle.allocateBuffer(512);
        final aliasA = bufA.bytes;
        final r1 = await _submitIn(
          fake,
          inEp,
          512,
          bufA,
          complete(1, data: [1]),
        );
        expect(r1.data, [1]);
        bufA.release();

        final bufB = handle.allocateBuffer(512); // best-fit reuses the slot
        final r2 = await _submitIn(
          fake,
          inEp,
          512,
          bufB,
          complete(2, data: [8, 8]),
        );
        expect(aliasA.sublist(0, 2), [
          8,
          8,
        ], reason: 'the old view reads the new tenant data (no crash)');
        expect(r2.data, [8, 8]);
        bufB.release();
        await handle.close();
      },
    );

    test(
      'IN completes with zero bytes: view re-laid out to 0, buffer back to ready',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);
        final r = await _submitIn(
          fake,
          inEp,
          512,
          buf,
          complete(1),
        ); // zero-length success
        expect(r.actualLength, 0);
        expect(buf.bytes.length, 0);
        await handle.close();
      },
    );

    test(
      'insufficient capacity: length > capacity settles as InvalidTransfer, buffer state unchanged',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);
        await expectLater(
          inEp.submit(1024, buffer: buf),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        expect(inEp.pending, 0, reason: 'simulated completion takes no slot');
        expect(
          buf.bytes.length,
          512,
          reason: 'buffer still ready, state unchanged',
        );
        await handle.close();
      },
    );

    test(
      'failure path: partialData is always a copy, view not re-laid out, buffer back to ready',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        final future = inEp.submit(1024, buffer: buf);
        fake.script([
          failWith(1, BackendTransferError.stall, partialData: [4, 5, 6]),
        ]);
        late final UsbStallException err;
        try {
          await future;
          fail('expected stall failure');
        } on UsbStallException catch (e) {
          err = e;
        }
        final partial = err.partialData!;
        expect(partial, [4, 5, 6]);
        expect(
          buf.bytes.length,
          1024,
          reason: 'failure does not re-layout the view',
        );

        // Always copied: the exception carries an owned copy, so
        // partialData is unchanged after a resubmit overwrites pool memory.
        final r2 = await _submitIn(
          fake,
          inEp,
          1024,
          buf,
          complete(2, data: [9, 9, 9, 9]),
        );
        expect(partial, [4, 5, 6]);
        expect(r2.data, [9, 9, 9, 9]);
        await handle.close();
      },
    );
  });

  group('lease OUT', () {
    test(
      'identical default: zero copy, sends the whole view (frame + unwritten stale tail — the explicit length is the defense)',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);
        final frame = Uint8List.fromList(List.filled(200, 0xAB));
        buf.bytes.setAll(
          0,
          frame,
        ); // only the first 200 written; view is still full-capacity 512

        final sent = outEp.submit(buf.bytes, buffer: buf);
        fake.script([complete(1, actualLength: 512)]);
        expect(await sent, 512);
        final sub = _sub(fake, 1);
        expect(
          sub.length,
          512,
          reason:
              'default sent length = current view length (do not guess by bytes written)',
        );
        expect(
          sub.buffer.asTypedList(200),
          frame,
          reason: 'the prefix is the written frame',
        );
        expect(
          debugHintLog,
          isEmpty,
          reason: 'the identical path raises no copy-in hint',
        );
        await handle.close();
      },
    );

    test(
      'identical + explicit length: sends the prefix; cap = capacity',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);
        buf.bytes.setAll(0, List.filled(1024, 0xCD));

        final sent = outEp.submit(buf.bytes, buffer: buf, length: 300);
        fake.script([complete(1, actualLength: 300)]);
        expect(await sent, 300);
        final sub = _sub(fake, 1);
        expect(sub.length, 300);
        expect(
          sub.buffer.asTypedList(300),
          Uint8List.fromList(List.filled(300, 0xCD)),
        );

        // Over the limit: the cap is capacity, not the view length.
        await expectLater(
          outEp.submit(buf.bytes, buffer: buf, length: 1025),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        await handle.close();
      },
    );

    test('identical + explicit length == capacity exact boundary', () async {
      // The == point between 300 (< capacity) and 1025 (> capacity,
      // rejected): exactly this value flips when a boundary comparison
      // slips between < and <=. The IN side already covers == capacity
      // (the streaming resubmit); this pins the OUT side.
      final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(1024);
      buf.bytes.setAll(0, List.filled(1024, 0xEE));

      final sent = outEp.submit(buf.bytes, buffer: buf, length: 1024);
      fake.script([complete(1, actualLength: 1024)]);
      expect(await sent, 1024);
      expect(_sub(fake, 1).length, 1024);
      await handle.close();
    });

    test(
      'ABANDONED reaping: without awaiting the transfer future, the buffer must return to ready after the script completes'
      'after the script step lands',
      () async {
        // Mechanism clause: with no listener attached after submit (the
        // ABANDONED shape), the completion callback alone must advance the
        // buffer state — preventing pool slots from being stuck inFlight.
        // Every earlier lease case awaited the Future before checking state.
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);

        // ABANDONED shape: no await, no then/catch — the completion
        // callback is the sole driver of the buffer state transition.
        // ignore: unawaited_futures
        inEp.submit(512, buffer: buf);
        fake.script([
          complete(1, data: [1, 2, 3]),
        ]);
        await fake.idle();
        // After the callback: the buffer is back to ready (readable,
        // releasable) and not stuck inFlight.
        expect(buf.bytes, isNotNull, reason: 'bytes readable in ready state');
        expect(
          () => buf.release(),
          returnsNormally,
          reason: 'returnable in ready state',
        );
        expect(
          handle.bufferStats.leasedCount,
          0,
          reason: 'reaping complete — nothing lingers in flight',
        );
        await handle.close();
      },
    );

    test(
      'identical explicit length beyond the current view length (≤ capacity): sent + one-shot stale-tail hint',
      () async {
        final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        // The IN short read resizes the view down to 3.
        final r = await _submitIn(
          fake,
          inEp,
          1024,
          buf,
          complete(1, data: [1, 2, 3]),
        );
        expect(r.data.length, 3);

        final sent = outEp.submit(buf.bytes, buffer: buf, length: 512);
        fake.script([complete(2, actualLength: 512)]);
        expect(
          await sent,
          512,
          reason: '≤ capacity is legal — bytes outside the view are stale data',
        );
        expect(debugHintLog, [
          'stale-tail',
        ], reason: 'the one-shot hint has fired');

        // A second submission of the same shape does not hint again
        // (one-shot).
        final again = outEp.submit(buf.bytes, buffer: buf, length: 512);
        fake.script([complete(3, actualLength: 512)]);
        await again;
        expect(debugHintLog, ['stale-tail']);
        await handle.close();
      },
    );

    test(
      'non-identical: copy-in path (sent length = data.length) + one-shot downgrade hint',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);
        final data = Uint8List.fromList(List.filled(100, 0x5A));

        final sent = outEp.submit(data, buffer: buf);
        fake.script([complete(1, actualLength: 100)]);
        expect(await sent, 100);
        final sub = _sub(fake, 1);
        expect(sub.length, 100);
        expect(
          sub.buffer.asTypedList(100),
          data,
          reason: 'data has been copied into pool memory',
        );
        expect(debugHintLog, ['non-identical-copy']);

        final data2 = Uint8List.fromList(List.filled(50, 1));
        final sent2 = outEp.submit(data2, buffer: buf);
        fake.script([complete(2, actualLength: 50)]);
        await sent2;
        expect(debugHintLog, [
          'non-identical-copy',
        ], reason: 'one-shot — no repeated hint');
        await handle.close();
      },
    );

    test(
      'non-identical + explicit length: sends the data prefix; rejects beyond data.length',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);
        final data = Uint8List.fromList(List.filled(400, 0x77));

        final sent = outEp.submit(data, buffer: buf, length: 250);
        fake.script([complete(1, actualLength: 250)]);
        expect(await sent, 250);
        final sub = _sub(fake, 1);
        expect(sub.length, 250);
        expect(sub.buffer.asTypedList(250), data.sublist(0, 250));

        await expectLater(
          outEp.submit(data, buffer: buf, length: 401),
          throwsA(isA<UsbInvalidTransferException>()),
          reason: 'copy-in path cap = data.length',
        );
        await handle.close();
      },
    );

    test(
      'non-identical insufficient capacity: data.length > capacity rejected',
      () async {
        final (_, handle, _, _, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(256);
        await expectLater(
          outEp.submit(Uint8List(300), buffer: buf),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        expect(buf.bytes.length, 256, reason: 'buffer state unchanged');
        await handle.close();
      },
    );

    test(
      'copy point: modifying data after submit returns does not affect the transfer (both the default and copy-in paths)',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

        // Default channel.
        final data1 = Uint8List.fromList(List.filled(64, 1));
        final f1 = outEp.submit(data1);
        data1.fillRange(0, 64, 9); // mutated after submit
        // Copy-in path.
        final buf = handle.allocateBuffer(128);
        final data2 = Uint8List.fromList(List.filled(64, 2));
        final f2 = outEp.submit(data2, buffer: buf);
        data2.fillRange(0, 64, 9);

        expect(
          _sub(fake, 1).buffer.asTypedList(64),
          Uint8List.fromList(List.filled(64, 1)),
        );
        expect(
          _sub(fake, 2).buffer.asTypedList(64),
          Uint8List.fromList(List.filled(64, 2)),
        );
        fake.script([
          complete(1, actualLength: 64),
          complete(2, actualLength: 64),
        ]);
        await f1;
        await f2;
        await handle.close();
      },
    );

    test(
      'zero-length both directions: length: 0 / empty-view identical are both rejected',
      () async {
        final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);

        await expectLater(
          outEp.submit(Uint8List(1), buffer: buf, length: 0),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        // IN completes with zero bytes -> view length 0 -> an identical
        // default submission would be a zero-length send.
        final r = await _submitIn(fake, inEp, 512, buf, complete(1));
        expect(r.actualLength, 0);
        await expectLater(
          outEp.submit(buf.bytes, buffer: buf),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        await handle.close();
      },
    );
  });

  group('buffer misuse simulated on the completion side', () {
    test(
      'resubmitting an in-flight buffer: InvalidTransfer, the original transfer is unaffected',
      () async {
        final (fake, handle, _, inEp, outEp) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(1024);

        final future = inEp.submit(1024, buffer: buf);
        await expectLater(
          // While in flight, buf.bytes belongs to the library, not the
          // user — so trigger the misuse check via the copy-in path with
          // independent data (the isReady check runs before the copy and
          // never touches the slot).
          outEp.submit(Uint8List.fromList([1]), buffer: buf),
          throwsA(isA<UsbInvalidTransferException>()),
          reason:
              'an in-flight resubmission of the same buffer across endpoints is rejected the same way',
        );
        fake.script([
          complete(1, data: [6]),
        ]);
        expect((await future).data, [
          6,
        ], reason: 'the original transfer delivers as usual');
        await handle.close();
      },
    );

    test('submitting a dead buffer: InvalidTransfer', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());
      final buf = handle.allocateBuffer(512);
      buf.release();
      await expectLater(
        inEp.submit(512, buffer: buf),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      await handle.close();
    });

    test('cross-handle buffer: InvalidTransfer', () async {
      final fake = FakeUsbBackend(
        devices: [_bulkDevice(nativeKey: 1), _bulkDevice(nativeKey: 2)],
      );
      debugBackend = fake;
      final devices = await listDevices();
      final handleA = await devices[0].open();
      final handleB = await devices[1].open();
      final ifaceB = await handleB.claimInterface(0);
      final inEpB = ifaceB.endpoint(0x81) as UsbInEndpoint;

      final foreign = handleA.allocateBuffer(512);
      await expectLater(
        inEpB.submit(512, buffer: foreign),
        throwsA(isA<UsbInvalidTransferException>()),
      );
      expect(
        foreign.bytes.length,
        512,
        reason: 'handle A buffer state unchanged',
      );
      await handleA.close();
      await handleB.close();
    });

    test(
      'forged buffer object (not a pool implementation): rejected like the cross-handle case',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());
        await expectLater(
          inEp.submit(512, buffer: _ForgedBuffer()),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        await handle.close();
      },
    );

    test(
      'synchronous one-shot hint for parameter-misuse simulated completions',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);

        await expectLater(
          inEp.submit(1024, buffer: buf),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        expect(debugHintLog, ['invalid-transfer-param']);
        // One-shot: a later misuse (zero-length IN) adds no further hint.
        await expectLater(
          inEp.submit(0),
          throwsA(isA<UsbInvalidTransferException>()),
        );
        expect(debugHintLog, ['invalid-transfer-param']);
        await handle.close();
      },
    );
  });

  group('close / release teardown (settlement order)', () {
    test(
      'in-flight lease transfers settle first (Cancelled), then the pool is reclaimed — buffer frozen',
      () async {
        final (_, handle, _, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);

        final future = inEp.submit(512, buffer: buf);
        final settled = <String>[];
        future.then(
          (_) => settled.add('ok'),
          onError: (_) => settled.add('err'),
        );
        await handle.close();
        expect(
          settled,
          ['err'],
          reason:
              'when the close future completes, in-flight transfers have already settled (step 1 precedes step 2 pool reclaim)',
        );
        await expectLater(
          future,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        // The pool was reclaimed by close: buffer member access now throws
        // a synchronous StateError.
        expect(() => buf.bytes, throwsStateError);
      },
    );

    test('Debug leak report: unreturned count + total capacity', () async {
      final (_, handle, _, _, _) = await _open(_bulkDevice());
      handle.allocateBuffer(512); // never released
      handle.allocateBuffer(256).release(); // released ones are not counted

      expect(debugCloseLeakReports, isEmpty);
      await handle.close();
      expect(debugCloseLeakReports, [
        'close-leak:1:512',
      ], reason: '1 unreturned, total capacity 512 bytes');
    });

    test('close with everything returned: no leak report', () async {
      final (_, handle, _, _, _) = await _open(_bulkDevice());
      handle.allocateBuffer(512).release();
      await handle.close();
      expect(debugCloseLeakReports, isEmpty);
    });

    test(
      'interface release: in-flight leases settle as Cancelled, buffers return to ready, pool not reclaimed',
      () async {
        final (_, handle, iface, inEp, _) = await _open(_bulkDevice());
        final buf = handle.allocateBuffer(512);

        final future = inEp.submit(512, buffer: buf);
        // Attach the assertion first (an error completing before the
        // listener is an unhandled async error — inherent to Dart).
        final check = expectLater(
          future,
          throwsA(isA<UsbTransferCancelledException>()),
        );
        await iface.release();
        await check;
        expect(
          buf.bytes.length,
          512,
          reason: 'reaping complete — buffer back to ready',
        );
        // The pool lives with the handle: allocation via the handle still
        // works after the interface is gone.
        expect(handle.allocateBuffer(64).capacity, 64);
        await handle.close();
      },
    );
  });

  group(
    'pool slot allocator injection (library-core half of the Linux mmap DMA region)',
    () {
      // Directly constructed pool (the backend injection side goes through
      // LinuxDeviceHandle and is covered by hardware runs; here we pin the
      // BufferPool contract: factory consumption, dispose lifecycle,
      // best-fit reuse applying to factory slots, and an unchanged default
      // calloc path).
      test(
        'injected factory: the first lease goes through the factory, reclaim disposes slot by slot, best-fit reuse bypasses the factory',
        () {
          var allocated = <int>[];
          var disposed = <int>[];
          final pool = BufferPool(
            zeroCopy: true,
            slotFactory: (length) {
              allocated.add(length);
              final p = calloc<Uint8>(length);
              return PoolSlot(
                p,
                length,
                dispose: () {
                  disposed.add(length);
                  calloc.free(p);
                },
              );
            },
          );
          final a = pool.allocate(100);
          final b = pool.allocate(50);
          expect(allocated, [
            100,
            50,
          ], reason: 'each first lease goes through the factory once');
          a.release();
          final c = pool.allocate(80);
          expect(
            allocated,
            [100, 50],
            reason:
                'best-fit reuses the 100 slot truncated for the lease, no new allocation',
          );
          expect(c.capacity, 80);
          expect(
            pool.stats.poolBytes,
            150,
            reason:
                'reuse does not grow pool bytes (gauge = sum of requested lengths)',
          );
          b.release();
          c.release();
          pool.reclaim();
          expect(
            disposed,
            [100, 50],
            reason:
                'reclaim disposes every physical slot one by one — order = first-lease allocation order (_slots), independent of the return order',
          );
        },
      );

      test(
        'injected factory throws: allocate propagates synchronously, the pool keeps no half-open slots',
        () {
          final pool = BufferPool(
            zeroCopy: true,
            slotFactory: (length) => throw UsbUnknownException('mmap ENOMEM'),
          );
          expect(
            () => pool.allocate(64),
            throwsA(isA<UsbUnknownException>()),
            reason:
                'backend mmap failure propagates as-is — no silent malloc downgrade',
          );
          expect(
            pool.stats.poolBytes,
            0,
            reason: 'failure leaves no half-open slots',
          );
          expect(pool.stats.freeSlots, 0);
        },
      );

      test('default path (null factory) = calloc slots, behavior unchanged', () {
        final pool = BufferPool(zeroCopy: false);
        final a = pool.allocate(64);
        expect(a.capacity, 64);
        a.release();
        final b = pool.allocate(64);
        b.release();
        pool.reclaim(); // passes as long as the calloc.free path does not throw
        expect(pool.closed, isTrue);
      });
    },
  );

  group('default-channel staging pooling (internal slot borrowing)', () {
    // Guard surface: slot return on all three completion paths (freeSlots
    // recovering), convenience read/write results being owned copies
    // rather than pool aliases, and ENOMEM fallback injection. The fake's
    // pool uses calloc slots; behavioral equivalence is carried by the
    // existing suite staying green (pooling must not change default-channel
    // transfer semantics) — this group pins the pooling-specific
    // lifecycle and stats semantics.
    test(
      'convenience read: returned on the completion path + owned copy is not a pool alias + stats gauge',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.read(512);
        // In flight: the internal slot is borrowed (freeSlots 0) but not
        // counted in leasedCount — stats count only user leases, so
        // internal slots never pollute leak accounting.
        expect(
          handle.bufferStats.leasedCount,
          0,
          reason: 'internally borrowed slots do not enter _leased',
        );
        expect(handle.bufferStats.freeSlots, 0);
        expect(
          handle.bufferStats.poolBytes,
          512,
          reason: 'internal slots still count toward pool bytes',
        );

        fake.script([
          complete(1, data: [1, 2, 3, 4]),
        ]);
        final data = await future;
        expect(data, [1, 2, 3, 4]);
        // Returned on completion (after settle and the copy-out): the slot
        // goes back to the free-list; poolBytes not dropping is the pool's
        // standing semantics.
        expect(
          handle.bufferStats.freeSlots,
          1,
          reason: 'returned on the completion path',
        );
        expect(handle.bufferStats.poolBytes, 512);

        // Owned copy, not a pool alias: rewriting the staging memory the
        // backend received (= pool slot memory) leaves the delivered data
        // unchanged — the "owned copy, exactly once" deliverable is a copy,
        // not a view.
        final sub = _sub(fake, 1);
        sub.buffer.asTypedList(4).setAll(0, [9, 9, 9, 9]);
        expect(data, [1, 2, 3, 4]);
        await handle.close();
      },
    );

    test(
      'convenience write: internal slot borrowing + copy point = synchronous submit section',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());
        final payload = Uint8List.fromList(List.filled(512, 0xAB));

        final future = outEp.write(payload);
        // Copy-timing contract: mutating the source after submit returns
        // must not affect the staging the backend received.
        payload.setAll(0, List.filled(512, 0xFF));
        final sub = _sub(fake, 1);
        expect(sub.buffer.asTypedList(sub.length), List.filled(512, 0xAB));

        fake.script([complete(1, actualLength: 512)]);
        expect(await future, 512);
        expect(
          handle.bufferStats.freeSlots,
          1,
          reason: 'returned on the completion path (OUT like IN)',
        );
        await handle.close();
      },
    );

    test(
      'timeout path: the slot is returned at settle (not early — the buffer is still held before the kernel completion)',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.read(
          512,
          timeout: const Duration(milliseconds: 30),
        );
        expect(
          handle.bufferStats.freeSlots,
          0,
          reason: 'not returned while in flight',
        );
        await expectLater(future, throwsA(isA<UsbTimeoutException>()));
        expect(
          handle.bufferStats.freeSlots,
          1,
          reason:
              'timeout settlement (cancelled completion) and completion both pass through settle — single return point',
        );
        await handle.close();
      },
    );

    test('cancelAll path: the slot is returned at settle', () async {
      final (_, handle, _, inEp, _) = await _open(_bulkDevice());

      final future = inEp.read(512); // no scripted step -> waits for cancel
      final cancelling = inEp.cancelAll();
      await expectLater(future, throwsA(isA<UsbTransferCancelledException>()));
      await cancelling;
      expect(
        handle.bufferStats.freeSlots,
        1,
        reason: 'the cancel path also passes through settle',
      );
      await handle.close();
    });

    test(
      'ZLP: the 1-byte dummy buffer stays a bare calloc (zero-length does not enter the pool)',
      () async {
        final (fake, handle, _, _, outEp) = await _open(_bulkDevice());

        final future = outEp.submitZlp();
        fake.script([complete(1, actualLength: 0)]);
        await future;
        expect(
          handle.bufferStats.poolBytes,
          0,
          reason: 'ZLP borrows no slot and grows the pool',
        );
        await handle.close();
      },
    );

    test(
      'internal slots share the free-list with user leases: best-fit reuse',
      () async {
        final (fake, handle, _, inEp, _) = await _open(_bulkDevice());

        final future = inEp.read(512);
        fake.script([
          complete(1, data: [1, 2, 3, 4]),
        ]);
        await future;
        expect(handle.bufferStats.freeSlots, 1);

        // A returned internal slot can be reused by a user lease (physical
        // slot difference is unobservable) — no fresh allocation
        // (poolBytes unchanged).
        final lease = handle.allocateBuffer(256);
        expect(lease.capacity, 256);
        expect(
          handle.bufferStats.poolBytes,
          512,
          reason: 'reuses the slot returned by the internal slot',
        );
        expect(handle.bufferStats.freeSlots, 0);
        lease.release();
        await handle.close();
      },
    );

    test(
      'ENOMEM fallback injection: slot factory throws → the convenience layer keeps working, user leases propagate the error',
      () async {
        final fake = FakeUsbBackend(devices: [_bulkDevice(nativeKey: 7)])
          ..slotFactoryOverride = (length) =>
              throw UsbUnknownException('mmap ENOMEM');
        debugBackend = fake;
        final handle = await (await listDevices()).single.open();

        // User-lease semantics unchanged: a first-rent factory failure
        // propagates verbatim — no silent fallback.
        expect(
          () => handle.allocateBuffer(64),
          throwsA(isA<UsbUnknownException>()),
        );

        // Internal borrowing falls back to calloc: the convenience layer
        // keeps completing transfers — a performance feature must not add
        // new failure paths (nusb's Endpoint::allocate swallowing mmap Err
        // is the same shape).
        final iface = await handle.claimInterface(0);
        final inEp = iface.endpoint(0x81) as UsbInEndpoint;
        final future = inEp.read(512);
        fake.script([
          complete(1, data: [5, 6, 7, 8]),
        ]);
        expect(await future, [5, 6, 7, 8]);
        expect(
          handle.bufferStats.poolBytes,
          512,
          reason: 'fallback slots still enter the pool',
        );
        expect(handle.bufferStats.freeSlots, 1);
        await handle.close();
      },
    );

    test(
      'borrowStaging unit: ENOMEM fallback does not propagate, fallback slots uniformly disposed at reclaim',
      () {
        final pool = BufferPool(
          zeroCopy: true,
          slotFactory: (length) => throw UsbUnknownException('mmap ENOMEM'),
        );
        final slot = pool.borrowStaging(64);
        expect(
          slot.pointer,
          isNotNull,
          reason: 'calloc fallback — allocation succeeds',
        );
        expect(pool.stats.poolBytes, 64);
        expect(
          pool.stats.leasedCount,
          0,
          reason: 'internal slots are not counted (same gauge as above)',
        );
        slot.returnToPool();
        expect(pool.stats.freeSlots, 1);
        // The fallback slot is reused once, returned, and disposed by
        // reclaim (passes as long as calloc.free does not throw).
        final again = pool.borrowStaging(32);
        again.returnToPool();
        pool.reclaim();
        expect(pool.closed, isTrue);
      },
    );
  });
}
