// Pure-logic unit tests for the isolate lifecycle manager: the
// reference-counted shutdown-and-respawn state machine. Members are fake
// closures, no platform behavior touched — real-platform shutdown/respawn
// regression lives in test/macos_pump_test.dart, and natural-exit
// verification in the on-device probe batches.
//
// Not platform-gated (a pure Dart state machine, runs on the CI matrix
// of all three OSes — isolate_lifecycle.dart imports no FFI).
import 'package:dusb/src/backend/isolate_lifecycle.dart';
import 'package:test/test.dart';

void main() {
  test('retain 0→1 孵化恰一次；多 retain 共享单实例', () {
    var spawns = 0;
    var stops = 0;
    final manager = IsolateLifecycleManager<int>(
      start: () => ++spawns,
      shutdown: (_) => stops++,
    );
    expect(manager.instance, isNull);
    manager.retain();
    manager.retain();
    manager.retain();
    expect(spawns, 1, reason: '计数 >0 期间恒单实例（nusb 单事件线程同构）');
    expect(manager.instance, 1);
    expect(stops, 0);
    expect(manager.countForTesting, 3);
  });

  test('release 归零即熄火；再 retain 重生新实例', () {
    var spawns = 0;
    var stopped = <int>[];
    final manager = IsolateLifecycleManager<int>(
      start: () => ++spawns,
      shutdown: stopped.add,
    );
    manager.retain();
    manager.release();
    expect(stopped, [1], reason: '归零即熄（nusb count==0 → runloop.stop）');
    expect(manager.instance, isNull, reason: '熄火即出槽——后续触达走重生');

    manager.retain();
    expect(spawns, 2, reason: '重生 = 重新 spawn（~ms 级，非复燃旧实例）');
    expect(manager.instance, 2);
    expect(manager.countForTesting, 1);
  });

  test('ensureActive 裸触达孵化；随后 retain 幂等吸收不重复孵化', () {
    var spawns = 0;
    final manager = IsolateLifecycleManager<int>(
      start: () => ++spawns,
      shutdown: (_) {},
    );
    // Bare touch: the defensive ensure on paths that presume a count
    // (the watch queuing window is this shape — spawn first, the count
    // arrives right after).
    expect(manager.ensureActive(), 1);
    manager.retain();
    expect(spawns, 1, reason: '裸孵化实例被首计数吸收，不重复 spawn');
    expect(manager.countForTesting, 1);
  });

  test('计数 0 的迟到 release no-op（不滚负、不重复熄火）', () {
    var stops = 0;
    final manager = IsolateLifecycleManager<int>(
      start: () => 1,
      shutdown: (_) => stops++,
    );
    manager.retain();
    manager.release();
    manager
        .release(); // late/double teardown — the defensive floor beyond the active-table idempotency check
    expect(stops, 1);
    expect(manager.countForTesting, 0);
  });

  test('shutdownNow 无视计数强拆；之后 retain 重生可用', () {
    var stops = <int>[];
    final manager = IsolateLifecycleManager<int>(
      start: () => 42,
      shutdown: stops.add,
    );
    manager.retain();
    manager.retain();
    manager.shutdownNow();
    expect(stops, [42]);
    expect(manager.instance, isNull);
    expect(manager.countForTesting, 0, reason: '强拆清计数——残留 release 不再触达熄火');

    manager.retain();
    expect(manager.instance, 42, reason: '强拆后生命周期可重入（resetBackend 后再注入同款）');
  });

  test('ensureActive 熄火后再触达 = 无计数重生（watch 排队窗口形态）', () {
    var spawns = 0;
    var stops = 0;
    final manager = IsolateLifecycleManager<int>(
      start: () => ++spawns,
      shutdown: (_) => stops++,
    );
    manager.retain();
    manager.release();
    expect(manager.ensureActive(), 2, reason: '熄火后触达即重生');
    manager
        .release(); // no count to decrement — no-op; the instance lives until the next count pair or a forced shutdown
    expect(stops, 1);
    expect(manager.instance, isNotNull);
  });
}
