// Linux hotplug group-1 uevent parsing regression: text payload
// KEY=VALUE parsing, the triple filter (SUBSYSTEM / DEVTYPE / ACTION),
// peer validation (rejecting userspace unicast spoofs), and DEVPATH tail
// entry-name → portChain (aligned with the list-side sysfs devpath
// attribute parsing so both sides agree on the same id triple).
// LinuxBackend.eventForUevent is driven with a fake sysfs tree
// (add → probed view / remove → id rebuild / watch ≡ list single source
// of truth).
//
// The units under test are pure functions with zero FFI, so these tests
// run in CI on all platforms. Vector basis: the kernel's
// lib/kobject_uevent.c message shape ("action@devpath" header plus NUL-
// separated env pairs) and drivers/usb/core/usb.c usb_dev_uevent
// (BUSNUM/DEVNUM zero-padded to three digits), plus captured live
// samples.
import 'dart:io';
import 'dart:typed_data';

import 'package:dusb/src/backend.dart';
import 'package:dusb/src/backend/linux/linux_backend.dart';
import 'package:dusb/src/backend/linux/linux_hotplug.dart';
import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:test/test.dart';

/// Assemble a group-1 payload ("action@devpath\0" header + NUL-separated
/// KEY=VALUE pairs).
Uint8List _packet(String action, String devpath, List<String> env) {
  final b = BytesBuilder();
  b.add('$action@$devpath'.codeUnits);
  b.addByte(0);
  // env order does not affect parsing (KEY=VALUE pairs are order-independent).
  b.add('ACTION=$action'.codeUnits);
  b.addByte(0);
  b.add('DEVPATH=$devpath'.codeUnits);
  b.addByte(0);
  for (final e in env) {
    b.add(e.codeUnits);
    b.addByte(0);
  }
  return b.toBytes();
}

void main() {
  group('parseKobjectUevent：组 1 文本报文 → 结构化 uevent', () {
    test('标准 add 报文（USB 设备全键）', () {
      final bytes =
          _packet('add', '/devices/pci0000:00/0000:00:14.0/usb3/3-2', [
            'SUBSYSTEM=usb',
            'DEVTYPE=usb_device',
            'SEQNUM=32509',
            'BUSNUM=003',
            'DEVNUM=002',
            'PRODUCT=5958/130/100',
            'TYPE=0/0/0',
          ]);
      final ue = parseKobjectUeventBytes(bytes);
      expect(ue, isNotNull);
      expect(ue!.action, 'add');
      expect(ue.busnum, 3, reason: 'BUSNUM=003 三位零填充 → 3');
      expect(ue.devnum, 2);
      expect(ue.devpath, '/devices/pci0000:00/0000:00:14.0/usb3/3-2');
    });

    test('标准 remove 报文', () {
      final bytes =
          _packet('remove', '/devices/pci0000:00/0000:00:14.0/usb3/3-2', [
            'SUBSYSTEM=usb',
            'DEVTYPE=usb_device',
            'SEQNUM=32510',
            'BUSNUM=003',
            'DEVNUM=002',
          ]);
      final ue = parseKobjectUeventBytes(bytes);
      expect(ue, isNotNull);
      expect(ue!.action, 'remove');
      expect(ue.busnum, 3);
      expect(ue.devnum, 2);
    });

    test('usb_interface 事件丢弃（DEVTYPE 过滤——research §3.7）', () {
      final bytes = _packet('add', '/devices/pci0000:00/usb3/3-2/3-2:1.0', [
        'SUBSYSTEM=usb',
        'DEVTYPE=usb_interface',
        'SEQNUM=1',
        'BUSNUM=003',
        'DEVNUM=002',
      ]);
      expect(parseKobjectUeventBytes(bytes), isNull);
    });

    test('非 usb 子系统丢弃（组 1 socket 混流：block / net / input …）', () {
      expect(
        parseKobjectUeventBytes(
          _packet('add', '/devices/.../sda', [
            'SUBSYSTEM=block',
            'DEVTYPE=disk',
            'DEVNAME=sda',
          ]),
        ),
        isNull,
      );
      expect(
        parseKobjectUeventBytes(
          _packet('change', '/devices/.../net', [
            'SUBSYSTEM=net',
            'INTERFACE=eth0',
          ]),
        ),
        isNull,
      );
    });

    test('action 解析层过滤：change / bind / unbind 丢弃（hotplug §7）', () {
      for (final action in ['change', 'bind', 'unbind', 'online', 'offline']) {
        expect(
          parseKobjectUeventBytes(
            _packet(action, '/devices/pci0000:00/usb3/3-2', [
              'SUBSYSTEM=usb',
              'DEVTYPE=usb_device',
              'BUSNUM=003',
              'DEVNUM=002',
            ]),
          ),
          isNull,
          reason:
              'ACTION=$action 必须丢弃（reset 面实测形态 = unbind+change，'
              'hotplug §3.3 V3）',
        );
      }
    });

    test('缺 USB 身份键（BUSNUM / DEVNUM / DEVPATH）→ null（nusb 同款）', () {
      // Malformed stream with SUBSYSTEM=usb but missing BUSNUM.
      expect(
        parseKobjectUeventBytes(
          _packet('add', '/devices/pci0000:00/usb3/3-2', [
            'SUBSYSTEM=usb',
            'DEVTYPE=usb_device',
          ]),
        ),
        isNull,
        reason: 'add 亦要求 BUSNUM/DEVNUM（nusb parse_packet 同款）',
      );
      expect(
        parseKobjectUeventBytes(
          _packet('add', '', [
            'SUBSYSTEM=usb',
            'DEVTYPE=usb_device',
            'BUSNUM=003',
            'DEVNUM=002',
          ]),
        ),
        isNull,
        reason: 'DEVPATH 空 = 无 probe 路径',
      );
    });

    test('DEVTYPE 键缺失（SUBSYSTEM=usb 下的畸形）→ null（严格过滤）', () {
      expect(
        parseKobjectUeventBytes(
          _packet('add', '/devices/pci0000:00/usb3/3-2', [
            'SUBSYSTEM=usb',
            'BUSNUM=003',
            'DEVNUM=002',
          ]),
        ),
        isNull,
        reason:
            'DEVTYPE=usb_device 必须显式在场（research §3.7：设备级/'
            '接口级混流按 DEVTYPE 过滤是解析层义务）',
      );
    });

    test('畸形报文：空 / 无 NUL 单段 / 非 uevent 文本', () {
      expect(parseKobjectUeventBytes(Uint8List(0)), isNull);
      expect(
        parseKobjectUeventBytes(Uint8List.fromList('garbage'.codeUnits)),
        isNull,
      );
    });
  });

  group('isKernelUeventSource：对端校验（拒用户态单播伪造）', () {
    test('内核多播组 1（pid=0、groups=组 1 位）→ 接受', () {
      expect(isKernelUeventSource(0, kobjectUeventGroupKernel), isTrue);
    });

    test('用户态来源 / 单播 → 拒绝', () {
      expect(
        isKernelUeventSource(12345, kobjectUeventGroupKernel),
        isFalse,
        reason: 'nl_pid ≠ 0 = 用户态进程端口',
      );
      expect(isKernelUeventSource(0, 0), isFalse, reason: 'groups=0 单播');
      expect(
        isKernelUeventSource(0, 3),
        isFalse,
        reason: '严格等组 1（nusb 组 2 校验同款判据——多组位不算内核 uevent 源）',
      );
    });
  });

  group('ueventPortChain：DEVPATH 尾段条目名 → portChain（与 list 对齐）', () {
    test('直挂 root hub："…/usb1/1-2" → [2]（sysfs devpath 属性 "2" 同构）', () {
      expect(ueventPortChain('/devices/pci0000:00/usb1/1-2'), [2]);
    });

    test('经外置 hub："…/usb2/2-3.4" → [3, 4]（属性 "3.4" 同构）', () {
      expect(ueventPortChain('/devices/pci0000:00/usb2/2-3.4'), [3, 4]);
    });

    test('深层级："…/usb1/1-2.3.4" → [2, 3, 4]', () {
      expect(ueventPortChain('/devices/pci0000:00/usb1/1-2.3.4'), [2, 3, 4]);
    });

    test('root hub（usbN）与接口条目（N-P:C.I）→ null（§1.4 排除）', () {
      expect(
        ueventPortChain('/devices/pci0000:00/usb1/usb1'),
        isNull,
        reason: 'root hub 条目名无 - 且非数字开头',
      );
      expect(
        ueventPortChain('/devices/pci0000:00/usb3/3-2/3-2:1.0'),
        isNull,
        reason: '接口条目含 :',
      );
    });

    test('空 / 尾段空 → null（防御）', () {
      expect(ueventPortChain(''), isNull);
      expect(ueventPortChain('/devices/pci0000:00/usb1/'), isNull);
    });
  });

  group('LinuxBackend.eventForUevent（uevent → 后端事件——假树注入）', () {
    late Directory root;
    final backend = LinuxBackend();

    setUp(() {
      // The fake sysfs tree mirrors both production sides: the real
      // DEVPATH path (/devices/…/usb4/4-3, the uevent-side probe entry =
      // sysfsRoot + devpath) and the list-side flat entry root (in
      // production /sys/bus/usb/devices is a symlink farm into
      // /sys/devices/… — the fake tree skips links and keeps same-
      // attribute copies on both sides, so the single probe source of
      // truth is unaffected).
      root = Directory.systemTemp.createTempSync('dusb-uevent-');
      // The DEVPATH segment pci0000:00 contains a colon — illegal in NTFS
      // file names — so the tree is not built on Windows; the two tests
      // that depend on the add probe skip on that OS (see each test),
      // while the remove key-rebuild / entry-name exclusion / transient-
      // failure tests never touch the tree and still run.
      if (Platform.isWindows) return;
      for (final dev in [
        Directory('${root.path}/devices/pci0000:00/usb4/4-3')
          ..createSync(recursive: true),
        Directory('${root.path}/farm/4-3')..createSync(recursive: true),
      ]) {
        void attr(String name, String v) =>
            File('${dev.path}/$name').writeAsStringSync(v);
        attr('busnum', '4\n');
        attr('devnum', '2\n');
        attr(
          'devpath',
          '3\n',
        ); // port chain (aligned with the -3 tail of the DEVPATH entry 4-3)
        attr('idVendor', '06cb\n');
        attr('idProduct', '00bd\n');
      }
    });

    tearDown(() {
      root.deleteSync(recursive: true);
    });

    KobjectUevent uevent(String action, String devpath) =>
        KobjectUevent(action: action, busnum: 4, devnum: 2, devpath: devpath);

    test(
      'add → BackendDeviceArrived（sysfs probe 完整视图）',
      () {
        final e = backend.eventForUevent(
          uevent('add', '/devices/pci0000:00/usb4/4-3'),
          sysfsRoot: root.path,
        );
        expect(e, isA<BackendDeviceArrived>());
        final info = (e as BackendDeviceArrived).info;
        expect(info.id.nativeKey, 4 << 8 | 2);
        expect(info.id.portChain, [3]);
        expect(info.vendorId, 0x06cb);
      },
      skip: Platform.isWindows
          ? 'DEVPATH 段 pci0000:00 含冒号——Windows 文件名非法字符，probe 端假树不可搭'
          : null,
    );

    test('remove → BackendDeviceLeft（BUSNUM/DEVNUM + DEVPATH 重建 id）', () {
      // On the remove side the sysfs node is already gone — identity is
      // rebuilt purely from uevent keys (the tree need not exist).
      final e = backend.eventForUevent(
        uevent('remove', '/devices/pci0000:00/usb4/4-3'),
        sysfsRoot: root.path,
      );
      expect(e, isA<BackendDeviceLeft>());
      expect((e as BackendDeviceLeft).id.nativeKey, 4 << 8 | 2);
      expect(e.id.portChain, [3]);
    });

    test(
      'watch ≡ list：同树 Arrived id 与 listDevicesAt 条目 id 全等',
      () {
        final arrived =
            backend.eventForUevent(
                  uevent('add', '/devices/pci0000:00/usb4/4-3'),
                  sysfsRoot: root.path,
                )
                as BackendDeviceArrived;
        final listed = backend.listDevicesAt('${root.path}/farm');
        expect(listed, hasLength(1));
        expect(
          arrived.info.id.nativeKey,
          listed.single.id.nativeKey,
          reason: 'hotplug §1.2 watch ≡ list——同一 probe 单一事实源',
        );
        expect(arrived.info.id.portChain, listed.single.id.portChain);
      },
      skip: Platform.isWindows
          ? 'DEVPATH 段 pci0000:00 含冒号——Windows 文件名非法字符，probe 端假树不可搭'
          : null,
    );

    test('root hub 与接口 devpath → null（条目名层排除，§1.4）', () {
      expect(
        backend.eventForUevent(
          uevent('add', '/devices/pci0000:00/usb4/usb4'),
          sysfsRoot: root.path,
        ),
        isNull,
        reason: 'root hub（usbN）不投事件',
      );
      expect(
        backend.eventForUevent(
          uevent('remove', '/devices/pci0000:00/usb4/4-3/4-3:1.0'),
          sysfsRoot: root.path,
        ),
        isNull,
        reason: '接口条目（N-P:C.I）——DEVTYPE 过滤后残余的条目名防御',
      );
    });

    test('add 瞬态失败（sysfs 节点未现——枚举竞态）→ null 丢弃', () {
      expect(
        backend.eventForUevent(
          uevent(
            'add',
            '/devices/pci0000:00/usb4/4-9',
          ), // not present in the tree
          sysfsRoot: root.path,
        ),
        isNull,
        reason: 'probe 失败丢弃、无重扫兜底（§8.1 宁多勿少的对价面）',
      );
    });
  });
}
