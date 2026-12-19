// Regression tests for the owning-side state machine of the Linux
// control-plane helper: guards, the teardown sweep, the dispose
// mutual-exclusion protocol, the invalidation in-flight flag, and the
// Linux-specific deferred-reap path.
//
// The control-plane channel is injected as a script through the
// LinuxBackend constructor, so no control-plane FFI symbol is resolved
// (top-level FFI bindings are lazy) — the same cross-platform premise as
// linux_sysfs_test.dart. Unlike the macOS counterpart there is no
// event-source pump surface on Linux handles, so all three platforms run
// these tests in CI. The real helper chain (open/claim/reset/setConfig/
// clearHalt ioctl sequences) belongs to hardware-verification runs.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dusb/src/backend.dart'
    show BackendDeviceHandle, BackendDeviceId;
import 'package:dusb/src/backend/linux/linux_backend.dart';
import 'package:dusb/src/backend/linux/linux_control_plane.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

/// Scripted control-plane channel: records calls and answers each one
/// from a per-call reply (pre-scripted, or null = manual gate).
final class _ScriptedPlane implements LinuxControlPlane {
  final List<LinuxControlCall> calls = [];
  final List<Completer<LinuxControlResult>> _completers = [];

  /// Per-call scripted replies aligned with call order: null marks a
  /// manual gate advanced by [completeCall] (how in-flight windows are
  /// constructed).
  final List<LinuxControlResult?> script = [];

  /// Override reply for ControlClose (default null auto-answers
  /// ControlVoidDone) — the entry point for constructing teardown failures
  /// (both notExecuted branches).
  LinuxControlResult? closeReply;

  bool disposed = false;

  @override
  Future<LinuxControlResult> call(LinuxControlCall call) {
    calls.add(call);
    final completer = Completer<LinuxControlResult>();
    _completers.add(completer);
    // Teardown-family calls (the FFI half of release/close) are
    // fire-and-forget — errors are ignored by the caller, so an
    // auto-answer suffices (no script slot consumed).
    if (call is ControlReleaseInterface || call is ControlClose) {
      completer.complete(
        call is ControlClose
            ? (closeReply ?? const ControlVoidDone())
            : const ControlVoidDone(),
      );
      return completer.future;
    }
    if (script.isNotEmpty) {
      final reply = script.removeAt(0);
      if (reply != null) completer.complete(reply);
    }
    return completer.future;
  }

  /// Manually advance call [index] through its gate.
  void completeCall(int index, LinuxControlResult reply) {
    expect(
      _completers[index].isCompleted,
      isFalse,
      reason: 'gate already pre-scripted/advanced',
    );
    _completers[index].complete(reply);
  }

  @override
  void dispose() {
    disposed = true;
    for (final c in List.of(_completers)) {
      if (!c.isCompleted) {
        c.complete(
          ControlFailed(
            error: UsbUnknownException('fake plane disposed (test script)'),
          ),
        );
      }
    }
  }
}

void main() {
  late _ScriptedPlane plane;
  late LinuxBackend backend;

  setUp(() {
    plane = _ScriptedPlane();
    backend = LinuxBackend(controlPlaneForTesting: plane);
  });

  tearDown(() {
    backend.dispose();
  });

  const devId = BackendDeviceId(portChain: [2, 1], nativeKey: 0x0203);

  /// Obtain a handle via a scripted open (pre-scripted reply; fd 42 is a
  /// script value — no real FFI is touched and the submission/descriptor
  /// surfaces are never entered).
  Future<BackendDeviceHandle> newHandle({int capabilities = 0}) async {
    plane.script.add(
      ControlOpened(
        fd: 42,
        capabilities: capabilities,
        descriptors: _scriptBlob,
      ),
    );
    return backend.openDevice(devId);
  }

  test(
    'open orchestration: control-plane round trip + capability-bit assembly (mmap set → DMA slot factory)',
    () async {
      final handle = await newHandle(capabilities: 0x20);
      expect(plane.calls.single, isA<ControlOpen>());
      expect(
        (plane.calls.single as ControlOpen).bus,
        0x02,
        reason: 'nativeKey = bus << 8 | addr unpacked',
      );
      expect(handle.bufferDmaDirect, isTrue, reason: 'CAP_MMAP set');
      expect(handle.bufferSlotFactory, isNotNull);
    },
  );

  test(
    'open orchestration: capability bit unset → malloc pool (bufferDmaDirect false)',
    () async {
      final handle = await newHandle(capabilities: 0);
      expect(handle.bufferDmaDirect, isFalse);
      expect(handle.bufferSlotFactory, isNull);
    },
  );

  test(
    'open failure mapping: the ControlFailed exception surfaces via the Future error',
    () async {
      plane.script.add(
        ControlFailed(
          error: UsbDisconnectedException(
            'dusb: device disconnected during open (test script)',
          ),
        ),
      );
      await expectLater(
        backend.openDevice(devId),
        throwsA(isA<UsbDisconnectedException>()),
      );
    },
  );

  test(
    'claim application face + release enqueue (fire-and-forget) + nativeReleased',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone());
      final iface = await handle.claimInterface(3);
      expect(plane.calls.last, isA<ControlClaim>());
      expect(
        (plane.calls.last as ControlClaim).detachKernelDriver,
        isFalse,
        reason: 'normal path = CLAIMINTERFACE',
      );

      // release: owning-side bookkeeping plus queueing of the FFI half (auto-answered teardown family).
      iface.release();
      expect(plane.calls.last, isA<ControlReleaseInterface>());
      expect((plane.calls.last as ControlReleaseInterface).interfaceNumber, 3);
      await iface.nativeReleased;
      // Idempotent: a second release does not enqueue again.
      iface.release();
      expect(plane.calls.whereType<ControlReleaseInterface>(), hasLength(1));

      handle.dispose();
      await handle.nativeReleased;
      expect(plane.calls.last, isA<ControlClose>());
      expect((plane.calls.last as ControlClose).fd, 42);
    },
  );

  test(
    'claim self-held dedup: a second claim of the same number → Busy (kernel-idempotent success, library semantics unified)',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone());
      await handle.claimInterface(0);
      expect(() => handle.claimInterface(0), throwsA(isA<UsbBusyException>()));
    },
  );

  test(
    'detach path: ControlClaim carries the detachKernelDriver flag',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone());
      await handle.claimInterface(1, detachKernelDriver: true);
      expect(
        (plane.calls.last as ControlClaim).detachKernelDriver,
        isTrue,
        reason: 'atomic path = DISCONNECT_CLAIM',
      );
    },
  );

  test(
    'dispose mutual-exclusion protocol: the in-flight claim settles naturally first → interface teardown → close order',
    () async {
      final handle = await newHandle();
      plane.script.add(null); // claim manual gate
      final claiming = handle.claimInterface(0);
      handle.dispose(); // close initiated inside the in-flight window
      // claim is outside the teardown-sweep cancel scope — no synthetic
      // completion (the Future stays pending).
      var claimSettled = false;
      claiming.then((_) => claimSettled = true);
      await Future<void>.delayed(Duration.zero);
      expect(claimSettled, isFalse, reason: 'gate not advanced');

      // Advance the gate: claim succeeds → enters the table → dispose's
      // in-flight wait is released → teardown enqueued.
      plane.completeCall(1, const ControlVoidDone());
      final iface = await claiming;
      // dispose snapshots claims only after the in-flight one settles, so
      // the successful claim is swept by dispose itself (asserted via the
      // release and close enqueues after nativeReleased).
      await handle.nativeReleased;
      expect(
        plane.calls[2],
        isA<ControlReleaseInterface>(),
        reason: 'interface teardown enqueued',
      );
      expect(
        plane.calls[3],
        isA<ControlClose>(),
        reason: 'device close enqueued last',
      );
      // Post-sweep interface: release is idempotent (teardown already
      // carried by dispose).
      iface.release();
      expect(plane.calls.whereType<ControlReleaseInterface>(), hasLength(1));
    },
  );

  test(
    'teardown sweep: in-flight setAltSetting settled synthetically as Cancelled, late replies skipped',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone());
      final iface = await handle.claimInterface(0);
      plane.script.add(null); // setAltSetting manual gate
      final switching = iface.setAltSetting(1);
      handle.dispose();
      // Inside the teardown-sweep cancel scope: completed as Cancelled
      // immediately (gate not yet advanced).
      await expectLater(
        switching,
        throwsA(isA<UsbTransferCancelledException>()),
      );
      // nativeReleased waits for the owning side to finish processing
      // in-flight control-plane requests; with the gate unadvanced, close
      // stays pending (dispose mutual-exclusion protocol).
      plane.completeCall(2, const ControlVoidDone());
      await handle.nativeReleased;
      expect(plane.calls.last, isA<ControlClose>());
    },
  );

  test(
    'setConfiguration late-success face: invalidated applied internally',
    () async {
      final handle = await newHandle();
      plane.script.add(null); // setConfiguration manual gate
      final setting = handle.setConfiguration(1);
      // The control-plane half of the teardown sweep (the entry the core
      // close choreography uses); triggering it directly unit-tests the
      // sweep surface.
      handle.cancelPendingControlTransfers();
      await expectLater(setting, throwsA(isA<UsbTransferCancelledException>()));

      // Late success: the kernel-side reconfiguration did happen, so library
      // state must follow (the _invalidated flag is observable through
      // guards on later device-level operations).
      plane.completeCall(1, const ControlVoidDone());
      await Future<void>.delayed(Duration.zero);
      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbHandleInvalidatedException>()),
        reason: 'the late-success face has applied invalidated internally',
      );
      await expectLater(
        handle.reset(),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
    },
  );

  test(
    'invalidation in-flight flag: concurrent device-level operations inside the reset round-trip window get HandleInvalidated',
    () async {
      final handle = await newHandle();
      plane.script.add(null); // reset manual gate
      final resetting = handle.reset();
      // setConfiguration or a second reset arriving inside the window is
      // rejected with HandleInvalidated (distinct type — the precondition
      // for kill-reaps not surfacing as Disconnected).
      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
      await expectLater(
        handle.reset(),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
      // Linux-specific semantic divergence: claim carries no invalidated
      // guard (the fd stays usable and interfaces are not orphaned; its FIFO
      // enqueue runs after the reset — see the _invalidated field comment).
      plane.script.add(const ControlVoidDone());
      final claiming = handle.claimInterface(0);
      plane.completeCall(1, const ControlVoidDone());
      await resetting;
      final iface = await claiming;
      iface.release();
    },
  );

  test(
    'reset success face: invalidated teardown + all later device-level operations rejected',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone());
      await handle.reset();
      await expectLater(
        handle.reset(),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbHandleInvalidatedException>()),
      );
      handle.dispose();
      await handle.nativeReleased;
    },
  );

  test(
    'deferred reap (Linux-specific): held inside the in-flight window → flushed after the reply applies',
    () async {
      final handle = await newHandle();
      plane.script.add(null); // reset manual gate
      final resetting = handle.reset();
      // Pump reap messages arriving inside the window (fd-42 kill-reap, a
      // structurally earlier-than-reply timing) are held: not delivered and
      // not consumed even without a matching record; only the flush walks
      // the full path.
      backend.dispatchReapForTesting(42, 0x7000, 100, -108, 0);
      backend.dispatchReapForTesting(42, 0x7008, 0x80000005, -108, 0);
      expect(backend.deferredReapCountForTesting, 2);

      // Success reply: applied (invalidated finalization) → flag cleared →
      // flushed (no matching record → ignored as abandoned-missing; the
      // mechanism only — semantics belong to hardware runs).
      plane.completeCall(1, const ControlVoidDone());
      await resetting;
      expect(backend.deferredReapCountForTesting, 0, reason: 'flush complete');
    },
  );

  test(
    'deferred reap: the reset failure face (real disconnect) flush delivers on the real path',
    () async {
      final handle = await newHandle();
      plane.script.add(null); // reset manual gate
      final resetting = handle.reset();
      backend.dispatchReapForTesting(42, 0x7000, 100, -108, 0);
      expect(backend.deferredReapCountForTesting, 1);
      plane.completeCall(
        1,
        ControlFailed(
          error: UsbDisconnectedException(
            'dusb: device disconnected during reset (test script)',
          ),
        ),
      );
      await expectLater(resetting, throwsA(isA<UsbDisconnectedException>()));
      expect(
        backend.deferredReapCountForTesting,
        0,
        reason: 'the failure face flushes too',
      );
    },
  );

  test(
    'deferred reap: per-fd isolation — other-fd reaps are unaffected by an unrelated handle window',
    () async {
      final handleA = await newHandle(); // fd 42
      plane.script.add(
        ControlOpened(fd: 43, capabilities: 0, descriptors: _scriptBlob),
      );
      final handleB = await backend.openDevice(devId);
      // Inside A's reset window: reap messages for B's fd deliver
      // immediately (the hold predicate is per-fd — A's flag does not block
      // other fds; without a matching record they are consumed, not queued).
      plane.script.add(null); // reset (A) manual gate
      final resetting = handleA.reset();
      backend.dispatchReapForTesting(43, 0x9000, 200, 0, 512);
      expect(
        backend.deferredReapCountForTesting,
        0,
        reason: 'fd B reaps are not held by the fd A window',
      );
      plane.completeCall(2, const ControlVoidDone());
      await resetting;
      expect(
        backend.deferredReapCountForTesting,
        0,
        reason: 'the fd A window closed with no queue left to flush',
      );
      // B's own window: held → closed → flushed.
      plane.script.add(null);
      final resettingB = handleB.reset();
      backend.dispatchReapForTesting(43, 0x9000, 200, 0, 512);
      expect(backend.deferredReapCountForTesting, 1);
      plane.completeCall(3, const ControlVoidDone());
      await resettingB;
      expect(backend.deferredReapCountForTesting, 0);
    },
  );

  test(
    'teardown notExecuted criterion: a sent-in-flight failure (false) must not touch the owning-side close',
    () async {
      // notExecuted = false (already sent, terminated early by channel
      // death): the helper FIFO still executes its close, so a second close
      // on the owning side could hit a reused fd number — the consumption
      // point must not touch usbfsClose. The machine check is cross-platform
      // greenness: on Windows/macOS resolving the top-level FFI binding
      // (libc close) throws, so this test would crash there if usbfsClose
      // were touched (Linux-only greenness is not the criterion). The true
      // branch (owning-side close(2) reap) is a microsecond-scale FFI call
      // left to hardware runs.
      final handle = await newHandle();
      plane.closeReply = ControlFailed(
        error: UsbUnknownException(
          'dusb: control-plane helper torn down (test script)',
        ),
        notExecuted: false,
      );
      handle.dispose();
      await handle.nativeReleased;
      expect(plane.calls.last, isA<ControlClose>());
    },
  );

  test(
    'new operations after close: StateError foolproofing (send-refusal guard)',
    () async {
      final handle = await newHandle();
      handle.dispose();
      await handle.nativeReleased;
      expect(() => handle.claimInterface(0), throwsStateError);
      expect(handle.reset(), throwsStateError);
    },
  );

  test(
    'setConfiguration precondition: this handle already claimed → Busy',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone());
      await handle.claimInterface(0);
      await expectLater(
        handle.setConfiguration(1),
        throwsA(isA<UsbBusyException>()),
      );
      expect(
        plane.calls.whereType<ControlSetConfiguration>(),
        isEmpty,
        reason:
            'the precondition violation does not enter the system (not enqueued)',
      );
    },
  );

  test(
    'clearHalt via the control-plane round trip (fd + endpoint address = CLEAR_HALT arguments)',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone());
      final iface = await handle.claimInterface(0);
      plane.script.add(const ControlVoidDone());
      await iface.clearHalt(0x81);
      final call = plane.calls.last as ControlClearHalt;
      expect(call.fd, 42);
      expect(call.endpointAddress, 0x81);
    },
  );

  test('detach / attach via the control-plane round trip', () async {
    final handle = await newHandle();
    plane.script.add(const ControlVoidDone());
    await handle.detachKernelDriver(2);
    expect(plane.calls.last, isA<ControlDetachKernelDriver>());
    plane.script.add(const ControlVoidDone());
    await handle.attachKernelDriver(2);
    expect(plane.calls.last, isA<ControlAttachKernelDriver>());
  });

  // ----- open-time validation + activeConfiguration routing -----

  test(
    'open-time validation: malformed blob (truncated) → UsbUnknownException + fd reap',
    () async {
      plane.script.add(
        ControlOpened(
          fd: 42,
          capabilities: 0,
          descriptors: Uint8List.fromList([18, 1, 0]),
        ),
      );
      await expectLater(
        backend.openDevice(devId),
        throwsA(isA<UsbUnknownException>()),
      );
      // fd reap: after the refused open, ControlClose is already enqueued
      // (fd 42 — the normal queue shape).
      expect(
        plane.calls.whereType<ControlClose>().map((c) => c.fd),
        contains(42),
      );
    },
  );

  test(
    'open-time validation: bDescriptorType not device → UsbUnknownException',
    () async {
      final bad = Uint8List.fromList(List.of(_scriptBlob)..[1] = 2);
      plane.script.add(
        ControlOpened(fd: 42, capabilities: 0, descriptors: bad),
      );
      await expectLater(
        backend.openDevice(devId),
        throwsA(isA<UsbUnknownException>()),
      );
      expect(
        plane.calls.whereType<ControlClose>(),
        isNotEmpty,
        reason: 'same reap',
      );
    },
  );

  test(
    'refused-open reap notExecuted (false) → the owning-side reap is not touched',
    () async {
      // notExecuted = false (already sent, terminated early by channel
      // death): the helper FIFO still executes its close, so the owning
      // side must not touch usbfsClose again (reused fd numbers). Machine
      // check = green on Windows/macOS, where resolving the top-level
      // libc-close FFI binding throws: if the notExecuted condition were
      // dropped (reaping even on false), usbfsClose would be touched and
      // this test would crash there.
      plane.script.add(
        ControlOpened(
          fd: 42,
          capabilities: 0,
          descriptors: Uint8List.fromList([18, 1, 0]),
        ),
      );
      plane.closeReply = ControlFailed(
        error: UsbUnknownException(
          'dusb: control-plane helper torn down (test script)',
        ),
        notExecuted: false,
      );
      await expectLater(
        backend.openDevice(devId),
        throwsA(isA<UsbUnknownException>()),
      );
      expect(
        plane.calls.whereType<ControlClose>().map((c) => c.fd),
        contains(42),
        reason:
            'the refused-open reap still enqueues (the helper FIFO executes the in-flight face)',
      );
    },
  );

  test(
    'refused-open reap notExecuted (true) → the owning side reaps in place (Linux-gated)',
    () async {
      // The true branch: when the channel dies before the call was sent,
      // the helper-side close never happens, so the owning side reaps in
      // place with usbfsClose. This really touches libc close, whose
      // top-level FFI binding throws on Windows/macOS — hence the Linux
      // gate. The assertions are structural (correct exception + enqueue +
      // no throw on Linux; fd 42 is invalid, so EBADF goes down the
      // usbfsClose error-ignoring path).
      plane.script.add(
        ControlOpened(
          fd: 42,
          capabilities: 0,
          descriptors: Uint8List.fromList([18, 1, 0]),
        ),
      );
      plane.closeReply = ControlFailed(
        error: UsbUnknownException(
          'dusb: control-plane helper torn down (test script)',
        ),
        notExecuted: true,
      );
      await expectLater(
        backend.openDevice(devId),
        throwsA(isA<UsbUnknownException>()),
      );
      expect(
        plane.calls.whereType<ControlClose>().map((c) => c.fd),
        contains(42),
      );
    },
    skip: !Platform.isLinux
        ? 'really touches libc close — the hardware-run deferred half (same family as group K)'
        : null,
  );

  test(
    'open-time validation: valid blob → the handle descriptor face uses construction-time fields (zero re-reads)',
    () async {
      final handle = await newHandle();
      // Device index 0 is the kernel-cached blob face (type 1 = DEVICE):
      // the blob came back with ControlOpen and was assembled at
      // construction, so the scripted bytes are recovered with zero FFI
      // (the lazy late-final read surface is gone).
      final head = await handle.getDescriptor(
        descriptorType: 1,
        descriptorIndex: 0,
      );
      expect(head, _scriptBlob.sublist(0, 18));
    },
  );

  test(
    'getActiveConfigurationValue: sysfs hit → the current value returns directly with zero control calls',
    () async {
      final root = Directory.systemTemp.createTempSync('dusb-sysfs-ac-');
      addTearDown(() => root.deleteSync(recursive: true));
      final dev = Directory('${root.path}/2-1')..createSync();
      File('${dev.path}/busnum').writeAsStringSync('2\n');
      File('${dev.path}/devnum').writeAsStringSync('3\n');
      File('${dev.path}/bConfigurationValue').writeAsStringSync('1\n');
      expect(await backend.getActiveConfigurationValueAt(devId, root.path), 1);
      expect(
        plane.calls,
        isEmpty,
        reason: 'sysfs hit means zero control calls (no open, no shard spawn)',
      );
    },
  );

  test(
    'getActiveConfigurationValue: sysfs miss → the ep0 fallback triggers ControlOpen',
    () async {
      final root = Directory.systemTemp.createTempSync('dusb-sysfs-miss-');
      addTearDown(() => root.deleteSync(recursive: true));
      // Empty tree = miss → temporary-open fallback; the scripted open
      // failure (Disconnected) proves the fallback was triggered (the ep0
      // GET_CONFIGURATION round trip belongs to hardware runs).
      plane.script.add(
        ControlFailed(
          error: UsbDisconnectedException(
            'dusb: device disconnected during open (test script)',
          ),
        ),
      );
      await expectLater(
        backend.getActiveConfigurationValueAt(devId, root.path),
        throwsA(isA<UsbDisconnectedException>()),
      );
      expect(plane.calls.single, isA<ControlOpen>());
    },
  );

  // ----- kernel-driver re-attach after release -----

  test(
    'release re-attach: detach-form claim → RELEASE→ATTACH consecutive enqueues',
    () async {
      final handle = await newHandle();
      plane.script.add(const ControlVoidDone()); // claim (detach form)
      final iface = await handle.claimInterface(2, detachKernelDriver: true);
      iface.release();
      await iface.nativeReleased;
      // Enqueue order: open → claim → RELEASE → ATTACH (same interface
      // number). attach must be enqueued in the same synchronous section
      // right after release — enqueueing later than the reply callback would
      // let dispose's close cut in, landing attach on an already-closed fd.
      final calls = plane.calls;
      final releaseAt = calls.indexWhere((c) => c is ControlReleaseInterface);
      final attachAt = calls.indexWhere((c) => c is ControlAttachKernelDriver);
      expect(releaseAt, greaterThan(1));
      expect(
        attachAt,
        releaseAt + 1,
        reason: 'ATTACH immediately follows RELEASE (FIFO order)',
      );
      expect((calls[attachAt] as ControlAttachKernelDriver).interfaceNumber, 2);
      // dispose's close comes after attach.
      handle.dispose();
      await handle.nativeReleased;
      expect(
        calls.indexWhere((c) => c is ControlClose),
        greaterThan(attachAt),
        reason: 'close is enqueued after the re-attach',
      );
    },
  );

  test('release re-attach: plain claim → zero ATTACH enqueues', () async {
    final handle = await newHandle();
    plane.script.add(const ControlVoidDone());
    final iface = await handle.claimInterface(2);
    iface.release();
    await iface.nativeReleased;
    expect(plane.calls.whereType<ControlAttachKernelDriver>(), isEmpty);
  });
}

/// A valid scripted descriptor blob: an 18-byte device header (bcdUSB
/// 2.00, vid 0xcafe, pid 0x4002, one configuration) plus a minimal config
/// header (bLength 9 / type 2 / wTotalLength 9) — raw material for the
/// getDescriptor walk.
final Uint8List _scriptBlob = Uint8List.fromList([
  18, 1, 0x00, 0x02, 0x00, 0x00, 0x00, 0x40, //
  0xfe, 0xca, 0x02, 0x40, 0x00, 0x00, 0x01, 0x02, 0x03, 0x01, //
  9, 2, 9, 0, 1, 1, 0, 0xa0, 0x32,
]);
