// Owning-side state machine regressions for the macOS control plane:
// guards, close-path sweeps, the dispose mutual-exclusion protocol, the
// invalidation in-flight flag, and exclusive-upgrade propagation.
//
// A scripted control-plane channel is injected via the MacOsBackend
// constructor (no control-plane FFI involved); event sources attached to
// the pump need a real CFRunLoopSource, so this file only runs on macOS.
import 'dart:async';
import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';
import 'package:dusb/src/backend.dart'
    show
        BackendDeviceArrived,
        BackendDeviceId,
        BackendDeviceLeft,
        BackendHotplugEvent;
import 'package:dusb/src/backend/macos/iokit_c.dart';
import 'package:dusb/src/backend/macos/macos_backend.dart';
import 'package:dusb/src/backend/macos/macos_control_plane.dart';
import 'package:dusb/src/backend/macos/macos_device_handle.dart';
import 'package:dusb/src/backend/macos/macos_pump.dart'
    show PumpHotplugProbeRequest;
import 'package:dusb/src/descriptors.dart' show UsbSpeed;
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

import 'helpers/fake_backend.dart';

/// Scripted control-plane host: forDevice/probes hand out per-channel
/// views, while call recording and the script stay global (script indices
/// are continuous across channels, so ordering assertions use the global
/// call sequence; routes record the assertion surface: null = enumeration
/// lane, int = per-device shard key).
final class _ScriptedPlane implements MacOsControlPlane {
  final List<MacOsControlCall> calls = [];
  final List<int?> routes = [];
  final List<Completer<MacOsControlResult>> _completers = [];

  /// Per-call pre-scripted reply queue (aligned with call order): null is
  /// a manual gate the test advances via [completeCall] — the construction
  /// surface for in-flight windows.
  final List<MacOsControlResult?> script = [];

  bool disposed = false;

  @override
  MacOsControlChannel forDevice(int registryId) =>
      _ScriptedChannel(this, registryId);

  @override
  MacOsControlChannel get probes => _ScriptedChannel(this, null);

  Future<MacOsControlResult> _call(int? key, MacOsControlCall call) {
    calls.add(call);
    routes.add(key);
    final completer = Completer<MacOsControlResult>();
    _completers.add(completer);
    // Teardown calls (the FFI half of release/dispose) are
    // fire-and-forget: callers ignore their errors, so auto-answering is
    // fine (they consume no script slots).
    if (call is ControlReleaseInterface || call is ControlDisposeDevice) {
      completer.complete(const ControlVoidDone());
      return completer.future;
    }
    if (script.isNotEmpty) {
      final reply = script.removeAt(0);
      if (reply != null) completer.complete(reply);
    }
    return completer.future;
  }

  /// Manually advances call [index] (gate surface).
  void completeCall(int index, MacOsControlResult reply) {
    expect(_completers[index].isCompleted, isFalse, reason: '门已被预排/推进');
    _completers[index].complete(reply);
  }

  @override
  void dispose() {
    disposed = true;
    for (final c in List.of(_completers)) {
      if (!c.isCompleted) {
        c.complete(
          ControlFailed(
            error: UsbUnknownException('fake plane disposed（测试拆面）'),
          ),
        );
      }
    }
  }
}

/// Scripted channel view: carries its routing key (null = enumeration lane).
final class _ScriptedChannel implements MacOsControlChannel {
  const _ScriptedChannel(this._plane, this.key);

  final _ScriptedPlane _plane;
  final int? key;

  @override
  Future<MacOsControlResult> call(MacOsControlCall call) =>
      _plane._call(key, call);
}

/// Creates a test CFRunLoopSource that never fires (all-zero context, as
/// in macos_pump_test; the +1 reference belongs to the caller and is
/// released along the interface return path via cfRelease).
int _makeTestSource() {
  final context = calloc<CFRunLoopSourceContext>();
  try {
    final source = cfRunLoopSourceCreate(nullptr, 0, context);
    expect(source, isNot(nullptr), reason: 'CFRunLoopSourceCreate（全零 context）');
    return source.address;
  } finally {
    calloc.free(context);
  }
}

void main() {
  if (!Platform.isMacOS) return; // see file header: macOS only

  late _ScriptedPlane plane;
  late MacOsBackend backend;

  setUp(() {
    plane = _ScriptedPlane();
    backend = MacOsBackend(controlPlaneForTesting: plane);
  });

  tearDown(() {
    backend.dispose();
  });

  MacOsDeviceHandle newHandle({
    bool exclusive = false,
    int registryId = 0x9001,
  }) => MacOsDeviceHandle.create(
    backend: backend,
    registryId: registryId,
    deviceRawAddress: 0x1000,
    props: const {},
    openedExclusive: exclusive,
  );

  test('claim 应用面：快照装配（管道表/源地址）+ 拆尾编队（release）', () async {
    final src = _makeTestSource();
    plane.script.add(
      ControlClaimed(
        interfaceRaw: 0x777,
        eventSourceAddress: src,
        pipes: const [
          MacPipeSnapshot(endpointAddress: 0x81, pipeRef: 1, transferType: 2),
          MacPipeSnapshot(endpointAddress: 0x01, pipeRef: 2, transferType: 2),
        ],
      ),
    );
    final handle = newHandle();
    final iface = await handle.claimInterface(0) as MacOsInterfaceHandle;
    // Pipe table snapshot assembly (endpoint -> pipeRef mapping).
    expect(iface.pipeFor(0x81)?.pipeRef, 1);
    expect(iface.pipeFor(0x01)?.pipeRef, 2);
    expect(iface.pipeFor(0x82), isNull, reason: '无映射端点（alt 竞态面）');

    // release: owning-side bookkeeping plus the fire-and-forget FFI half.
    iface.release();
    final teardown = plane.calls.last;
    expect(teardown, isA<ControlReleaseInterface>());
    expect((teardown as ControlReleaseInterface).interfaceRaw, 0x777);
    // Idempotent: a second release does not enqueue again.
    iface.release();
    expect(plane.calls.whereType<ControlReleaseInterface>(), hasLength(1));

    handle.dispose();
    await handle.nativeReleased;
    expect(plane.calls.last, isA<ControlDisposeDevice>());
  });

  test('dispose 互斥协议：在飞 claim 自然终结先行 → 接口拆尾 → 设备拆除序', () async {
    final handle = newHandle();
    plane.script.add(null); // claim manual gate
    final claiming = handle.claimInterface(0);
    handle.dispose(); // close initiated inside the in-flight window
    // claim is outside the close sweep's cancel scope: no synthesized
    // completion (the Future stays pending).
    expect(claiming is MacOsInterfaceHandle, isFalse, reason: '门未推进');

    // Advance the gate: claim succeeds -> enters the table -> dispose's
    // in-flight wait proceeds -> teardown enqueued.
    plane.completeCall(
      0,
      ControlClaimed(
        interfaceRaw: 0x888,
        eventSourceAddress: _makeTestSource(),
        pipes: const [],
      ),
    );
    final iface = await claiming as MacOsInterfaceHandle;
    // dispose snapshots claims *after* the in-flight one settles, so the
    // successful claim is still torn down; teardown and device disposal
    // are asserted after nativeReleased lands (avoids microtask races).
    await handle.nativeReleased;
    expect(plane.calls[1], isA<ControlReleaseInterface>());
    expect((plane.calls[1] as ControlReleaseInterface).interfaceRaw, 0x888);
    expect(plane.calls[2], isA<ControlDisposeDevice>(), reason: '设备拆除最后编队');
    expect(iface.pipeFor(0x81), isNull, reason: '空管道快照');
  });

  test('§8.2 扫尾：在飞 setAltSetting 以 Cancelled 合成终结、迟到应用跳过', () async {
    final handle = newHandle();
    plane.script.add(
      ControlClaimed(
        interfaceRaw: 0x999,
        eventSourceAddress: _makeTestSource(),
        pipes: const [
          MacPipeSnapshot(endpointAddress: 0x81, pipeRef: 1, transferType: 2),
        ],
      ),
    );
    final iface = await handle.claimInterface(0) as MacOsInterfaceHandle;
    plane.script.add(null); // setAlt manual gate
    final switching = iface.setAltSetting(1);
    handle.dispose();
    // Close sweep cancel scope: immediately completed as Cancelled (the
    // gate has not been advanced).
    await expectLater(switching, throwsA(isA<UsbTransferCancelledException>()));

    // Late real reply (success + new pipe table): internal application is
    // skipped (the handle is disposed, the pipe surface is moot) and the
    // settled Cancelled completion is not rewritten.
    plane.completeCall(
      1,
      const ControlAltApplied(
        pipes: [
          MacPipeSnapshot(endpointAddress: 0x81, pipeRef: 9, transferType: 2),
        ],
      ),
    );
    await handle.nativeReleased;
    expect(iface.pipeFor(0x81)?.pipeRef, 1, reason: '迟到应用被跳过——管道表维持旧面');
    expect(plane.calls.last, isA<ControlDisposeDevice>());
  });

  test('setConfiguration 迟到成功面：invalidated 内部应用（独占升级随拆尾回传）', () async {
    final handle = newHandle();
    plane.script.add(null); // setConfiguration manual gate
    final setting = handle.setConfiguration(1);
    handle.dispose();
    await expectLater(setting, throwsA(isA<UsbTransferCancelledException>()));

    // Late success: the kernel-side re-enumeration already happened, so
    // library state must catch up (_invalidated set, _openedExclusive
    // upgraded — the latter observable through the teardown request).
    plane.completeCall(0, const ControlExclusiveDone(openedExclusive: true));
    await handle.nativeReleased;
    expect(plane.calls.last, isA<ControlDisposeDevice>());
    expect(
      (plane.calls.last as ControlDisposeDevice).openedExclusive,
      isTrue,
      reason: '迟到成功面的独占升级已内部应用',
    );
  });

  test('invalidation 在途旗：reset 往返窗口内并发操作同步 HandleInvalidated', () async {
    final handle = newHandle();
    plane.script.add(null); // reset manual gate
    final resetting = handle.reset();
    // In-flight window (the helper may already have re-enumerated while
    // the owning side has not flagged it yet): concurrent device-level
    // operations are rejected with HandleInvalidated (never Disconnected).
    expect(
      () => handle.setConfiguration(1),
      throwsA(isA<UsbHandleInvalidatedException>()),
    );
    // reset failure (exclusive-reopen upgrade + main operation failed):
    // flag cleared, exclusive-state upgrade propagated.
    plane.completeCall(
      0,
      ControlFailed(
        error: mapResetFailure(kIOReturnNoDevice),
        exclusiveUpgraded: true,
      ),
    );
    await expectLater(resetting, throwsA(isA<UsbDisconnectedException>()));
    // Flag cleared: a new operation passes the guard (sent to the channel).
    plane.script.add(const ControlVoidDone());
    await handle.detachKernelDriver(0);
    expect(
      plane.calls.last,
      isA<ControlDetachKernelDriver>(),
      reason: '失败终结清旗——后续操作照常',
    );
    handle.dispose();
    await handle.nativeReleased;
    // Exclusive upgrade propagation: device disposal carries exclusive=true.
    expect((plane.calls.last as ControlDisposeDevice).openedExclusive, isTrue);
  });

  test('clearHalt 无映射 → Future 错误（非同步穿透——§1.2 审查回归面）', () async {
    final handle = newHandle();
    plane.script.add(
      ControlClaimed(
        interfaceRaw: 0x777,
        eventSourceAddress: _makeTestSource(),
        pipes: const [
          MacPipeSnapshot(endpointAddress: 0x81, pipeRef: 1, transferType: 2),
        ],
      ),
    );
    final iface = await handle.claimInterface(0) as MacOsInterfaceHandle;
    // Unmapped endpoint: Unknown carrying the BadArgument code surfaces as
    // a Future error. The call itself never throws synchronously (it
    // returns a Future carrier) — errors are delivered through the Future,
    // the same async shape used on Windows/Linux and in the fake.
    final clearing = iface.clearHalt(0x82);
    await expectLater(clearing, throwsA(isA<UsbUnknownException>()));
    // A mapped endpoint goes through the helper round trip as usual.
    plane.script.add(const ControlVoidDone());
    await iface.clearHalt(0x81);
    expect(plane.calls.last, isA<ControlClearHalt>());
    iface.release();
    handle.dispose();
    await handle.nativeReleased;
  });

  test('§8.2 步骤 (1)：cancelPendingControlTransfers 即时扫尾在飞 setAlt', () async {
    final handle = newHandle();
    plane.script.add(
      ControlClaimed(
        interfaceRaw: 0x888,
        eventSourceAddress: _makeTestSource(),
        pipes: const [],
      ),
    );
    final iface = await handle.claimInterface(0) as MacOsInterfaceHandle;
    plane.script.add(null); // setAlt manual gate
    final switching = iface.setAltSetting(1);
    // Entry point of close orchestration step (1) (AbortPipeZero + the
    // control-plane sweep, no need to wait for dispose): in-flight members
    // in the cancel scope are immediately completed as Cancelled.
    handle.cancelPendingControlTransfers();
    await expectLater(switching, throwsA(isA<UsbTransferCancelledException>()));
    // Advance the gate (late real reply): internal application skipped;
    // teardown still settles.
    plane.completeCall(1, const ControlAltApplied(pipes: []));
    handle.dispose();
    await handle.nativeReleased;
    expect(plane.calls.last, isA<ControlDisposeDevice>());
  });

  test('reset 成功应用：独占升级 + 废 IO + claims 孤儿化（不编队拆尾）', () async {
    final handle = newHandle();
    plane.script.add(
      ControlClaimed(
        interfaceRaw: 0xbbb,
        eventSourceAddress: _makeTestSource(),
        pipes: const [],
      ),
    );
    await handle.claimInterface(0);
    plane.script.add(null); // reset manual gate
    final resetting = handle.reset();
    plane.completeCall(1, const ControlExclusiveDone(openedExclusive: true));
    await resetting;
    expect(
      handle.reset,
      throwsA(isA<UsbHandleInvalidatedException>()),
      reason: '生效后设备级操作 HandleInvalidated',
    );
    handle.dispose();
    await handle.nativeReleased;
    // Orphaning = no interface teardown enqueued (the system-side release
    // is done by the re-enumeration itself; the destroyed object's vtable
    // is never touched).
    expect(
      plane.calls.whereType<ControlReleaseInterface>(),
      isEmpty,
      reason: '孤儿化成员不触已销毁对象',
    );
    expect((plane.calls.last as ControlDisposeDevice).openedExclusive, isTrue);
  });

  // -------------------------------------------------------------------------
  // Targeted cancellation of in-flight control transfers on interface
  // release: AbortPipeZero is issued for the whole pipe only when this
  // interface still has in-flight control (a real cancel, the same
  // platform constraint as libusb's darwin cancel_control_transfer —
  // collateral: all other in-flight control on the same handle completes
  // as Cancelled). Asserts triggering, quietness, and dispose suppression
  // via the scripted channel plus the abort-count seam.
  // -------------------------------------------------------------------------
  group('0127：release 定向取消在飞控制（AbortPipeZero 整管载体）', () {
    Future<MacOsInterfaceHandle> claimAt(
      MacOsDeviceHandle handle,
      int number,
      int raw,
    ) async {
      plane.script.add(
        ControlClaimed(
          interfaceRaw: raw,
          eventSourceAddress: _makeTestSource(),
          pipes: const [],
        ),
      );
      return await handle.claimInterface(number) as MacOsInterfaceHandle;
    }

    int registerFrom(MacOsDeviceHandle handle, MacOsInterfaceHandle? origin) {
      final data = calloc<Uint8>(4);
      return backend.registerControl(
        handle,
        data,
        4,
        true,
        (_, _, _, _) {},
        origin: origin,
      );
    }

    test('origin 谓词：hasPendingControlFrom 按接口归属命中（定向判据）', () async {
      final handle = newHandle();
      final ifaceA = await claimAt(handle, 0, 0x111);
      final ifaceB = await claimAt(handle, 1, 0x222);

      final keyA = registerFrom(handle, ifaceA);
      expect(backend.hasPendingControlFrom(ifaceA), isTrue);
      expect(
        backend.hasPendingControlFrom(ifaceB),
        isFalse,
        reason: '他接口来源不命中',
      );

      backend.removeControl(keyA); // record removed (A-origin set emptied)
      expect(backend.hasPendingControlFrom(ifaceA), isFalse);

      // Device-level (origin null) belongs to no interface origin.
      registerFrom(handle, null);
      expect(backend.hasPendingControlFrom(ifaceA), isFalse);
      expect(backend.hasPendingControlFrom(ifaceB), isFalse);
    });

    test('release 接线：本接口有在飞控制 → AbortPipeZero 触发一次', () async {
      final handle = newHandle();
      final ifaceA = await claimAt(handle, 0, 0x333);
      var aborts = 0;
      handle.abortPipeZeroForTesting = () => aborts++;
      final keyA = registerFrom(handle, ifaceA);

      ifaceA.release();
      expect(aborts, 1, reason: '本接口有在飞控制——整管取消发出（真取消）');
      // The record stays in the table: after AbortPipeZero synchronously
      // retires the transfer, the completion arrives via the pump with
      // kIOReturnAborted (mapped to Cancelled) and only then is the record
      // removed — the same shape as the close path (first-settler wins).
      expect(
        backend.pendingControlForTesting.containsKey(keyA),
        isTrue,
        reason: '真取消不合成销灭——记录由真回调出表',
      );

      // Idempotent: a second release does not re-issue (no in-flight
      // control from this interface anymore).
      ifaceA.release();
      expect(aborts, 1);

      handle.dispose();
      await handle.nativeReleased;
    });

    test('release 安静性：仅他接口/设备级在飞 → 不触发（幂等安静）', () async {
      final handle = newHandle();
      final ifaceA = await claimAt(handle, 0, 0x444);
      final ifaceB = await claimAt(handle, 1, 0x555);
      var aborts = 0;
      handle.abortPipeZeroForTesting = () => aborts++;
      registerFrom(handle, ifaceB); // other-interface origin
      registerFrom(handle, null); // device-level

      ifaceA.release();
      expect(aborts, 0, reason: '本接口无在飞控制——零系统调用（判据过滤）');

      handle.dispose();
      await handle.nativeReleased;
    });

    test('dispose 抑制：句柄 close 路径的 release 不补发（close 已承载）', () async {
      final handle = newHandle();
      final ifaceA = await claimAt(handle, 0, 0x666);
      var aborts = 0;
      handle.abortPipeZeroForTesting = () => aborts++;
      registerFrom(handle, ifaceA);

      handle
          .dispose(); // claims release inside teardown — no extra AbortPipeZero
      await handle.nativeReleased;
      expect(aborts, 0, reason: '句柄已 close：取消/收尾归 close 编排与 finalizeControl');
    });

    test('殃及链（owning 侧）：release A → 整管 Aborted 完成到达 → 殃及记录出表终结', () async {
      // Collateral is expected: after releasing A, all in-flight control
      // on the same handle (including other-interface and device-level
      // origins) retires on the same pipe; completions arrive via the pump
      // with kIOReturnAborted and map to Cancelled (the kern-return to
      // exception vectors live in macos_error_mapping_test.dart). This
      // test pins the owning-side dispatch chain: collateral records still
      // settle and leave the table, with no silent stranding. Calling the
      // dispatch surface directly is the owning-side equivalent of pump
      // delivery.
      final handle = newHandle();
      final ifaceA = await claimAt(handle, 0, 0x777);
      final ifaceB = await claimAt(handle, 1, 0x888);
      var aborts = 0;
      handle.abortPipeZeroForTesting = () => aborts++;
      final codes = <int?>[];
      int reg(MacOsInterfaceHandle? origin) => backend.registerControl(
        handle,
        calloc<Uint8>(4),
        4,
        true,
        (kr, _, _, _) => codes.add(kr),
        origin: origin,
      );
      final keyA = reg(ifaceA);
      final keyB = reg(ifaceB); // collateral: other-interface origin
      final keyDev = reg(null); // collateral: device-level

      ifaceA.release();
      expect(aborts, 1);
      for (final key in [keyA, keyB, keyDev]) {
        backend.dispatchCompletionForTesting(
          kControlRefconBase + key,
          kIOReturnAborted,
          0,
        );
      }
      expect(
        codes,
        everyElement(kIOReturnAborted),
        reason: '殃及成员照常以 Aborted 完成终结（Cancelled 的判型源码）',
      );
      expect(backend.pendingControlForTesting, isEmpty, reason: '无静默滞留');

      handle.dispose();
      await handle.nativeReleased;
    });
  });

  // -------------------------------------------------------------------------
  // Hotplug probe relaying (the owning-side routing surface): helper
  // results are pre-scripted through the scripted channel, asserting the
  // final event shapes the watch registration receives (arrived view
  // delivery, left id delivery, silent skip, and same-id ordering).
  // -------------------------------------------------------------------------
  group('0117：hotplug probe 中转（泵消息 → 控制面队列 → 事件投递）', () {
    test('到达：probe 成功 → BackendDeviceArrived 携视图；null → 静默跳过', () async {
      final events = <BackendHotplugEvent>[];
      final watch = backend.watchDevices(onEvent: events.add);
      addTearDown(watch.stop);
      // Pump ready -> queued registration lands (ready.then registers
      // before this await's continuation).
      await backend.ensureEventPumpForTesting().ready.timeout(
        const Duration(seconds: 5),
      );

      final info = fakeLinuxInfo(
        id: const BackendDeviceId(portChain: [1, 2], nativeKey: 0x1234),
        deviceAddress: 3,
        vendorId: 0x0951,
        productId: 0x16fa,
        deviceClass: 0,
        deviceSubclass: 0,
        deviceProtocol: 0,
        usbVersion: 0x0200,
        deviceVersion: 0x0110,
        speed: UsbSpeed.high,
      );
      plane.script.add(ControlProbed(info));
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.arrived(0x55),
      );
      plane.script.add(const ControlProbed(null));
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.arrived(0x56),
      );
      await Future<void>.delayed(
        Duration.zero,
      ); // microtask turn: results reposted

      expect(plane.calls.whereType<ControlProbeArrived>(), hasLength(2));
      expect(
        (plane.calls.whereType<ControlProbeArrived>().first).service,
        0x55,
        reason: 'service 句柄地址原样进控制面调用',
      );
      expect(events, hasLength(1));
      final arrived = events.single as BackendDeviceArrived;
      expect(arrived.info.id.nativeKey, 0x1234);
      expect(arrived.info.vendorId, 0x0951);
      expect(arrived.info.id.portChain, [1, 2]);
    });

    test('离开：nativeKey + portChain → BackendDeviceLeft；缺失 → 静默跳过', () async {
      final events = <BackendHotplugEvent>[];
      final watch = backend.watchDevices(onEvent: events.add);
      addTearDown(watch.stop);
      await backend.ensureEventPumpForTesting().ready.timeout(
        const Duration(seconds: 5),
      );

      plane.script.add(
        const ControlProbedLeft(nativeKey: 0xabcd, portChain: [1, 4]),
      );
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.left(0x77),
      );
      plane.script.add(const ControlProbedLeft(nativeKey: null, portChain: []));
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.left(0x78),
      );
      await Future<void>.delayed(Duration.zero);

      expect(plane.calls.whereType<ControlProbeLeft>(), hasLength(2));
      expect(events, hasLength(1));
      final left = events.single as BackendDeviceLeft;
      expect(left.id.nativeKey, 0xabcd);
      expect(left.id.portChain, [1, 4]);
    });

    test('失败面：ControlFailed（含 notExecuted 收尸路径）不投递、不崩', () async {
      final events = <BackendHotplugEvent>[];
      final watch = backend.watchDevices(onEvent: events.add);
      addTearDown(watch.stop);
      await backend.ensureEventPumpForTesting().ready.timeout(
        const Duration(seconds: 5),
      );

      plane.script.add(
        ControlFailed(error: UsbUnknownException('probe FFI 灾难（测试面）')),
      );
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.arrived(0),
      );
      plane.script.add(
        ControlFailed(
          error: UsbUnknownException('通道死亡（测试面）'),
          notExecuted: true,
        ),
      );
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.arrived(0), // service=0: scavenging no-op
      );
      await Future<void>.delayed(Duration.zero);

      expect(events, isEmpty, reason: '单 entry 失败静默跳过（nusb debug! 同款）');
    });

    test('同 id 序：到达 probe 在途、离开后达——同队 FIFO 下投递序 = 请求序', () async {
      final events = <BackendHotplugEvent>[];
      final watch = backend.watchDevices(onEvent: events.add);
      addTearDown(watch.stop);
      await backend.ensureEventPumpForTesting().ready.timeout(
        const Duration(seconds: 5),
      );

      // Manual gates: both requests concurrently in flight (arrived k=1 /
      // left k=1), advanced in order — delivery order must be C then D
      // (response-port FIFO + microtask FIFO; an inversion would surface
      // as a phantom tail state).
      plane.script.add(null); // gate 1 (arrived)
      plane.script.add(null); // gate 2 (left)
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.arrived(0x11),
      );
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.left(0x12),
      );
      plane.completeCall(
        0,
        ControlProbed(
          fakeLinuxInfo(
            id: const BackendDeviceId(portChain: [1], nativeKey: 1),
            deviceAddress: 1,
            vendorId: 1,
            productId: 2,
            deviceClass: 0,
            deviceSubclass: 0,
            deviceProtocol: 0,
            usbVersion: 0x0200,
            deviceVersion: 0x0100,
            speed: UsbSpeed.full,
          ),
        ),
      );
      plane.completeCall(
        1,
        const ControlProbedLeft(nativeKey: 1, portChain: [1]),
      );
      await Future<void>.delayed(Duration.zero);

      expect(
        events.map((e) => e is BackendDeviceArrived ? 'C' : 'D').join(),
        'CD',
        reason:
            '同 id 的 C/D 投递序 = 泵回调触发序（0117 序保全面；0149 起'
            '在枚举面队列内成立——probe 双成员恒同队，三级保序论证原样转移）',
      );
    });

    test('0149 路由：probe 中转走枚举面通道、句柄成员走设备分片通道', () async {
      // Enumeration lane: hotplug probe relaying (both arrived and left)
      // always routes to the probes channel (routes record null), never
      // blocking the per-device shards.
      plane.script.add(const ControlProbed(null));
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.arrived(0x91),
      );
      plane.script.add(const ControlProbedLeft(nativeKey: null, portChain: []));
      backend.relayHotplugProbeForTesting(
        const PumpHotplugProbeRequest.left(0x92),
      );
      await Future<void>.delayed(Duration.zero);
      expect(plane.routes.take(2), [
        null,
        null,
      ], reason: 'probe 双成员 → 枚举面通道（routes null）');

      // Device shard: handle members (reset) route by the handle's registryId.
      final handle = newHandle(registryId: 0x77);
      plane.script.add(const ControlExclusiveDone(openedExclusive: true));
      await handle.reset();
      expect(plane.routes.last, 0x77, reason: '句柄成员 → 本设备分片通道');
    });
  });

  test('0117：probe 执行体——无效 service 的静默跳过面（真 FFI，µs 级）', () {
    // service = 0 (invalid handle): the registryEntryId read fails -> null
    // result (single-entry silent-skip semantics); the release side
    // (objectRelease(0)) does not crash.
    final arrived = executeControlCall(const ControlProbeArrived(service: 0));
    expect(arrived, isA<ControlProbed>());
    expect(
      (arrived as ControlProbed).info,
      isNull,
      reason: 'registryEntryId 借读失败 → null（nusb debug! 同款跳过）',
    );

    final left = executeControlCall(const ControlProbeLeft(service: 0));
    expect(left, isA<ControlProbedLeft>());
    final leftDone = left as ControlProbedLeft;
    expect(leftDone.nativeKey, isNull);
    expect(leftDone.portChain, isEmpty);
  });
}
