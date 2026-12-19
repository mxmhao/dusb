// Hotplug core regression: per-id alternate normalization (same-state
// Detached dropped, same-state Connected passed through with its
// arrival-time view), orphan Detached passed through, re-enumeration
// pairs delivered in full, watch-reset clearing the whole table, the
// watch-then-list two-leg model (putIfAbsent merge, event-view
// replacement, snapshot-window tombstones preventing revival), the four
// merged-mode scenarios (synthetic Connected / window tombstone /
// state-machine snapshot initial state / snapshot-leg failure, the last
// one including delivery-before-error order via the asyncSnapshotLeg
// knob), registration failures surfacing as stream errors, lazy
// registration, cancel releasing resources, and the disconnect ordering
// guarantee (in-flight transfers settle before the event is delivered).
//
// Fake injected, everything through the public API (debug counters via
// the @visibleForTesting exports of src/hotplug_core.dart). Per-case
// isolation as in bulk_transfer_test: resetBackend before and after.
import 'dart:async';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/backend.dart';
import 'package:dusb/src/handle.dart' show finalizeDisconnectedHandles;
import 'package:dusb/src/hotplug_core.dart'
    show
        debugDroppedDetachedTotal,
        debugWatchResetTotal,
        resetHotplugDebugCounters;
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';
import 'helpers/fake_backend.dart';

/// Bulk device (the disconnect group needs a full vector device for
/// open/claim/submit).
FakeDevice _bulkDevice() => fakeDeviceFromVector(
  loadDescriptorVectors().singleWhere(
    (v) => v.name == 'golden-usb-flash-datatraveler-3.0',
  ),
);

/// Same vector with control transfers held (the injection carrier for
/// device-level in-flight work — built directly via FakeDevice since
/// fakeDeviceFromVector has no such parameter).
FakeDevice _heldBulkDevice() {
  final v = loadDescriptorVectors().singleWhere(
    (v) => v.name == 'golden-usb-flash-datatraveler-3.0',
  );
  final plain = fakeDeviceFromVector(v);
  return FakeDevice(
    info: plain.info,
    descriptors: {
      (1, 0): v.deviceDescriptor,
      for (final (i, cfg) in v.configurations.indexed) (2, i): cfg.$2,
    },
    strings: v.strings,
    holdControlTransfers: true,
  );
}

/// Event collector: waits for the stream to go quiet (two event-loop
/// turns with no new events) before snapshotting.
Future<List<UsbHotplugEvent>> _drain(Stream<UsbHotplugEvent> stream) async {
  final events = <UsbHotplugEvent>[];
  final sub = stream.listen(events.add);
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
  await sub.cancel();
  return events;
}

void main() {
  setUp(() {
    resetBackend();
    resetHotplugDebugCounters();
  });
  tearDown(() {
    resetBackend();
    resetHotplugDebugCounters();
  });

  group('生命周期（§2.1-§2.4）', () {
    test('惰性注册：未 listen 不占用注册；listen 后注册生效', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final stream = watchDevices(); // return value not subscribed
      expect(fake.watcherCount, 0, reason: '未订阅零资源占用（§2.2）');
      final sub = stream.listen((_) {});
      expect(fake.watcherCount, 1);
      await sub.cancel();
      expect(fake.watcherCount, 0, reason: 'cancel 释放全部注册资源（§2.4）');
    });

    test('增量流：订阅不回放存量（§1.3）', () async {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      debugBackend = fake;
      final events = await _drain(watchDevices());
      expect(events, isEmpty);
    });

    test('注册失败（同步抛通道）：流错误交付并关闭、不重抛（§2.3）', () async {
      debugBackend = _WatchFailsBackend();
      final events = <UsbHotplugEvent>[];
      final errors = <Object>[];
      final done = Completer<void>();
      final sub = watchDevices().listen(
        events.add,
        onError: (Object e) => errors.add(e),
        onDone: done.complete,
      );
      await done.future;
      await sub.cancel();
      expect(events, isEmpty);
      expect(errors, hasLength(1));
      expect(errors.single, isA<UsbUnknownException>());
    });

    test('注册失败（BackendWatchFailed 通道，异步编排后端）', () async {
      final backend = _WatchFailsLateBackend();
      debugBackend = backend;
      final errors = <Object>[];
      final done = Completer<void>();
      final sub = watchDevices().listen(
        (_) {},
        onError: (Object e) => errors.add(e),
        onDone: done.complete,
      );
      await done.future;
      await sub.cancel();
      expect(errors.single, isA<StateError>());
    });
  });

  group('规整化状态机（§4）', () {
    test('plug/unplug 交替各一次（P5 判定面）', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final a = demoAnchor();
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.plug(a);
      fake.unplug(a);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events, hasLength(2));
      expect(events[0], isA<UsbDeviceConnected>());
      expect(events[1], isA<UsbDeviceDisconnected>());
      expect(debugDroppedDetachedTotal, 0);
    });

    test('同态 Detached 静默丢弃 + Debug 计数（§4.1/§4.7）', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final a = demoAnchor();
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.unplug(a); // orphan passed through
      fake.unplug(a); // same-state drop
      fake.unplug(a); // same-state drop
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
      expect(debugDroppedDetachedTotal, 2);
    });

    test('同态 Connected 放行且各携到达时视图（§4.1/§4.6，0070）', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final v1 = demoAnchor();
      final v2 = FakeDevice(
        info: fakeLinuxInfo(
          id: v1.info.id, // same id (same nativeKey), fresh view
          deviceAddress: 3,
          vendorId: v1.info.vendorId,
          productId: v1.info.productId,
          deviceClass: 0,
          deviceSubclass: 0,
          deviceProtocol: 0,
          usbVersion: 0x0210,
          deviceVersion: 0x0100,
          speed: UsbSpeed.high,
          product: 'DataTraveler 3.0 (renamed)',
        ),
      );
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.plug(v1);
      fake.plug(v2);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      final connected = events.whereType<UsbDeviceConnected>().toList();
      expect(connected, hasLength(2));
      expect(connected[0].device.product, 'DataTraveler 3.0');
      expect(
        connected[1].device.product,
        'DataTraveler 3.0 (renamed)',
        reason: '重复 Connected 携带各自到达时的视图（§4.6）',
      );
    });

    test('孤儿 Detached 放行、不视为错误（§4.3）', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.unplug(demoAnchor());
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events.single, isA<UsbDeviceDisconnected>());
    });

    test('重枚举交替对完整交付不折叠（§4.2——Disconnected + Connected）', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final old = demoAnchor(nativeKey: 1);
      final renewed = demoAnchor(
        nativeKey: 2,
      ); // re-enumeration = new registry entry ID
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.plug(old);
      await Future<void>.delayed(Duration.zero);
      fake.unplug(old);
      fake.plug(renewed);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events, hasLength(3));
      expect(events[0], isA<UsbDeviceConnected>());
      expect(events[1], isA<UsbDeviceDisconnected>());
      expect(events[2], isA<UsbDeviceConnected>());
      expect(
        (events[2] as UsbDeviceConnected).device.id,
        isNot((events[0] as UsbDeviceConnected).device.id),
        reason: '重枚举换新 id（hotplug §3.3 macOS 必不同）',
      );
    });

    test('ENOBUFS 全表复位：其后首事件按未知态放行 + 复位计数（§8.1/§4.7）', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final a = demoAnchor();
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.plug(a);
      fake.invalidateWatch();
      fake.unplug(
        a,
      ); // first event after reset in unknown state → passed through
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
      expect(debugWatchResetTotal, 1);
      expect(debugDroppedDetachedTotal, 0);
    });

    test('复位语义效果的判别面（测试审查批——原测只钉计数器，清表与否均绿）'
        '：detached 态经复位后同 id 再 Detached 须放行', () async {
      // Discriminating sequence: plug → unplug (state = detached, first
      // event delivered) → invalidate (table cleared) → unplug again.
      // Cleared table = unknown-state orphan passed through (second event
      // delivered, zero drops); uncleared table = same-state Detached
      // dropped (one event, one drop).
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final a = demoAnchor();
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.plug(a);
      fake.unplug(a);
      fake.invalidateWatch();
      fake.unplug(a);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(
        events.whereType<UsbDeviceDisconnected>(),
        hasLength(2),
        reason: '复位清表：第二枚 Detached 按未知态放行（表未清则同态丢弃）',
      );
      expect(debugDroppedDetachedTotal, 0);
      expect(debugWatchResetTotal, 1);
    });

    test('复位后首枚 Connected 携新视图（§8.1 × §4.6——0078-C5 多报窗口'
        ' add→add 交错的库侧对位，测试审查批）', () async {
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final v1 = demoAnchor();
      final v2 = FakeDevice(
        info: fakeLinuxInfo(
          id: v1.info.id,
          deviceAddress: 3,
          vendorId: v1.info.vendorId,
          productId: v1.info.productId,
          deviceClass: 0,
          deviceSubclass: 0,
          deviceProtocol: 0,
          usbVersion: 0x0210,
          deviceVersion: 0x0100,
          speed: UsbSpeed.high,
          product: 'DataTraveler 3.0 (post-reset)',
        ),
      );
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen(events.add);
      fake.plug(v1);
      fake.invalidateWatch();
      fake.plug(
        v2,
      ); // first event after reset in unknown state → passed through
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      final connected = events.whereType<UsbDeviceConnected>().toList();
      expect(connected, hasLength(2));
      expect(connected[1].device.product, 'DataTraveler 3.0 (post-reset)');
      expect(debugWatchResetTotal, 1);
    });

    test('cancel 销毁状态表的判别面（§4.4——测试审查批：重订阅首事件在'
        '「表销毁」与「表残留」下形态不同）', () async {
      // Discriminating sequence: plug → unplug (state = detached) →
      // cancel → resubscribe → unplug again. Table destroyed on cancel =
      // unknown-state orphan passed through (Detached delivered); table
      // left over = same-state drop (not delivered, drop counter +1).
      final fake = FakeUsbBackend();
      debugBackend = fake;
      final a = demoAnchor();
      final events1 = <UsbHotplugEvent>[];
      final sub1 = watchDevices().listen(events1.add);
      fake.plug(a);
      fake.unplug(a);
      await Future<void>.delayed(Duration.zero);
      await sub1.cancel();

      final events2 = <UsbHotplugEvent>[];
      final sub2 = watchDevices().listen(events2.add);
      fake.unplug(
        a,
      ); // new session: first event passed through as unknown state
      await Future<void>.delayed(Duration.zero);
      await sub2.cancel();
      expect(
        events2.whereType<UsbDeviceDisconnected>(),
        hasLength(1),
        reason: '状态表随订阅销毁（§4.4）——残留则同态丢弃',
      );
      expect(debugDroppedDetachedTotal, 0);
    });
  });

  group('两腿模型与官方 recipe 行为面（§3/§9）', () {
    test('先 watch 再 list：重叠以事件视图替换 + putIfAbsent 并入（§3.2/§9）', () async {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      debugBackend = fake;

      // The canonical consumer recipe, verbatim (event views replace
      // unconditionally + putIfAbsent).
      final devices = <UsbDeviceId, UsbDevice>{};
      final deadDuringSnapshot = <UsbDeviceId>{};
      UsbDeviceId? renewedEventId;
      final sub = watchDevices().listen((e) {
        switch (e) {
          case UsbDeviceConnected(:final device):
            devices[device.id] = device;
            renewedEventId ??= device.id;
            deadDuringSnapshot.remove(device.id);
          case UsbDeviceDisconnected(:final id):
            devices.remove(id);
            deadDuringSnapshot.add(id);
        }
      });
      // A Connected arrives inside the window (before the snapshot
      // returns — the snapshot merge must not overwrite its view).
      final renewed = demoAnchor(nativeKey: 9);
      fake.plug(renewed);
      await Future<void>.delayed(Duration.zero);
      for (final d in await listDevices()) {
        devices.putIfAbsent(d.id, () => d);
      }
      deadDuringSnapshot.forEach(devices.remove);
      deadDuringSnapshot.clear();
      await sub.cancel();

      expect(devices.length, 2);
      expect(
        devices[renewedEventId]?.deviceAddress,
        renewed.info.deviceAddress,
        reason: '窗口事件视图胜出（putIfAbsent 不覆盖——§3.2）',
      );
    });

    test('墓碑防复活序（0069）：拔出事件先到、快照后并入不得复活', () async {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      debugBackend = fake;
      final a = fake.devices.single;

      final devices = <UsbDeviceId, UsbDevice>{};
      final deadDuringSnapshot = <UsbDeviceId>{};
      final sub = watchDevices().listen((e) {
        switch (e) {
          case UsbDeviceConnected(:final device):
            devices[device.id] = device;
            deadDuringSnapshot.remove(device.id);
          case UsbDeviceDisconnected(:final id):
            devices.remove(id);
            deadDuringSnapshot.add(id);
        }
      });
      // The snapshot data was taken during listen's synchronous section
      // (including a); the unplug happens in the synchronous window before
      // event delivery — the recipe's tombstone interleaving.
      fake.unplug(a);
      for (final d in await listDevices()) {
        devices.putIfAbsent(d.id, () => d); // snapshot no longer contains a
      }
      deadDuringSnapshot.forEach(devices.remove);
      deadDuringSnapshot.clear();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(devices, isEmpty, reason: '拔出先到 + 快照后返回：墓碑 + 即时表移除双保险防复活');
    });
  });

  group('合并模式（§2.7，0095/0097）', () {
    test('场景 1：快照 id 各发一枚合成 Connected（快照视图）', () async {
      final a = demoAnchor(nativeKey: 1);
      final b = demoAnchor(nativeKey: 2);
      final fake = FakeUsbBackend(devices: [a, b]);
      debugBackend = fake;
      final events = await _drain(watchDevices(includeExisting: true));
      final connected = events.whereType<UsbDeviceConnected>().toList();
      expect(connected, hasLength(2), reason: '每台在位设备恰一枚合成');
      expect(connected.map((e) => e.device.deviceAddress).toSet(), {
        a.info.deviceAddress,
        b.info.deviceAddress,
      });
    });

    test('场景 2：窗口墓碑——窗口内 Detached 的快照 id 不合成（其后再插照常放行）', () async {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      debugBackend = fake;
      final a = fake.devices.single;
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices(includeExisting: true).listen(events.add);
      // Snapshot data already taken (listen's synchronous section includes
      // a); a window-period unplug → the Detached enters the buffer.
      fake.unplug(a);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(
        events.whereType<UsbDeviceConnected>(),
        isEmpty,
        reason: '窗口内有事件的快照 id 不合成（墓碑内化，0069/0097）',
      );
      expect(
        events.whereType<UsbDeviceDisconnected>(),
        hasLength(1),
        reason: '窗口期真实事件照常交付',
      );

      // A later re-plug is passed through normally (the tombstone does
      // not swallow subsequent real events).
      final events2 = <UsbHotplugEvent>[];
      final sub2 = watchDevices().listen(events2.add);
      fake.plug(a);
      await Future<void>.delayed(Duration.zero);
      await sub2.cancel();
      expect(events2.whereType<UsbDeviceConnected>(), hasLength(1));
    });

    test('场景 2 续：窗口内 Connected 的快照 id 不合成、真实事件视图胜出', () async {
      final fake = FakeUsbBackend(devices: [demoAnchor(nativeKey: 1)]);
      debugBackend = fake;
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices(includeExisting: true).listen(events.add);
      // A fresh view arriving inside the window (same id arriving twice).
      final fresh = demoAnchor(nativeKey: 1);
      fake.plug(
        FakeDevice(
          info: fakeLinuxInfo(
            id: fresh.info.id,
            deviceAddress: 7,
            vendorId: fresh.info.vendorId,
            productId: fresh.info.productId,
            deviceClass: 0,
            deviceSubclass: 0,
            deviceProtocol: 0,
            usbVersion: 0x0210,
            deviceVersion: 0x0100,
            speed: UsbSpeed.high,
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      final connected = events.whereType<UsbDeviceConnected>().toList();
      expect(connected, hasLength(1), reason: '合成抑制（窗口内有事件）——只见真实事件');
      expect(
        connected.single.device.deviceAddress,
        7,
        reason: '真实事件视图胜出（0097）',
      );
    });

    test('场景 3：状态机快照初态——baselined id 其后 Detached 放行', () async {
      final fake = FakeUsbBackend(devices: [demoAnchor()]);
      debugBackend = fake;
      final a = fake.devices.single;
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices(includeExisting: true).listen(events.add);
      await Future<void>.delayed(Duration.zero);
      // The synthetic event has been delivered and the state machine
      // records attached → the unplug is passed through by alternation
      // (a wrong detached initial state would drop this event — the
      // tombstone discriminator).
      fake.unplug(a);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
      expect(debugDroppedDetachedTotal, 0);
    });

    test('场景 4：快照腿失败——流错误交付并关闭（§2.7）', () async {
      final fake = FakeUsbBackend(enumerationDenied: true);
      debugBackend = fake;
      final errors = <Object>[];
      final done = Completer<void>();
      final sub = watchDevices(includeExisting: true).listen(
        (_) {},
        onError: (Object e) => errors.add(e),
        onDone: done.complete,
      );
      await done.future;
      await sub.cancel();
      expect(errors.single, isA<UsbPermissionDeniedException>());
      expect(fake.watcherCount, 0, reason: '关流释放注册（无半合并态）');
      // Note: with the default (asyncSnapshotLeg off) the snapshot is a
      // synchronous primitive — the failure happens inside listen's
      // synchronous section and no window event can be injected; the
      // delivery-order criterion is carried by the knob-on case below.
      // This case pins the knob-off contract (stream closes, resources
      // released).
    });

    test('场景 4（asyncSnapshotLeg 开）：快照腿失败——窗口期事件先行交付、'
        '再以错误关流（§2.7 后半交付序）', () async {
      final fake = FakeUsbBackend(enumerationDenied: true)
        ..asyncSnapshotLeg = true;
      debugBackend = fake;
      final fresh = demoAnchor(nativeKey: 7);
      final log =
          <
            String
          >[]; // delivery order: window event first, erroring close second
      final connected = <UsbDeviceConnected>[];
      final errors = <Object>[];
      final done = Completer<void>();
      final sub = watchDevices(includeExisting: true).listen(
        (e) {
          log.add('event');
          if (e is UsbDeviceConnected) connected.add(e);
        },
        onError: (Object e) {
          log.add('error');
          errors.add(e);
        },
        onDone: done.complete,
      );
      // Window injection: arrives within the event-loop turn the snapshot
      // yields — it enters the window buffer first (the delayed Timer is
      // created after listen's synchronous section, so this injection's
      // delivery Timer expires first).
      fake.plug(fresh);
      await done.future;
      await sub.cancel();

      expect(
        log,
        ['event', 'error'],
        reason:
            '§2.7 后半字面判据：已缓冲的窗口期事件先行交付、'
            '再以错误关流（真实热插事件不随流蒸发）',
      );
      expect(connected, hasLength(1));
      expect(
        connected.single.device.id.portChain,
        fresh.info.id.portChain,
        reason:
            '交付的是窗口期真实事件（视图 = 事件腿，非快照合成；'
            '公开 id 视图 = portChain）',
      );
      expect(errors.single, isA<UsbPermissionDeniedException>());
      expect(fake.watcherCount, 0, reason: '关流释放注册（无半合并态）');
    });
  });

  group('断连顺序强保证（§6.1）', () {
    test('核心侧批量终结：finalizeDisconnectedHandles 合成终结在飞', () async {
      final fake = FakeUsbBackend(devices: [_bulkDevice()]);
      debugBackend = fake;
      final a = fake.devices.single;
      final device = (await listDevices()).single;
      final handle = await device.open();
      final iface = await handle.claimInterface(0);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;
      final pending = inEp.submit(
        512,
      ); // no script step: stays pending (512 = mps-aligned)

      // Hits the core-side synthetic settlement directly (the first step
      // the hotplug core takes on BackendDeviceLeft — the fallback when a
      // real platform's terminated completions lag behind NoDevice).
      finalizeDisconnectedHandles(a.info.id);
      await expectLater(
        pending,
        throwsA(isA<UsbTransferDisconnectedException>()),
      );
      await handle.close();
    });

    test('全链（unplug）：句柄在飞终结 + 事件交付，序成立', () async {
      final fake = FakeUsbBackend(devices: [_bulkDevice()]);
      debugBackend = fake;
      final a = fake.devices.single;
      final device = (await listDevices()).single;
      final handle = await device.open();
      final iface = await handle.claimInterface(0);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;
      final pending = inEp.submit(512);
      // Settlement probe: the completion microtask runs before the event
      // (a Timer macrotask) — reading true inside the event handler means
      // "settled first" holds. onError swallows to avoid unhandled
      // errors.
      var settled = false;
      pending.then<void>(
        (_) {},
        onError: (_) {
          settled = true;
        },
      );
      var settledAtEvent = false;
      final events = <UsbHotplugEvent>[];
      final sub = watchDevices().listen((e) {
        if (e is UsbDeviceDisconnected) settledAtEvent = settled;
        events.add(e);
      });

      fake.unplug(a);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(events.whereType<UsbDeviceDisconnected>(), hasLength(1));
      expect(settledAtEvent, true, reason: '事件处理器运行时在飞 Future 必须已先行终结（§6.1）');
      await expectLater(
        pending,
        throwsA(isA<UsbTransferDisconnectedException>()),
      );
    });

    test('核心侧终结接线的判别面（测试审查批）：关掉后端侧批量终结后'
        '在飞传输仍先于事件终结', () async {
      // fake.unplug's backendSideFinalize=false knob hands settlement
      // responsibility over — finalizeDisconnectedHandles inside the
      // hotplug_core event handler (the core-side last line of defense)
      // becomes the sole settlement source. The fake's double settlement
      // used to mask this wiring.
      final fake = FakeUsbBackend(devices: [_bulkDevice()]);
      debugBackend = fake;
      final a = fake.devices.single;
      final device = (await listDevices()).single;
      final handle = await device.open();
      final iface = await handle.claimInterface(0);
      final inEp = iface.endpoint(0x81) as UsbInEndpoint;
      final pending = inEp.submit(512);
      var settled = false;
      pending.then<void>(
        (_) {},
        onError: (_) {
          settled = true;
        },
      );
      var settledAtEvent = false;
      final sub = watchDevices().listen((e) {
        if (e is UsbDeviceDisconnected) settledAtEvent = settled;
      });

      fake.unplug(a, backendSideFinalize: false);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(
        settledAtEvent,
        true,
        reason: '核心侧 finalize 是唯一终结源时，事件前终结仍成立（§6.1 接线）',
      );
      await expectLater(
        pending,
        throwsA(isA<UsbTransferDisconnectedException>()),
      );
    });

    test('设备级在飞（挂起控制）的终结载体 = 后端两信号源（§6.5 延伸的'
        '设计边界——测试审查批立档）', () async {
      // Design boundary note: the core's finalizeDisconnectedHandles only
      // covers the transfer registry; device-level in-flight work (here a
      // controlTransferIn held by holdControlTransfers) is settled by
      // backend signals (a real platform = kernel completion codes; the
      // fake's default unplug _settleControls models them). This test
      // pins the default shape: the backend signal lands before the event
      // with the device-level UsbDisconnectedException type.
      final held = _heldBulkDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final a = fake.devices.single;
      final device = (await listDevices()).single;
      final handle = await device.open();

      final ctrl = handle.controlTransferIn(
        UsbControlRequest(
          type: UsbRequestType.standard,
          recipient: UsbRecipient.device,
          request: 0,
        ),
        2,
        timeout: null,
      );
      var settled = false;
      ctrl.then<void>(
        (_) {
          settled = true;
        },
        onError: (_) {
          settled = true;
        },
      );
      var settledAtEvent = false;
      final sub = watchDevices().listen((e) {
        if (e is UsbDeviceDisconnected) settledAtEvent = settled;
      });

      fake.unplug(
        a,
      ); // default knob: backend-side _settleControls models the kernel completion
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(settledAtEvent, true, reason: '后端信号模型：设备级在飞先于事件终结（§6.5 延伸的载体面）');
      await expectLater(
        ctrl,
        throwsA(
          isA<UsbDisconnectedException>().having(
            (e) => e,
            '设备级型（非传输族）',
            isNot(isA<UsbTransferDisconnectedException>()),
          ),
        ),
      );
    });

    test('§6.4 核心兑现（0162 裁定 C）：关掉后端侧终结后设备级在飞仍先行'
        '终结——核心账本为兜底终结源', () async {
      // The handle layer's device-level operation ledger synthesizes
      // UsbDisconnectedException during disconnect batch settlement
      // (first settlement wins, late real callbacks discarded) — the
      // previous test pins the backend-signal carrier with the knob on
      // default; this test turns the knob off so the core ledger is the
      // sole settlement source.
      final held = _heldBulkDevice();
      final fake = FakeUsbBackend(devices: [held]);
      debugBackend = fake;
      final a = fake.devices.single;
      final device = (await listDevices()).single;
      final handle = await device.open();

      // Two device-level in-flight legs: IN + OUT control transfers (the
      // hold gate applies to them; the getDescriptor family reads
      // directly in the fake and is not gated — the open chain depends
      // on it).
      final req = UsbControlRequest(
        type: UsbRequestType.standard,
        recipient: UsbRecipient.device,
        request: 0,
      );
      final ctrl = handle.controlTransferIn(req, 2, timeout: null);
      final ctrlOut = handle.controlTransferOut(req, timeout: null);
      var ctrlSettled = false;
      var outSettled = false;
      ctrl.then<void>((_) {}, onError: (_) => ctrlSettled = true);
      ctrlOut.then<void>((_) {}, onError: (_) => outSettled = true);
      var ctrlAtEvent = false;
      var outAtEvent = false;
      final sub = watchDevices().listen((e) {
        if (e is UsbDeviceDisconnected) {
          ctrlAtEvent = ctrlSettled;
          outAtEvent = outSettled;
        }
      });

      fake.unplug(
        a,
        backendSideFinalize: false,
      ); // backend-side settlement yields
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(ctrlAtEvent, true, reason: '核心账本：控制传输先于事件终结（§6.4 安全清理承诺）');
      expect(outAtEvent, true, reason: '双向控制传输同款先行终结（账本按操作逐条登记）');
      await expectLater(
        ctrl,
        throwsA(
          isA<UsbDisconnectedException>().having(
            (e) => e,
            '设备级型（非传输族）',
            isNot(isA<UsbTransferDisconnectedException>()),
          ),
        ),
      );
      await expectLater(ctrlOut, throwsA(isA<UsbDisconnectedException>()));
    });
  });
}

// ---------------------------------------------------------------------------
// Test-local backends (injection surfaces for the two registration-failure
// channels)
// ---------------------------------------------------------------------------

/// The watchDevices primitive throws synchronously (the Linux netlink
/// socket-creation failure shape).
class _WatchFailsBackend implements UsbBackend {
  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) => throw const UsbUnknownException('test: registration fails');

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unexpected: ${invocation.memberName}');
}

/// watchDevices returns a handle normally, then asynchronously delivers
/// BackendWatchFailed (the macOS shape where registration fails after the
/// pump is ready).
class _WatchFailsLateBackend implements UsbBackend {
  final FakeUsbBackend inner = FakeUsbBackend();

  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) {
    final reg = _RawReg();
    Timer.run(
      () => onEvent(
        BackendWatchFailed(StateError('test: late registration failure')),
      ),
    );
    return reg;
  }

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unexpected: ${invocation.memberName}');
}

class _RawReg implements BackendWatchHandle {
  @override
  void stop() {}
}
