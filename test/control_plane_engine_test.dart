// Direct unit tests for the ControlPlaneQueue mechanics through an
// injected ControlHelperFace: zero-drain shutdown and respawn, the
// notExecuted branches, the two channel-dead failure shapes, and _failAll
// on spawn failure. The fake helper answers in-process, so this runs
// without FFI on all platforms; real-helper coverage lives in the
// macos/linux control-plane tests.
//
// The failure-factory assertions pin the channel-dead message literals
// embedded in both adapters (any wording drift goes red).
import 'dart:async';

import 'package:dusb/src/backend/control_plane_engine.dart';
import 'package:test/test.dart';

// ----- Test vehicle (minimal sealed family; the engine is generic over Call/Result and needs no platform pieces) -----

sealed class _Call {
  const _Call();
}

final class _Ping extends _Call {
  const _Ping(this.tag);

  final int tag;
}

sealed class _Result {
  const _Result();
}

final class _Ok extends _Result {
  const _Ok(this.tag);

  final int tag;
}

/// Failure payload produced by the factory; message + notExecuted are the assertion surface.
final class _Failed extends _Result {
  const _Failed(this.message, {required this.notExecuted});

  final String message;
  final bool notExecuted;
}

/// In-process fake helper with scripted replies (the test form of ControlHelperFace).
final class _FakeFace implements ControlHelperFace<_Call, _Result> {
  _FakeFace(this.onResult, this.debugName);

  final void Function(int seq, _Result result) onResult;
  final String debugName;

  /// Arrivals recorded as (seq, call); with serial consumption the arrival order is the execution order.
  final List<(int, _Call)> sent = [];

  /// Auto-reply with a microtask _Ok by default; false = manual replies via [reply].
  bool autoReply = true;

  /// Make the Nth send throw synchronously (1-based; 0 = never). A throwing
  /// send is not recorded in [sent] — the request was never accepted.
  int throwOnSendCount = 0;
  int _sendCount = 0;

  /// Make the isReady getter itself throw (an unexpected throw in the flush path).
  bool throwInIsReady = false;

  int stopCount = 0;

  final Completer<void> _ready = Completer<void>();

  @override
  Future<void> get ready => _ready.future;

  @override
  bool get isReady {
    if (throwInIsReady) {
      throw StateError('dusb：控制面 helper 冲刷路径意外抛（测试剧本）');
    }
    return _ready.isCompleted;
  }

  void markReady() {
    if (!_ready.isCompleted) _ready.complete();
  }

  void markFailed(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
  }

  @override
  void send(int seq, _Call call) {
    _sendCount++;
    if (throwOnSendCount > 0 && _sendCount == throwOnSendCount) {
      throw StateError('dusb：控制面 helper 发送失败（测试剧本）');
    }
    sent.add((seq, call));
    if (autoReply) {
      scheduleMicrotask(() => onResult(seq, _Ok((call as _Ping).tag)));
    }
  }

  /// Manual reply, advanced in arrival order when autoReply is false.
  void reply(int seq, [_Result result = const _Ok(-1)]) {
    onResult(seq, result);
  }

  @override
  void stop() => stopCount++;
}

/// Test factory: records the spawn history (in spawn order) and every failure-factory call (both shapes asserted).
final class _Harness {
  final List<_FakeFace> helpers = [];

  /// Fail the next spawn through the ready error channel (the _failAll case).
  bool failNext = false;

  /// Make the next spawn throw synchronously: no helper object and no ready
  /// channel exist at all.
  bool throwNextSpawn = false;

  /// Failure-factory calls as (message, notExecuted) — the assertion surface for both shapes and branches.
  final List<(String, bool)> failures = [];

  _FakeFace spawn(
    void Function(int seq, _Result result) onResult,
    String debugName,
  ) {
    if (throwNextSpawn) {
      throwNextSpawn = false;
      throw StateError('dusb：控制面 helper 孵化同步抛（测试剧本）');
    }
    final helper = _FakeFace(onResult, debugName);
    helpers.add(helper);
    if (failNext) {
      failNext = false;
      helper.markFailed(StateError('dusb：控制面 helper 孵化失败（测试剧本）'));
    }
    return helper;
  }

  /// The engine's failure factory: record and return a _Failed.
  _Result failure(String message, {required bool notExecuted}) {
    failures.add((message, notExecuted));
    return _Failed(message, notExecuted: notExecuted);
  }

  /// Mark all existing helpers ready (convenience).
  void readyAll() {
    for (final h in helpers) {
      h.markReady();
    }
  }

  ControlPlaneQueue<_Call, _Result> queue({
    String debugName = 'dusb-engine-test',
    void Function()? onIdle,
  }) {
    return ControlPlaneQueue<_Call, _Result>(
      spawn,
      failure,
      debugName: debugName,
      onIdle: onIdle,
    );
  }
}

void main() {
  late _Harness harness;

  setUp(() {
    harness = _Harness();
  });

  test('归零逐出（onIdle）：在飞不触发、双空即触发、失败墓碑不触发', () async {
    var idleCount = 0;
    final queue = harness.queue(onIdle: () => idleCount++);
    final pending = queue.call(const _Ping(1));
    final helper = harness.helpers.single;
    helper.autoReply =
        false; // Manual gate: onIdle must stay silent while a call is in flight.
    helper.markReady();
    await Future<void>.delayed(
      Duration.zero,
    ); // Let the ready callback flush (already sent, in flight).
    expect(helper.sent, hasLength(1), reason: '已发在途（outbox 已冲刷）');
    expect(idleCount, 0, reason: '在飞未归零——逐出钩子不触发');

    helper.reply(helper.sent.single.$1);
    await pending;
    expect(idleCount, 1, reason: '在飞/排队双空——归零同步触发逐出钩子');
  });

  test('归零熄火与重生：stop 落地 + 新代 helper；FIFO 发送序保全', () async {
    final queue = harness.queue();
    final p1 = queue.call(const _Ping(1));
    final h1 = harness.helpers.single;
    h1.markReady();
    await p1;
    expect(h1.stopCount, 1, reason: '归零熄火——stop 已发');
    expect(queue.helper, isNull, reason: '熄火即出槽');

    // The next touch respawns: a new-generation helper, and the outbox flushes in call order.
    final pending = [
      queue.call(const _Ping(2)),
      queue.call(const _Ping(3)),
      queue.call(const _Ping(4)),
    ];
    final h2 = harness.helpers.last;
    expect(h2, isNot(same(h1)), reason: '重生 = 新代成员');
    expect(h2.debugName, 'dusb-engine-test', reason: 'debugName 随队列透传 spawner');
    h2.markReady();
    await Future.wait(pending);
    expect(h2.sent.map((e) => (e.$2 as _Ping).tag), [
      2,
      3,
      4,
    ], reason: 'outbox 按调用序冲刷（调用序 = 发送序 = helper FIFO 序）');
    expect(h2.stopCount, 1, reason: '再次归零熄火');
    expect((await pending[1] as _Ok).tag, 3, reason: 'seq 对账——响应归位各请求');
  });

  test('notExecuted 双分支：排队未发 true / 已发在途 false（0117 收尸判据）', () async {
    // Branch one: queued and never sent (before the handshake) — the helper never saw the request.
    final queuedQueue = harness.queue();
    final queued = queuedQueue.call(const _Ping(1));
    expect(
      harness.helpers.single.isReady,
      isFalse,
      reason: '前置：未就绪 → 请求在 outbox',
    );
    queuedQueue.dispose();
    final rQueued = await queued;
    expect(rQueued, isA<_Failed>());
    expect(
      (rQueued as _Failed).notExecuted,
      isTrue,
      reason: '排队未发——让渡资源归调用方收尸',
    );
    expect(
      rQueued.message,
      'dusb：控制面 helper 已拆除（resetBackend），排队请求未发',
      reason: 'dispose 排队分支文案（零行为变化钉）',
    );

    // Branch two: sent and in flight — the stop command is FIFO-behind it, so the helper still executes it.
    final inflightQueue = harness.queue();
    final inflight = inflightQueue.call(const _Ping(2));
    final helper = harness.helpers.last;
    helper.autoReply = false;
    helper.markReady();
    await Future<void>.delayed(
      Duration.zero,
    ); // Let the ready callback flush (already sent, in flight).
    inflightQueue.dispose();
    final rInflight = await inflight;
    expect(rInflight, isA<_Failed>());
    expect(
      (rInflight as _Failed).notExecuted,
      isFalse,
      reason: '已发在途——helper FIFO 在 stop 前仍执行，调用方不得二次释放',
    );
    expect(
      rInflight.message,
      'dusb：控制面 helper 已拆除（resetBackend）',
      reason: 'dispose 在途分支文案（零行为变化钉）',
    );
    expect(helper.stopCount, 1, reason: '强拆熄火——stop 入队尾');
  });

  test('失败工厂两形态：拆除后 / 孵化失败后新请求的通道死亡文案', () async {
    // Shape one: a new request after dispose.
    final disposedQueue = harness.queue();
    disposedQueue.dispose();
    final rDisposed = await disposedQueue.call(const _Ping(1));
    expect(rDisposed, isA<_Failed>());
    expect(
      (rDisposed as _Failed).message,
      'dusb：控制面 helper 已拆除（resetBackend 路径），请求不可发',
      reason: '_channelDeadFailure 拆除形态文案（零行为变化钉）',
    );
    expect((rDisposed).notExecuted, isTrue);

    // Shape two: a new request after a spawn failure (while the failure tombstone stays).
    harness.failNext = true;
    final failedQueue = harness.queue();
    await failedQueue.call(
      const _Ping(2),
    ); // Triggers _failAll (covered by the next test).
    final rFailed = await failedQueue.call(const _Ping(3));
    expect(rFailed, isA<_Failed>());
    expect(
      (rFailed as _Failed).message,
      'dusb：控制面 helper 孵化失败，请求不可发（资源枯竭级灾难面）',
      reason: '_channelDeadFailure 失败形态文案（零行为变化钉）',
    );
    expect(rFailed.notExecuted, isTrue);

    // The failure factory is the only construction path: every failure in this group goes through it (call-ledger cross-check).
    expect(
      harness.failures,
      contains(
        predicate<(String, bool)>(
          (f) => f.$2 && f.$1.contains('请求不可发'),
          'notExecuted: true 经工厂携带',
        ),
      ),
    );
  });

  test('孵化失败 _failAll：排队 + 在飞全量终结、熄火兜底、墓碑不逐出', () async {
    var idleCount = 0;
    final queue = harness.queue(onIdle: () => idleCount++);
    harness.failNext = true;
    final pending = [
      queue.call(
        const _Ping(1),
      ), // Queued leg (ready failed, so the flush never happens).
      queue.call(const _Ping(2)),
    ];
    final helper = harness.helpers.single;
    // Note: the fake's synchronous markFailed flips isReady immediately, so
    // the outbox flushes into the fake before the _failAll microtask (a real
    // helper's spawn failure arrives asynchronously, without this overlap
    // window). We assert only that everything fails; sent is not asserted.
    final results = await Future.wait(pending);
    for (final r in results) {
      expect(r, isA<_Failed>());
      expect((r as _Failed).notExecuted, isTrue, reason: 'helper 未存活 → 一律未执行');
      expect(
        r.message,
        'dusb：控制面 helper 孵化失败：Bad state: dusb：控制面 helper 孵化失败（测试剧本）',
        reason: '_failAll 文案（error 内联——零行为变化钉）',
      );
    }
    expect(helper.stopCount, 1, reason: 'shutdownNow 兜底熄火（计数不逐一回滚）');
    expect(idleCount, 0, reason: '失败墓碑不逐出（onIdle 守卫 !failed）');
    expect(queue.helper, isNull, reason: '强拆出槽');
  });

  // ----- Hardening: synchronous throws on the forward path, then-chain fallbacks, completion-count gating -----

  test('同步抛 spawner：失败载体化不楔队列、后续 call() 短路（#45a）', () async {
    harness.throwNextSpawn = true;
    final queue = harness.queue();
    // Old-code red face: the StateError escaped call() synchronously, wedging
    // the spawn count with no instance and leaving _failed unset, so every
    // later call() took the same throwing path.
    final r1 = await queue.call(const _Ping(1));
    expect(r1, isA<_Failed>());
    expect(
      (r1 as _Failed).notExecuted,
      isTrue,
      reason: 'helper 未存活 → 一律未执行（让渡资源归调用方收尸）',
    );
    expect(
      r1.message,
      'dusb：控制面 helper 孵化失败：Bad state: dusb：控制面 helper 孵化同步抛（测试剧本）',
      reason: '_failAll 同款载体（error 内联）',
    );
    expect(harness.helpers, isEmpty, reason: 'spawner 同步抛 → 无 helper 对象');
    // Later touches short-circuit as channel-dead (no rethrow path, no respawn).
    final r2 = await queue.call(const _Ping(2));
    expect(r2, isA<_Failed>());
    expect(
      (r2 as _Failed).message,
      'dusb：控制面 helper 孵化失败，请求不可发（资源枯竭级灾难面）',
      reason: '失败墓碑驻留期的后续触达（零行为变化钉——与异步孵化失败同形态）',
    );
    expect(r2.notExecuted, isTrue);
  });

  test('send 同步抛（就绪冲刷 drain 段）：未发余量 notExecuted:true 终结、'
      '已发照旧、helper 留活（#45b）', () async {
    final queue = harness.queue();
    final p1 = queue.call(const _Ping(1));
    final helper = harness.helpers.single;
    helper.autoReply = false;
    helper.throwOnSendCount =
        2; // The 2nd send in the flush throws (the 1st is already accepted and in flight).
    final p2 = queue.call(const _Ping(2));
    expect(helper.sent, isEmpty, reason: '前置：未就绪 → 双请求在 outbox');
    helper
        .markReady(); // ready.then flush: send#1 accepted, send#2 throws synchronously.
    final r2 = await p2;
    expect(r2, isA<_Failed>());
    expect(
      (r2 as _Failed).notExecuted,
      isTrue,
      reason: '出队未发 → 未执行（dispose 误标 false = native 泄漏面的正钉）',
    );
    expect(
      r2.message,
      'dusb：控制面 helper 发送失败：Bad state: dusb：控制面 helper 发送失败（测试剧本）',
      reason: '前向失败载体（error 内联）',
    );
    // shutdownNow is forbidden here: p1's reply channel must stay alive (shutting it down would hang whoever still awaits the reply).
    expect(helper.sent, hasLength(1), reason: 'send#1 已发在途（受理面不受牵连）');
    expect(queue.helper, isNotNull, reason: 'helper 留活——在飞计数自然归零熄火');
    expect(helper.stopCount, 0, reason: '未归零不熄火（不得 shutdownNow）');
    helper.reply(
      helper.sent.single.$1,
      _Ok(1),
    ); // The already-sent entry replies as usual.
    expect((await p1 as _Ok).tag, 1, reason: '已发条正常完成（照旧语义）');
    expect(helper.stopCount, 1, reason: '真归零自然熄火（恰一次）');
    expect(queue.helper, isNull, reason: '归零出槽');
    // End state: later call()s short-circuit (spawn/forward failure is final; no auto-retry).
    final r3 = await queue.call(const _Ping(3));
    expect(
      (r3 as _Failed).message,
      'dusb：控制面 helper 孵化失败，请求不可发（资源枯竭级灾难面）',
      reason: '_failed 墓碑短路（零行为变化钉——与孵化失败墓碑同形态）',
    );
  });

  test('活代际重复回 seq：计数不双扣——在飞期不过早熄火（#47）', () async {
    final queue = harness.queue();
    final p1 = queue.call(const _Ping(1));
    final helper = harness.helpers.single;
    helper.autoReply = false;
    helper.markReady();
    await Future<void>.delayed(Duration.zero);
    final p2 = queue.call(
      const _Ping(2),
    ); // Already ready: flushed and sent synchronously.
    final seq1 = helper.sent[0].$1;
    final seq2 = helper.sent[1].$1;
    helper.reply(seq1, _Ok(1));
    helper.reply(
      seq1,
      _Ok(1),
    ); // Duplicate completion for the same seq (missing reconciliation).
    // Old-code red face: a null completer still released, double-decrementing
    // to zero and shutting down early (stop plus slot eviction killed p2's
    // reply channel, hanging the in-flight request).
    expect(queue.helper, isNotNull, reason: 'p2 在飞期不得过早熄火出槽');
    expect(helper.stopCount, 0, reason: '计数不双扣——真归零前不熄火');
    helper.reply(seq2, _Ok(2));
    expect((await p1 as _Ok).tag, 1);
    expect((await p2 as _Ok).tag, 2, reason: '在飞条照旧完成（挂死面的正钉）');
    expect(helper.stopCount, 1, reason: '真归零熄火（恰一次）');
    expect(queue.helper, isNull);
  });

  test('死代际迟到重复回 seq：onIdle 不误触（#47）', () async {
    var idleCount = 0;
    final queue = harness.queue(onIdle: () => idleCount++);
    final p1 = queue.call(const _Ping(1));
    final helper = harness.helpers.single;
    helper.autoReply = false;
    helper.markReady();
    await Future<void>.delayed(Duration.zero);
    final seq1 = helper.sent.single.$1;
    helper.reply(seq1); // Normal drain: shutdown + eviction (exactly once).
    await p1;
    expect(idleCount, 1);
    helper.reply(
      seq1,
    ); // Late duplicate for a dead generation — old-code red face: a second onIdle (a phantom eviction event).
    expect(idleCount, 1, reason: '对账缺失整段静默——onIdle 不误触');
    expect(helper.stopCount, 1, reason: '不二次熄火');
  });

  test('dispose 后迟到 ready-error：_failAll 幂等无重入（#46b）', () async {
    final queue = harness.queue();
    final p1 = queue.call(const _Ping(1));
    final helper =
        harness.helpers.single; // Not ready yet (the late-error window).
    queue.dispose();
    final r1 = await p1;
    expect((r1 as _Failed).notExecuted, isTrue, reason: '排队未发（既有钉面）');
    final failuresBefore = harness.failures.length;
    helper.markFailed(StateError('迟到 ready-error（测试剧本）'));
    await Future<void>.delayed(
      Duration.zero,
    ); // Let the ready.then onError microtask land.
    expect(
      harness.failures.length,
      failuresBefore,
      reason:
          '幂等守卫——重入不产新失败载体（旧码外部无害的卫生钉；'
          '#45b 世界里二次 shutdownNow 会熄掉留活 helper）',
    );
    expect(helper.stopCount, 1, reason: '不二次强拆');
    final r2 = await queue.call(const _Ping(2));
    expect(
      (r2 as _Failed).message,
      'dusb：控制面 helper 已拆除（resetBackend 路径），请求不可发',
      reason: '维持拆除态（重入不得改写通道死亡形态）',
    );
  });

  test('就绪冲刷路径自身意外抛：then 链兜底入失败载体（#46a）', () async {
    final queue = harness.queue();
    final p1 = queue.call(const _Ping(1));
    final helper = harness.helpers.single;
    // An unexpected throw in the flush path outside send (a send throw is already contained): reading isReady throws.
    helper.throwInIsReady = true;
    helper.markReady();
    // Old-code red face: the Future returned by then was dropped, producing an unhandled async error (and a hung request).
    final r1 = await p1;
    expect(r1, isA<_Failed>());
    expect((r1 as _Failed).notExecuted, isTrue, reason: '未达 helper → 未执行');
    expect(
      r1.message,
      'dusb：控制面 helper 孵化失败：Bad state: dusb：控制面 helper 冲刷路径意外抛（测试剧本）',
      reason: 'then 链兜底经 _failAll 入载体（error 内联）',
    );
  });
}
