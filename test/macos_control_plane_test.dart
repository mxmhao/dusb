// macOS control-plane helper: error-mapping pure functions plus host
// protocol regressions.
//
// Pure Dart layer (no dylib touched: iokit_c.dart top-level bindings are
// lazily evaluated, the mapping functions are pure logic, and the helper
// body makes no FFI calls for the no-op family (detach/attach)), so this
// runs in CI on all platforms. Owning-side state machine regressions
// (guards/sweeps/mutex protocol) live in macos_control_backend_test.dart
// (macOS-gated: attaching an event source to the pump needs a real
// CFRunLoopSource).
import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:dusb/src/backend/macos/iokit_c.dart'
    show
        kIOReturnExclusiveAccess,
        kIOReturnNoDevice,
        kIOReturnNotOpen,
        kIOReturnNotFound,
        kIOReturnNoResources,
        kIOReturnNotPermitted,
        kIOReturnUnsupported;
import 'package:dusb/src/backend/macos/macos_control_plane.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  group('错误映射（纯函数——原位自 macos_backend / macos_device_handle，文案与类型对位）', () {
    test('open 链 user client 创建：NotPermitted/Unsupported 两码同归权限拒', () {
      for (final kr in [kIOReturnNotPermitted, kIOReturnUnsupported]) {
        final e = mapOpenCreateFailure(kr);
        expect(
          e,
          isA<UsbPermissionDeniedException>(),
          reason: '0x${kr.toRadixString(16)}',
        );
        expect(e.osErrorCode, kr);
      }
    });

    test('open 链 user client 创建：NoDevice → 断连、其余 Unknown', () {
      expect(
        mapOpenCreateFailure(kIOReturnNoDevice),
        isA<UsbDisconnectedException>(),
      );
      expect(mapOpenCreateFailure(-12345), isA<UsbUnknownException>());
    });

    test(
      'USBInterfaceOpen：ExclusiveAccess → Busy、NoDevice → 断连、其余 Unknown',
      () {
        expect(
          mapClaimOpenFailure(kIOReturnExclusiveAccess, 2),
          isA<UsbBusyException>(),
        );
        expect(
          mapClaimOpenFailure(kIOReturnNoDevice, 2),
          isA<UsbDisconnectedException>(),
        );
        expect(mapClaimOpenFailure(-9999, 2), isA<UsbUnknownException>());
      },
    );

    test('接口服务缺失 → NotFound（未配置设备无接口面）', () {
      expect(claimInterfaceNotFound(3), isA<UsbNotFoundException>());
    });

    test('懒独占重开：ExclusiveAccess → Busy（0073-C1）、NoDevice/NotOpen → 断连', () {
      expect(
        mapExclusiveReopenFailure(kIOReturnExclusiveAccess, 'reset'),
        isA<UsbBusyException>(),
      );
      expect(
        mapExclusiveReopenFailure(kIOReturnNoDevice, 'reset'),
        isA<UsbDisconnectedException>(),
      );
      expect(
        mapExclusiveReopenFailure(kIOReturnNotOpen, 'setConfiguration(1)'),
        isA<UsbDisconnectedException>(),
      );
      expect(
        mapExclusiveReopenFailure(-777, 'reset'),
        isA<UsbUnknownException>(),
      );
    });

    test('SetConfiguration：四分派（断连/NotFound/Busy/Unknown）', () {
      expect(
        mapSetConfigurationFailure(kIOReturnNoDevice, 1),
        isA<UsbDisconnectedException>(),
      );
      expect(
        mapSetConfigurationFailure(kIOReturnNotFound, 5),
        isA<UsbNotFoundException>(),
      );
      expect(
        mapSetConfigurationFailure(kIOReturnExclusiveAccess, 1),
        isA<UsbBusyException>(),
      );
      expect(mapSetConfigurationFailure(-4242, 1), isA<UsbUnknownException>());
    });

    test('ReEnumerate / alt 族 / clearHalt：断连码族与 Unknown 兜底', () {
      expect(
        mapResetFailure(kIOReturnNoDevice),
        isA<UsbDisconnectedException>(),
      );
      expect(
        mapResetFailure(kIOReturnNotOpen),
        isA<UsbDisconnectedException>(),
      );
      expect(mapResetFailure(-1), isA<UsbUnknownException>());
      expect(
        mapQueryAltFailure(kIOReturnNotOpen, 1),
        isA<UsbDisconnectedException>(),
      );
      expect(mapQueryAltFailure(-2, 1), isA<UsbUnknownException>());
      expect(
        mapSetAltFailure(kIOReturnNoDevice, 1, 2),
        isA<UsbDisconnectedException>(),
      );
      expect(mapSetAltFailure(-3, 1, 2), isA<UsbUnknownException>());
      expect(
        mapClearHaltFailure(kIOReturnNotOpen, 0x81),
        isA<UsbDisconnectedException>(),
      );
      expect(mapClearHaltFailure(-4, 0x81), isA<UsbUnknownException>());
    });

    test('断连族双码行两码齐钉（测试审查批——switch 逐码写的另一半）', () {
      // IOReturn codes are discrete and the double-case lines are written
      // per code: testing only one code leaves a missing second case
      // green. This adds the previously untested code to each of the four
      // functions (mapResetFailure already had both as the control).
      expect(
        mapSetConfigurationFailure(kIOReturnNotOpen, 1),
        isA<UsbDisconnectedException>(),
        reason: 'setConfig 此前只测 NoDevice',
      );
      expect(
        mapQueryAltFailure(kIOReturnNoDevice, 1),
        isA<UsbDisconnectedException>(),
        reason: 'queryAlt 此前只测 NotOpen',
      );
      expect(
        mapSetAltFailure(kIOReturnNotOpen, 1, 2),
        isA<UsbDisconnectedException>(),
        reason: 'setAlt 此前只测 NoDevice',
      );
      expect(
        mapClearHaltFailure(kIOReturnNoDevice, 0x81),
        isA<UsbDisconnectedException>(),
        reason: 'clearHalt 此前只测 NotOpen',
      );
    });

    test('单分支构造器（测试审查批——hex 文案格式钉）', () {
      // mapDeviceOpenFailure / mapInterfaceCreateFailure are single-branch
      // with no other references — pin the type and osErrorCode
      // passthrough.
      final e1 = mapDeviceOpenFailure(kIOReturnNoDevice);
      expect(e1, isA<UsbDisconnectedException>());
      expect(e1.osErrorCode, kIOReturnNoDevice);
      final e2 = mapInterfaceCreateFailure(kIOReturnNoResources);
      expect(e2, isA<UsbUnknownException>());
      expect(e2.osErrorCode, kIOReturnNoResources);
      // The code segment is formatted by formatOsErrorCode for the current
      // platform (hex with unsigned zero-padding for negative codes on
      // macOS, decimal elsewhere) — asserting against it pins the wiring
      // contract. A literal hex string would bake "current platform =
      // macOS" into the assertion and go red on non-mac CI.
      expect(
        e2.toString(),
        contains(
          formatOsErrorCode(kIOReturnNoResources, Platform.operatingSystem),
        ),
        reason: 'toString 码段由 formatOsErrorCode 现平台格式化',
      );
    });

    test('源创建失败族：设备（0106）/ 接口（0105-N1）——Unknown 携码', () {
      expect(mapDeviceSourceCreateFailure(-100), isA<UsbUnknownException>());
      expect(
        mapInterfaceSourceCreateFailure(-200, 4),
        isA<UsbUnknownException>(),
      );
    });
  });

  group('guess 兜底判定（0148——nusb guess_active_config + 合法性门对位纯函数）', () {
    /// Minimal valid single-configuration descriptor (9-byte header;
    /// bConfigurationValue at offset 5; wTotalLength defaults to the full
    /// length — a valid default).
    Uint8List configBlob({int value = 1, int length = 18, int? totalLen}) {
      final b = Uint8List(length)
        ..[1] =
            2 // bDescriptorType = CONFIGURATION
        ..[0] =
            9 // bLength
        ..[5] = value;
      final t = totalLen ?? length;
      b[2] = t & 0xff;
      b[3] = t >> 8;
      return b;
    }

    test('单配置 + 接口 nub 存在 → 描述符 bConfigurationValue（偏移 5）', () {
      expect(guessActiveConfiguration([configBlob(value: 1)], true), 1);
      expect(guessActiveConfiguration([configBlob(value: 0x2a)], true), 0x2a);
      // Zero is also a legal guess (an unconfigured single-config device's
      // descriptor value is the configuration value, not a live one).
      expect(guessActiveConfiguration([configBlob(value: 0)], true), 0);
    });

    test('多配置 / 无接口 nub（未配置）→ null（无据可猜）', () {
      expect(
        guessActiveConfiguration([configBlob(), configBlob(value: 2)], true),
        isNull,
        reason: 'configs.len() != 1（nusb device.rs:52-54）',
      );
      expect(guessActiveConfiguration([configBlob()], false), isNull);
      expect(guessActiveConfiguration(<Uint8List>[], true), isNull);
    });

    test('畸形描述符项剔除后判定（nusb ConfigurationDescriptor::new 门）', () {
      final short = Uint8List(5)..[1] = 2; // shorter than the 9-byte header
      final badLength = configBlob()..[0] = 5; // bLength < 9
      final badType = configBlob()..[1] = 1; // not CONFIGURATION
      // wTotalLength consistency gate: values < bLength or > the buffer
      // length are both dropped.
      final badTotalShort = configBlob(totalLen: 8); // < bLength(9)
      final badTotalLong = configBlob(totalLen: 999); // > blob.length
      // One valid + one malformed: exactly one valid item remains -> still
      // guessable (same filtering shape).
      expect(guessActiveConfiguration([configBlob(value: 7), short], true), 7);
      // Only malformed items -> zero valid ones -> null.
      expect(
        guessActiveConfiguration([
          short,
          badLength,
          badType,
          badTotalShort,
          badTotalLong,
        ], true),
        isNull,
      );
    });
  });

  group('宿主协议（真 helper isolate + no-op 族——不触 FFI，跨平台安全；0149 起经分片/枚举面队列）', () {
    test('请求-响应往返：no-op 族经 helper 执行、响应必达', () async {
      final host = MacOsControlHost();
      addTearDown(host.dispose);
      final r1 = await host
          .forDevice(0x11)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      expect(r1, isA<ControlVoidDone>());
      final r2 = await host
          .forDevice(0x11)
          .call(const ControlAttachKernelDriver(interfaceNumber: 1));
      expect(r2, isA<ControlVoidDone>());
    });

    test('FIFO 保序 + 序号对账：并发 20 请求响应按发送序回封', () async {
      final host = MacOsControlHost();
      addTearDown(host.dispose);
      final device = host.forDevice(0x22);
      final replies = <int>[];
      final futures = [
        for (var i = 0; i < 20; i++)
          device
              .call(ControlDetachKernelDriver(interfaceNumber: i))
              .then((_) => replies.add(i)),
      ];
      await Future.wait(futures);
      expect(replies, [
        for (var i = 0; i < 20; i++) i,
      ], reason: '响应按请求序（分片内串行 helper）');
    });

    test('在飞计数归零即熄火（helper 自然退出）→ 分片逐出 → 再触达重生', () async {
      final host = MacOsControlHost();
      addTearDown(host.dispose);
      final pending = host
          .forDevice(0x33)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      final helper = host
          .deviceQueuesForTesting[0x33]!
          .helperForTesting!; // grab the member reference while in flight
      await pending;
      // Count back to zero: the queue synchronously leaves the table
      // (shard eviction) — the stop command is enqueued at the tail and
      // the exited flag lands asynchronously.
      expect(host.deviceQueuesForTesting[0x33], isNull, reason: '归零即逐出分片（同步）');
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!helper.exitedForTesting) {
        if (DateTime.now().isAfter(deadline)) {
          fail('helper 熄火 5s 未落地（exited 未到达）');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // Respawn: a new request lands a fresh queue with a new-generation
      // helper via the shard table — the slot is non-empty during the
      // in-flight window (new-generation member) and is evicted again
      // once it drains.
      final pending2 = host
          .forDevice(0x33)
          .call(const ControlAttachKernelDriver(interfaceNumber: 0));
      final helper2 = host.deviceQueuesForTesting[0x33]!.helperForTesting!;
      final r = await pending2;
      expect(r, isA<ControlVoidDone>());
      expect(helper2, isNot(same(helper)), reason: '重生 = 新实例（spawn ~ms 级）');
      expect(host.deviceQueuesForTesting[0x33], isNull, reason: '再次归零逐出');
    });

    test('dispose 强拆：在飞请求以 ControlFailed（Unknown）终结不挂死', () async {
      final host = MacOsControlHost();
      final pending = host
          .forDevice(0x44)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      host.dispose();
      final r = await pending;
      expect(r, isA<ControlFailed>());
      expect((r as ControlFailed).error, isA<UsbUnknownException>());
      // Requests after disposal fail without throwing (a dead channel
      // yields a uniform ControlFailed carrier) — both the device shard
      // and the enumeration lane.
      final afterDevice = await host
          .forDevice(0x44)
          .call(const ControlAttachKernelDriver(interfaceNumber: 0));
      expect(afterDevice, isA<ControlFailed>());
      final afterProbe = await host.probes.call(
        const ControlProbeArrived(service: 0),
      );
      expect(afterProbe, isA<ControlFailed>());
    });

    test('0117：notExecuted 判据——排队未发 true（owning 收尸）', () async {
      // Queued but never sent: dispose runs in the synchronous section
      // right after call (the async helper spawn is not ready yet, so the
      // request is still in the outbox) — the helper never saw it.
      final host1 = MacOsControlHost();
      final queued = host1
          .forDevice(0x55)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      host1.dispose();
      final rQueued = await queued;
      expect(rQueued, isA<ControlFailed>());
      expect(
        (rQueued as ControlFailed).notExecuted,
        isTrue,
        reason: '排队未发——helper 侧 finally 释放不会发生，让渡资源归调用方收尸',
      );

      // Note: the "already sent in flight -> notExecuted: false" half
      // cannot be constructed deterministically — the no-op family
      // executes in microseconds and the in-flight count drains between
      // the two awaits, extinguishing the helper before dispose could
      // catch a "sent but unanswered" window. That surface is carried
      // structurally by dispose's outbox/pending split (a sent request's
      // stop command is FIFO-ordered behind it, so the helper still
      // executes and releases).
    });

    test('0117：通道死亡（拆后新请求）→ notExecuted: true', () async {
      final host = MacOsControlHost();
      host.dispose();
      final r = await host
          .forDevice(0x66)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      expect(r, isA<ControlFailed>());
      expect((r as ControlFailed).notExecuted, isTrue);
    });
  });

  group('0149 队列分离（分片隔离 + 枚举面独立——真 helper，no-op 族）', () {
    test('分片路由：同 key 恒同分片、异 key 异分片、枚举面三者互异', () {
      final host = MacOsControlHost();
      addTearDown(host.dispose);
      expect(
        identical(host.forDevice(0x1), host.forDevice(0x1)),
        isTrue,
        reason: '同 key 恒同分片（互斥面）',
      );
      expect(
        identical(host.forDevice(0x1), host.forDevice(0x2)),
        isFalse,
        reason: '异 key 各分片（单设备挂死只堵自己）',
      );
      expect(
        identical(host.probes, host.forDevice(0x1)),
        isFalse,
        reason: '枚举面队列与设备分片分立（#11c）',
      );
    });

    test('分片隔离：设备分片孵化不牵连枚举面与异 key 分片', () async {
      final host = MacOsControlHost();
      addTearDown(host.dispose);
      // Device 0x11 in flight: its shard helper is alive, nothing else
      // spawned.
      final pending = host
          .forDevice(0x11)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      expect(host.deviceQueuesForTesting[0x11]!.helperForTesting, isNotNull);
      expect(
        host.deviceQueuesForTesting.containsKey(0x22),
        isFalse,
        reason: '异 key 未触达不孵化',
      );
      expect(
        host.probeQueueForTesting.helperForTesting,
        isNull,
        reason: '枚举面未触达不孵化',
      );
      await pending;
      // After draining: the shard is evicted while the enumeration lane
      // stays reachable (the probes channel is always the same instance).
      expect(host.deviceQueuesForTesting, isEmpty);
      expect(identical(host.probes, host.probes), isTrue);

      // Enumeration lane in flight: the probe queue helper is alive while
      // the device shard table stays empty.
      final probePending = host.probes.call(const ControlProbeLeft(service: 0));
      expect(host.probeQueueForTesting.helperForTesting, isNotNull);
      expect(host.deviceQueuesForTesting, isEmpty);
      await probePending;
      expect(
        host.probeQueueForTesting.helperForTesting,
        isNull,
        reason: '枚举面队列同款计数熄火（probe 队列无常驻分片表面）',
      );
    });

    test('并发在飞恒同分片（逐出仅在全闲——互斥面结构前提）', () async {
      final host = MacOsControlHost();
      addTearDown(host.dispose);
      // Two requests for the same key issued back to back in the
      // synchronous section: both in flight -> carried by a single shard
      // (the first call creates it, the second hits the table entry);
      // eviction only after all settle.
      final p1 = host
          .forDevice(0x77)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      final p2 = host
          .forDevice(0x77)
          .call(const ControlDetachKernelDriver(interfaceNumber: 1));
      expect(
        host.deviceQueuesForTesting[0x77],
        isNotNull,
        reason: '在飞期间分片驻留（未逐出）',
      );
      await Future.wait([p1, p2]);
      expect(
        host.deviceQueuesForTesting.containsKey(0x77),
        isFalse,
        reason: '双飞终结后归零逐出',
      );
    });

    test('dispose 全拆：枚举面 + 全部设备分片在飞请求一并终结', () async {
      final host = MacOsControlHost();
      final d1 = host
          .forDevice(0x1)
          .call(const ControlDetachKernelDriver(interfaceNumber: 0));
      final d2 = host
          .forDevice(0x2)
          .call(const ControlDetachKernelDriver(interfaceNumber: 1));
      final probe = host.probes.call(const ControlProbeArrived(service: 0));
      host.dispose();
      final results = await Future.wait([d1, d2, probe]);
      for (final r in results) {
        expect(r, isA<ControlFailed>(), reason: '全队列强拆终结（resetBackend 面）');
      }
    });
  });
}
