// macOS control-transfer buffer ownership regressions: release at all
// three exits, the "record alive <=> buffer alive" invariant, and the
// keyed attach/detach of the best-effort finalizer. Pure Dart layer (no
// dylib touched — macos_backend.dart top-level bindings are lazily
// evaluated, and the finalizer attach point lives in the real submit
// section, which a direct registerControl call never reaches), so this
// runs in CI on all platforms.
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:dusb/src/backend/macos/iokit_c.dart'
    show kIOReturnSuccess, kIOReturnUnderrun, kIOUSBPipeStalled;
import 'package:dusb/src/backend/macos/macos_backend.dart';
import 'package:dusb/src/backend/macos/macos_device_handle.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  late MacOsBackend backend;
  late MacOsDeviceHandle handle;

  setUp(() {
    backend = MacOsBackend();
    // Fake vector: the FFI wrapper only wraps a dummy address pointer and
    // the test surface never touches the vtable (no system calls at all —
    // this test only exercises the registerControl / dispatch surface and
    // issues no control-plane requests).
    handle = MacOsDeviceHandle.create(
      backend: backend,
      registryId: 0x9001,
      deviceRawAddress: 1,
      props: const {},
      openedExclusive: false,
    );
  });
  tearDown(() => backend.dispose());

  group(
    'three-exit release (record destroyed ⇔ buffer released — single-point invariant)',
    () {
      test(
        'exit 1 real completion: copy-out before release, destruction releases (bytes < length)',
        () {
          final data = calloc<Uint8>(8);
          data.asTypedList(8).setAll(0, [1, 2, 3, 4, 5, 6, 7, 8]);
          int? gotKr;
          int? gotLen;
          Uint8List? gotData;
          Object? gotError;
          final key = backend.registerControl(handle, data, 8, true, (
            kr,
            lenDone,
            d,
            error,
          ) {
            gotKr = kr;
            gotLen = lenDone;
            gotData = d;
            gotError = error;
          });
          final rec = backend.pendingControlForTesting[key]!;
          expect(
            rec.released,
            isFalse,
            reason: 'in flight: record and buffer both alive',
          );

          backend.dispatchCompletionForTesting(
            kControlRefconBase + key,
            kIOReturnSuccess,
            4,
          );
          expect(
            backend.pendingControlForTesting.containsKey(key),
            isFalse,
            reason: 'record destroyed (out of the ledger) — record unreachable',
          );
          expect(
            rec.released,
            isTrue,
            reason: 'buffer released on destruction — buffer unreachable',
          );
          expect(gotKr, kIOReturnSuccess);
          expect(gotLen, 4);
          // Copied-out data is correct. The "copy before release" ordering is
          // guaranteed structurally by the dispatch section (inside
          // _dispatchCompletion: copy -> release -> deliver), not verifiable
          // by an assertion — this pins both end states (data correct +
          // released); a dangling read would mean structural breakage.
          expect(gotData, [1, 2, 3, 4]);
          expect(gotError, isNull);
        },
      );

      test(
        'exit 1 real-completion direction / clamp surface: bytes > length clamped to the boundary, OUT copies nothing',
        () {
          // IN over-read clamp: when lenDone exceeds wLength the copy-out is
          // clamped to length (the clamp is the only line of defense keeping
          // asTypedList(n) from reading past the 8-byte allocation).
          final inBuf = calloc<Uint8>(8);
          inBuf.asTypedList(8).setAll(0, [1, 2, 3, 4, 5, 6, 7, 8]);
          Uint8List? inData;
          final inKey = backend.registerControl(
            handle,
            inBuf,
            8,
            true,
            (_, _, d, _) => inData = d,
          );
          final inRec = backend.pendingControlForTesting[inKey]!;
          backend.dispatchCompletionForTesting(
            kControlRefconBase + inKey,
            kIOReturnUnderrun,
            12,
          );
          expect(backend.pendingControlForTesting.containsKey(inKey), isFalse);
          expect(
            inRec.released,
            isTrue,
            reason: 'Underrun exit: destruction releases',
          );
          expect(
            inData,
            isNotNull,
            reason:
                'Underrun counts as success (a short read is not a failure)',
          );
          expect(
            inData!.length,
            8,
            reason:
                'IN over-read clamp: copy-out truncated to the wLength boundary',
          );
          expect(inData, [
            1,
            2,
            3,
            4,
            5,
            6,
            7,
            8,
          ], reason: 'clamp copy-out content correct');

          // OUT: no copy-out surface (onResult's data is always null);
          // destruction still releases.
          final outBuf = calloc<Uint8>(4);
          Uint8List? outData;
          final outKey = backend.registerControl(
            handle,
            outBuf,
            4,
            false,
            (_, _, d, _) => outData = d,
          );
          final outRec = backend.pendingControlForTesting[outKey]!;
          backend.dispatchCompletionForTesting(
            kControlRefconBase + outKey,
            kIOReturnSuccess,
            4,
          );
          expect(outData, isNull);
          expect(backend.pendingControlForTesting.containsKey(outKey), isFalse);
          expect(
            outRec.released,
            isTrue,
            reason: 'OUT exit: destruction releases',
          );
        },
      );

      test(
        'exit 2 synthesized completion: destruction releases synchronously, error delivered asynchronously, late real callback dropped',
        () async {
          // Bystander record (another handle): the false branch of
          // finalizeControl's handle predicate — the batch synthesized
          // completion only sweeps matching records; non-matching ones (and
          // their buffers) must stay alive. Cleaned up at the end.
          final otherHandle = MacOsDeviceHandle.create(
            backend: backend,
            registryId: 0x9002,
            deviceRawAddress: 2,
            props: const {},
            openedExclusive: false,
          );
          final bystanderBuf = calloc<Uint8>(4);
          final bystanderKey = backend.registerControl(
            otherHandle,
            bystanderBuf,
            4,
            false,
            (_, _, _, _) {},
          );
          final bystanderRec = backend.pendingControlForTesting[bystanderKey]!;

          final data = calloc<Uint8>(4);
          var called = false;
          int? gotKr;
          int? gotLen;
          Object? gotError;
          Uint8List? gotData;
          final key = backend.registerControl(handle, data, 4, true, (
            kr,
            lenDone,
            d,
            error,
          ) {
            called = true;
            gotKr = kr;
            gotLen = lenDone;
            gotError = error;
            gotData = d;
          });
          final rec = backend.pendingControlForTesting[key]!;

          backend.finalizeControl(
            (h) => identical(h, handle),
            UsbTransferCancelledException('dusb: test synthesized completion'),
          );
          expect(
            backend.pendingControlForTesting.containsKey(key),
            isFalse,
            reason: 'record destroyed',
          );
          expect(
            rec.released,
            isTrue,
            reason:
                'buffer released synchronously with destruction (not waiting for delivery)',
          );
          expect(
            called,
            isFalse,
            reason:
                'contract: no callback inside the synchronous section of the primitive',
          );
          expect(
            backend.pendingControlForTesting.containsKey(bystanderKey),
            isTrue,
            reason:
                'criterion false branch: non-matching records survive (the selective sweep spares other handles)',
          );
          expect(
            bystanderRec.released,
            isFalse,
            reason: 'record alive ⇒ buffer alive',
          );

          await pumpEventQueue();
          expect(called, isTrue);
          expect(
            gotKr,
            isNull,
            reason: 'synthesized completion payload = (null, 0, null, error)',
          );
          expect(
            gotLen,
            0,
            reason: 'synthesized completion payload lenDone component = 0',
          );
          expect(gotError, isA<UsbTransferCancelledException>());
          expect(
            gotData,
            isNull,
            reason: 'synthesized completion has no data face',
          );

          // A late real callback (the record was already reaped by the
          // synthesized completion) is silently dropped — it must not
          // dereference the freed buffer nor deliver a second time (a real
          // completion payload must not overwrite the settled outcome).
          backend.dispatchCompletionForTesting(
            kControlRefconBase + key,
            kIOReturnSuccess,
            2,
          );
          expect(
            gotKr,
            isNull,
            reason:
                'late real callback dropped, real completion payload not delivered',
          );
          expect(
            gotLen,
            0,
            reason:
                'late real callback did not flip lenDone (not delivered means not rewritten)',
          );

          // Bystander record cleanup (removeControl destroys and releases).
          backend.removeControl(bystanderKey);
          expect(bystanderRec.released, isTrue);
        },
      );

      test(
        'exit 3 submit-failure removeControl: destruction releases, late real callback dropped',
        () {
          final data = calloc<Uint8>(2);
          var called = false;
          final key = backend.registerControl(
            handle,
            data,
            2,
            false,
            (_, _, _, _) => called = true,
          );
          final rec = backend.pendingControlForTesting[key]!;

          backend.removeControl(key);
          expect(
            backend.pendingControlForTesting.containsKey(key),
            isFalse,
            reason:
                'record destroyed (the Future is settled by the submitter throwing; the record must not linger)',
          );
          expect(
            rec.released,
            isTrue,
            reason:
                'the kernel never accepted it — destruction release is unconditionally safe',
          );

          backend.dispatchCompletionForTesting(
            kControlRefconBase + key,
            kIOUSBPipeStalled,
            0,
          );
          expect(
            called,
            isFalse,
            reason: 'late real callback silently dropped',
          );
        },
      );
    },
  );

  group(
    'weak-fallback keyed attach (the detach separation key must be handed out with the attach)',
    () {
      test(
        'attach sets the flag → destruction clears it; never-attached records stay clear',
        () {
          // Did not go through the real submit section (direct
          // registerControl) — no attach.
          final raw = calloc<Uint8>(4);
          final k1 = backend.registerControl(
            handle,
            raw,
            4,
            true,
            (_, _, _, _) {},
          );
          final rec1 = backend.pendingControlForTesting[k1]!;
          expect(
            rec1.finalizerAttached,
            isFalse,
            reason: 'the attach point is in the real submit section',
          );
          backend.removeControl(k1); // destroy + release (no detach surface)
          expect(rec1.released, isTrue);

          // Attached in the real submit section (keyed) -> detached at
          // destruction.
          final buf = calloc<Uint8>(4);
          final k2 = backend.registerControl(
            handle,
            buf,
            4,
            true,
            (_, _, _, _) {},
          );
          backend.attachControlBufferFinalizer(k2);
          final rec2 = backend.pendingControlForTesting[k2]!;
          expect(
            rec2.finalizerAttached,
            isTrue,
            reason: 'keyed attach sets the flag',
          );
          // Idempotent: re-attaching is a no-op.
          backend.attachControlBufferFinalizer(k2);

          backend.dispatchCompletionForTesting(
            kControlRefconBase + k2,
            kIOReturnSuccess,
            0,
          );
          expect(rec2.released, isTrue);
          expect(
            rec2.finalizerAttached,
            isFalse,
            reason:
                'detached by separation key at destruction (double-free prevention)',
          );
        },
      );
    },
  );
}
