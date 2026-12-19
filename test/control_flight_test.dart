// Direct unit tests for ControlFlightLedger (the dispose-mutex protocol
// skeleton shared by the macOS/Linux control planes), driven through an
// injectable channel with scripted replies. Covers four groups: swept
// synthetic Cancelled, lateSideEffects swallowing (the defensive path),
// the settled wait face, and invalidation-window open/close ordering with
// a guaranteed close on both branches. Fully in-process, no FFI.
//
// The swept Cancelled message and exception type are pinned to the exact
// literals embedded in both handle implementations, and the window-close
// position is pinned to a single order: close after apply.
import 'dart:async';

import 'package:dusb/src/backend/control_flight.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

// ----- Test vehicle (minimal sealed family; the ledger is generic over Call/Result and needs no platform pieces) -----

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

/// Scripted channel: records arrivals and exposes a manual reply face.
final class _Harness {
  /// Calls that arrived so far (asserted in arrival order).
  final List<_Call> calls = [];

  /// Reply completer per call; completing one stands in for the real reply arriving.
  final List<Completer<_Result>> waiters = [];

  Future<_Result> channel(_Call call) {
    calls.add(call);
    final completer = Completer<_Result>();
    waiters.add(completer);
    return completer.future;
  }

  ControlFlightLedger<_Call, _Result> ledger({
    ControlInvalidationWindow? invalidationWindow,
  }) => ControlFlightLedger<_Call, _Result>(
    channel,
    invalidationWindow: invalidationWindow,
  );
}

/// The swept synthetic Cancelled message, pinned verbatim as a zero-drift contract.
final _cancelledMessage =
    'dusb：句柄已 close——在飞控制类设备级操作以 Cancelled 终结'
    '（async-semantics §8.2）';

Matcher _cancelledMatcher() => isA<UsbTransferCancelledException>().having(
  (e) => e.message,
  'message',
  _cancelledMessage,
);

void main() {
  group('0172 flight 账本：swept 合成 Cancelled（§8.2 扫尾）', () {
    test('cancelScope 在飞以 Cancelled 合成终结（文案字面钉）', () async {
      final h = _Harness();
      final ledger = h.ledger();
      var applied = false;
      final future = ledger.roundTrip<void>(
        const _Ping(1),
        cancelScope: true,
        apply: (_) {
          applied =
              true; // A late real reply only runs lateSideEffects; apply must stay unreachable.
        },
      );
      // No reply yet means the real response is in flight; sweeping synthesizes the outcome synchronously (dispose initiation side).
      ledger.sweepCancelScope();
      await expectLater(future, throwsA(_cancelledMatcher()));
      expect(applied, isFalse);
      expect(h.calls.single, isA<_Ping>());
    });

    test('非 cancelScope 成员不扫（自然终结——reset/claim 族）', () async {
      final h = _Harness();
      final ledger = h.ledger();
      final future = ledger.roundTrip<int>(
        const _Ping(2),
        cancelScope: false,
        apply: (reply) => (reply as _Ok).tag,
      );
      ledger.sweepCancelScope();
      h.waiters.single.complete(const _Ok(2));
      expect(await future, 2);
    });

    test('扫尾幂等（二次扫尾 no-op——先成立者胜）', () async {
      final h = _Harness();
      final ledger = h.ledger();
      final future = ledger.roundTrip<void>(
        const _Ping(3),
        cancelScope: true,
        apply: (_) {},
      );
      ledger.sweepCancelScope();
      ledger
          .sweepCancelScope(); // Idempotent: a repeated sweep must not complete the future twice.
      await expectLater(future, throwsA(_cancelledMatcher()));
    });

    test('swept 后迟到真响应：用户面不改写（§4.2）、迟到跑 lateSideEffects', () async {
      final h = _Harness();
      final ledger = h.ledger();
      final lateTags = <int>[];
      final future = ledger.roundTrip<void>(
        const _Ping(4),
        cancelScope: true,
        apply: (_) => fail('swept 后 apply 不可达'),
        lateSideEffects: (reply) => lateTags.add((reply as _Ok).tag),
      );
      ledger.sweepCancelScope();
      await expectLater(future, throwsA(_cancelledMatcher()));
      h.waiters.single.complete(const _Ok(4)); // The late real reply.
      await ledger.awaitInFlight();
      expect(lateTags, [4]);
    });
  });

  group('0172 flight 账本：lateSideEffects 吞除（防御路径首次可测）', () {
    test('吞除——迟到应用抛出无 ZONE 崩溃、settled 仍完结（dispose 等待面不悬置）', () async {
      final h = _Harness();
      final ledger = h.ledger();
      var lateRan = false;
      final future = ledger.roundTrip<void>(
        const _Ping(5),
        cancelScope: true,
        apply: (_) => fail('swept 后 apply 不可达'),
        lateSideEffects: (_) {
          lateRan = true;
          throw StateError('dusb：lateSideEffects 意外抛出（测试剧本）');
        },
      );
      ledger.sweepCancelScope();
      await expectLater(future, throwsA(_cancelledMatcher()));
      h.waiters.single.complete(const _Ok(5));
      // Without the swallow, the throw would escape into an unlistened future
      // (a zone-level crash) and the settled wait would hang; the test
      // timeout catches that failure mode.
      await ledger.awaitInFlight();
      expect(lateRan, isTrue);
    });
  });

  group('0172 flight 账本：settled 等待面（dispose 等待）', () {
    test('空表即答（无在飞时 dispose 等待直达）', () async {
      final h = _Harness();
      final ledger = h.ledger();
      await ledger.awaitInFlight();
    });

    test('真响应到达后完结；表内清空（后续等待即答）', () async {
      final h = _Harness();
      final ledger = h.ledger();
      final future = ledger.roundTrip<int>(
        const _Ping(6),
        cancelScope: false,
        apply: (reply) => (reply as _Ok).tag,
      );
      var settled = false;
      final waiting = ledger.awaitInFlight().then((_) => settled = true);
      expect(
        settled,
        isFalse,
      ); // Reply not yet arrived: the wait face stays pending.
      h.waiters.single.complete(const _Ok(6));
      expect(await future, 6);
      await waiting;
      expect(settled, isTrue);
      await ledger.awaitInFlight(); // Table now empty: resolves immediately.
    });

    test('通道失败亦完结（onError 分支同覆盖）', () async {
      final h = _Harness();
      final ledger = h.ledger();
      final future = ledger.roundTrip<void>(
        const _Ping(7),
        cancelScope: false,
        apply: (_) {},
      );
      h.waiters.single.completeError(StateError('dusb：通道失败（测试剧本）'));
      await expectLater(future, throwsStateError);
      await ledger.awaitInFlight();
    });

    test('apply 抛出路由用户面、settled 仍完结', () async {
      final h = _Harness();
      final ledger = h.ledger();
      final future = ledger.roundTrip<void>(
        const _Ping(8),
        cancelScope: false,
        apply: (_) => throw StateError('dusb：apply 抛出（测试剧本）'),
      );
      h.waiters.single.complete(const _Ok(8));
      await expectLater(future, throwsStateError);
      await ledger.awaitInFlight();
    });

    test('swept + 通道失败：用户面维持 Cancelled（先成立者胜）、settled 完结', () async {
      final h = _Harness();
      final ledger = h.ledger();
      final future = ledger.roundTrip<void>(
        const _Ping(9),
        cancelScope: true,
        apply: (_) {},
      );
      ledger.sweepCancelScope();
      h.waiters.single.completeError(StateError('dusb：通道失败（测试剧本）'));
      await expectLater(future, throwsA(_cancelledMatcher()));
      await ledger.awaitInFlight();
    });
  });

  group('0172 flight 账本：invalidation 窗口开合次序与两分支必合', () {
    test('成功分支：发送同步段开窗、apply 后合窗（深审补丁 a 统一位）', () async {
      final h = _Harness();
      final events = <String>[];
      final ledger = h.ledger(
        invalidationWindow: (
          open: () => events.add('open'),
          close: () => events.add('close'),
        ),
      );
      final future = ledger.roundTrip<void>(
        const _Ping(10),
        cancelScope: true,
        invalidating: true,
        apply: (_) => events.add('apply'),
      );
      // The window opens in the synchronous send section (before the channel Future exists), so the busy-gate guard takes effect immediately.
      expect(events, ['open']);
      h.waiters.single.complete(const _Ok(10));
      await future;
      expect(events, ['open', 'apply', 'close']);
    });

    test('失败分支：onError 合窗必达（合窗先于用户面错误投递）', () async {
      final h = _Harness();
      final events = <String>[];
      final ledger = h.ledger(
        invalidationWindow: (
          open: () => events.add('open'),
          close: () => events.add('close'),
        ),
      );
      final future = ledger.roundTrip<void>(
        const _Ping(11),
        cancelScope: false,
        invalidating: true,
        apply: (_) => fail('失败分支 apply 不可达'),
      );
      expect(events, ['open']);
      h.waiters.single.completeError(StateError('dusb：通道失败（测试剧本）'));
      await expectLater(future, throwsStateError);
      expect(events, ['open', 'close']);
    });

    test('swept 迟到应用分支：lateSideEffects 后合窗必达（0125 批后追记语义）', () async {
      final h = _Harness();
      final events = <String>[];
      final ledger = h.ledger(
        invalidationWindow: (
          open: () => events.add('open'),
          close: () => events.add('close'),
        ),
      );
      final future = ledger.roundTrip<void>(
        const _Ping(12),
        cancelScope: true,
        invalidating: true,
        apply: (_) => fail('swept 后 apply 不可达'),
        lateSideEffects: (_) => events.add('late'),
      );
      ledger.sweepCancelScope();
      await expectLater(future, throwsA(_cancelledMatcher()));
      h.waiters.single.complete(const _Ok(12));
      await ledger.awaitInFlight();
      expect(events, ['open', 'late', 'close']);
    });

    test('非 invalidating 往返零触钩子', () async {
      final h = _Harness();
      final events = <String>[];
      final ledger = h.ledger(
        invalidationWindow: (
          open: () => events.add('open'),
          close: () => events.add('close'),
        ),
      );
      final future = ledger.roundTrip<void>(
        const _Ping(13),
        cancelScope: true,
        apply: (_) {},
      );
      h.waiters.single.complete(const _Ok(13));
      await future;
      expect(events, isEmpty);
    });

    test('缺省 no-op 窗口对：invalidating 往返无钩子亦零崩溃', () async {
      final h = _Harness();
      final ledger = h
          .ledger(); // No invalidationWindow: the default is a no-op pair.
      final future = ledger.roundTrip<int>(
        const _Ping(14),
        cancelScope: false,
        invalidating: true,
        apply: (reply) => (reply as _Ok).tag,
      );
      h.waiters.single.complete(const _Ok(14));
      expect(await future, 14);
      await ledger.awaitInFlight();
    });
  });
}
