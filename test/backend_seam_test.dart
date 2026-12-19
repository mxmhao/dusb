// Backend seam self-test: inject → use → reset → re-inject, plus
// enforcement of post-activation injection. The stub backend doubles as
// a minimal proof that the contract is implementable (the full fake
// backend with its script DSL lives in test/helpers).
import 'dart:ffi';
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/buffer_pool.dart';
import 'package:test/test.dart';

void main() {
  // package:test runs cases sequentially in one isolate, so backend
  // seam state leaks across cases — restore a virgin state around each
  // (that is what resetBackend exists for).
  setUp(resetBackend);
  tearDown(resetBackend);

  group('注入与惰性启动（testing §2.2.1/§2.2.2）', () {
    test('注入的后端成为活动后端；ensureBackend 幂等', () {
      final stub = _StubBackend();
      debugBackend = stub;
      expect(identical(ensureBackend(), stub), isTrue);
      // Repeated retrieval after startup yields the same instance (lazy start happens exactly once)
      expect(identical(ensureBackend(), stub), isTrue);
    });

    test('未启动时可换注入，后值胜出', () {
      debugBackend = _StubBackend();
      final second = _StubBackend();
      debugBackend = second;
      expect(identical(ensureBackend(), second), isTrue);
    });

    test('resetBackend 后可再注入新后端', () {
      debugBackend = _StubBackend();
      ensureBackend();
      resetBackend();
      final fresh = _StubBackend();
      debugBackend = fresh;
      expect(identical(ensureBackend(), fresh), isTrue);
    });

    test('活动后端可正常使用（枚举原语接线）', () async {
      final stub = _StubBackend();
      debugBackend = stub;
      expect(await ensureBackend().listDevices(), isEmpty);
    });
  });

  group('注入时机执法（testing §2.2.2）', () {
    test('已启动后再注入抛 StateError', () {
      debugBackend = _StubBackend();
      ensureBackend();
      expect(() => debugBackend = _StubBackend(), throwsStateError);
    });

    test('置 null 同受执法——撤换后端必须走 resetBackend', () {
      debugBackend = _StubBackend();
      ensureBackend();
      expect(() => debugBackend = null, throwsStateError);
    });

    test('执法措辞平台中立（不提泵 / 平台名，指向 resetBackend）', () {
      debugBackend = _StubBackend();
      ensureBackend();
      Object? caught;
      try {
        debugBackend = _StubBackend();
      } on StateError catch (e) {
        caught = e;
      }
      expect(caught, isA<StateError>(), reason: '已启动后注入必须抛 StateError');
      final message = (caught as StateError).message;
      expect(message, contains('resetBackend'));
      for (final forbiddenTerm in ['macOS', 'Windows', 'Linux', '泵']) {
        expect(
          message,
          isNot(contains(forbiddenTerm)),
          reason: '措辞必须平台中立（Windows 无泵，对应物是事件机制建立）',
        );
      }
    });

    test('未启动时不执法（首用前注入自由）', () {
      debugBackend = _StubBackend();
      expect(() => debugBackend = null, returnsNormally);
    });
  });

  group('resetBackend 拆除语义（testing §2.2.5，0059 C5）', () {
    test('已启动的 reset 同步拆除活动后端（dispose 恰一次）', () {
      final active = _StubBackend();
      debugBackend = active;
      ensureBackend();
      resetBackend();
      expect(active.disposeCount, 1);
      resetBackend(); // idempotent: no second dispose
      expect(active.disposeCount, 1);
    });

    test('未激活的注入不被 dispose（从未注册即无拆除义务）', () {
      final idle = _StubBackend();
      debugBackend = idle; // injected only, never used
      resetBackend();
      expect(idle.disposeCount, 0);
    });

    test('reset 后旧后端不再持有活动位（再注入走新实例）', () {
      final old = _StubBackend();
      debugBackend = old;
      ensureBackend();
      resetBackend();
      final fresh = _StubBackend();
      debugBackend = fresh;
      expect(identical(ensureBackend(), fresh), isTrue);
      expect(old.disposeCount, 1);
      expect(fresh.disposeCount, 0);
    });
  });

  group('契约类型', () {
    test('BackendDeviceId 等值按 nativeKey（同一插入会话内相等）', () {
      const a = BackendDeviceId(portChain: [1, 2], nativeKey: 42);
      const b = BackendDeviceId(portChain: [3], nativeKey: 42);
      const c = BackendDeviceId(portChain: [1, 2], nativeKey: 43);
      expect(a == b, isTrue);
      expect(a.hashCode, b.hashCode);
      expect(a == c, isFalse);
    });
  });
}

// ---------------------------------------------------------------------------
// Minimal stub backend: implements the full contract surface as no-ops
// (the complete fake backend lives in test/helpers).
// ---------------------------------------------------------------------------

class _StubBackend implements UsbBackend {
  int disposeCount = 0;

  @override
  void dispose() => disposeCount++;

  @override
  Future<List<BackendDeviceInfo>> listDevices() async => const [];

  @override
  List<BackendBusInfo> listBuses() => const [];

  @override
  Future<Uint8List> getDescriptorFor(
    BackendDeviceId id, {
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async => Uint8List(0);

  @override
  Future<int> getActiveConfigurationValue(
    BackendDeviceId id, {
    Duration? timeout,
  }) async => 0;

  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) => _StubWatchHandle();

  @override
  Future<BackendDeviceHandle> openDevice(BackendDeviceId id) async =>
      _StubDeviceHandle();

  @override
  Future<BackendFdAdoption> openDeviceFromFd(int fd) async => (
    handle: _StubDeviceHandle(),
    id: const BackendDeviceId(portChain: [], nativeKey: 0),
    speed: UsbSpeed.unknown,
  );
}

class _StubWatchHandle implements BackendWatchHandle {
  @override
  void stop() {}
}

class _StubDeviceHandle implements BackendDeviceHandle {
  @override
  bool get interruptTimedExclusive => false;

  @override
  bool get bufferDmaDirect => false;

  @override
  PoolSlotFactory? get bufferSlotFactory => null;

  @override
  Future<void> setConfiguration(int configurationValue) async {}

  @override
  Future<void> reset() async {}

  @override
  Future<void> detachKernelDriver(int interfaceNumber) async {}

  @override
  Future<void> attachKernelDriver(int interfaceNumber) async {}

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) async => Uint8List(0);

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) async => 0;

  @override
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async => Uint8List(0);

  @override
  void cancelPendingControlTransfers() {}

  @override
  Future<BackendInterfaceHandle> claimInterface(
    int interfaceNumber, {
    bool detachKernelDriver = false,
  }) async => _StubInterfaceHandle(interfaceNumber);

  @override
  Future<void> get nativeReleased => Future<void>.value();

  @override
  void dispose() {}
}

class _StubInterfaceHandle implements BackendInterfaceHandle {
  _StubInterfaceHandle(this.interfaceNumber);

  @override
  final int interfaceNumber;

  @override
  Future<int> queryAltSetting() async => 0;

  @override
  Future<void> setAltSetting(int alternateSetting) async {}

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) async => Uint8List(0);

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) async => 0;

  // Submit-face stub: returns false with no completion delivered — it
  // does NOT carry the "false still needs an async completion" contract
  // semantics (see the fake backend); endpointType is accepted, ignored.
  @override
  bool submitIn({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  }) => false;

  @override
  bool submitOut({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  }) => false;

  @override
  void cancelEndpoint(int endpointAddress) {}

  @override
  void cancelTransfer(int transferId) {}

  @override
  Future<void> clearHalt(int endpointAddress) async {}

  @override
  Future<void> get nativeReleased => Future<void>.value();

  @override
  void release() {}
}
