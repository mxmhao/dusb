// Vector-fed regression for the descriptor parser. Expectations are
// independent of the parser: golden fields are read straight from the USB
// spec byte layout, never derived from this library's own code.
import 'dart:typed_data';

import 'package:dusb/src/descriptors.dart';
import 'package:test/test.dart';

import 'helpers/descriptor_vectors.dart';

void main() {
  final vectors = loadDescriptorVectors();

  group('golden 全量：设备描述符字段（期望值按规范偏移直读字节）', () {
    for (final v in vectors.where((v) => v.isGolden)) {
      test('${v.name}（${v.vid}:${v.pid}）', () {
        final b = v.deviceDescriptor;
        final d = parseDeviceDescriptor(b);
        expect(d.usbVersion, b[2] | (b[3] << 8), reason: 'bcdUSB');
        expect(d.deviceClass, b[4]);
        expect(d.deviceSubclass, b[5]);
        expect(d.deviceProtocol, b[6]);
        expect(d.maxPacketSize0, b[7]);
        expect(d.vendorId, b[8] | (b[9] << 8));
        expect(d.productId, b[10] | (b[11] << 8));
        expect(d.deviceVersion, b[12] | (b[13] << 8));
        expect(d.manufacturerStringIndex, b[14]);
        expect(d.productStringIndex, b[15]);
        expect(d.serialNumberStringIndex, b[16]);
        expect(d.numConfigurations, b[17]);
        expect(
          d.numConfigurations,
          v.configurations.length,
          reason: 'bNumConfigurations 与向量配置数一致',
        );
      });
    }
  });

  group('golden 全量：配置描述符树', () {
    test('U 盘主锚：MSC 接口 + 双 bulk 端点 512（多 interface 树形状锚定）', () {
      final v = vectors.singleWhere((v) => v.vid == '0951');
      final blob = v.configurations.single.$2;
      final c = parseConfigurationDescriptor(blob);

      expect(c.configurationValue, blob[5]);
      expect(c.maxPowerInMilliamps, blob[8] * 2, reason: 'MaxPower 2mA 单位换算');
      expect(c.isSelfPowered, blob[7] & 0x40 != 0);
      expect(c.supportsRemoteWakeup, blob[7] & 0x20 != 0);

      expect(c.interfaces, hasLength(1));
      final i = c.interfaces.single;
      expect(i.interfaceNumber, 0);
      expect(i.alternateSetting, 0);
      expect(i.interfaceClass, 8, reason: 'Mass Storage');
      expect(i.interfaceSubclass, 6, reason: 'SCSI');
      expect(i.interfaceProtocol, 0x50, reason: 'BOT（0x50 非 0x80——06 号票教训）');
      expect(i.stringIndex, 0);

      expect(i.endpoints, hasLength(2));
      final inEp = i.endpoints[0];
      expect(inEp.endpointAddress, 0x81);
      expect(inEp.direction, UsbDirection.input);
      expect(inEp.type, UsbEndpointType.bulk);
      expect(inEp.maxPacketSize, 512);
      expect(inEp.bInterval, 0);
      final outEp = i.endpoints[1];
      expect(outEp.endpointAddress, 0x02);
      expect(outEp.direction, UsbDirection.output);
      expect(outEp.type, UsbEndpointType.bulk);
    });

    test('HID 手柄：interrupt 端点方向/类型/bInterval', () {
      final v = vectors.singleWhere((v) => v.vid == '16c0');
      final i = parseConfigurationDescriptor(
        v.configurations.single.$2,
      ).interfaces.single;
      expect(i.interfaceClass, 3, reason: 'HID');
      expect(i.endpoints, hasLength(2));
      expect(i.endpoints[0].type, UsbEndpointType.interrupt);
      expect(i.endpoints[0].bInterval, 10);
      expect(i.endpoints[1].direction, UsbDirection.output);
    });

    test('全部 golden：配置 value 与树遍历不抛、接口树非空', () {
      for (final v in vectors.where((v) => v.isGolden)) {
        for (final (value, blob) in v.configurations) {
          final c = parseConfigurationDescriptor(blob);
          expect(
            c.configurationValue,
            value,
            reason: '${v.name} config $value',
          );
          expect(c.interfaces, isNotEmpty);
          for (final i in c.interfaces) {
            expect(i.endpoints, isNotNull, reason: '${v.name} 端点表就位');
          }
        }
      }
    });
  });

  group('合成边界：畸形全拒（零长/截断/非法长度——testing §4.1）', () {
    for (final v in vectors.where((v) => v.expectMalformed)) {
      test('${v.name}（boundary: ${v.boundary}）', () {
        final dev = v.deviceDescriptor;
        if (v.name.contains('device')) {
          expect(
            () => parseDeviceDescriptor(dev),
            throwsFormatException,
            reason: '$v.name: 设备描述符须被拒',
          );
        }
        if (v.configurations.isNotEmpty) {
          expect(
            () => parseConfigurationDescriptor(v.configurations.single.$2),
            throwsFormatException,
            reason: '$v.name: 配置描述符须被拒',
          );
        }
      });
    }

    test('无字符串索引向量（合法三态载体）：索引全 0 正常解析', () {
      final v = vectors.singleWhere(
        (v) => v.name == 'synthetic-device-no-string-indices',
      );
      final d = parseDeviceDescriptor(v.deviceDescriptor);
      expect(d.manufacturerStringIndex, 0);
      expect(d.productStringIndex, 0);
      expect(d.serialNumberStringIndex, 0);
      // The configuration part is a valid shape.
      final c = parseConfigurationDescriptor(v.configurations.single.$2);
      expect(c.interfaces, hasLength(1));
      expect(c.interfaces.single.endpoints, isEmpty);
    });
  });

  group('解析器边界（向量外的定向构造）', () {
    test('设备描述符：bDescriptorType != 1 拒', () {
      final b = Uint8List.fromList(
        List.generate(18, (i) => i == 1 ? 0x02 : (i == 0 ? 0x12 : 0)),
      );
      expect(() => parseDeviceDescriptor(b), throwsFormatException);
    });

    test('配置 blob：wTotalLength 声明小于实际（多余字节）拒', () {
      final blob = Uint8List.fromList([
        9, 2, 9, 0, 1, 1, 0, 0x80, 0x19, // config header declares 9 bytes
        9, 4, 0, 0, 0, 0xff, 0xff, 0xff, 0, // an extra 9-byte interface follows
      ]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test('配置 blob：bNumInterfaces > 0 但无接口描述符拒（树不一致）', () {
      final blob = Uint8List.fromList([9, 2, 9, 0, 2, 1, 0, 0x80, 0x19]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test('配置 blob：子描述符 bLength = 0 拒（walk 死循环防护）', () {
      final blob = Uint8List.fromList([
        9, 2, 11, 0, 1, 1, 0, 0x80, 0x19,
        0, 4, // fake sub-descriptor with bLength = 0
      ]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test('配置 blob：接口 bLength < 9 拒；未知类型按 bLength 跳过', () {
      // wTotalLength must match the actual byte count (17): declaring 16
      // would be caught by the leading length check and never reach this
      // branch.
      final short = Uint8List.fromList([
        9, 2, 17, 0, 1, 1, 0, 0x80, 0x19,
        7,
        4,
        0,
        0,
        0,
        0xff,
        0xff,
        0xff, // interface bLength 7 < 9 (all 7 bytes present)
      ]);
      expect(() => parseConfigurationDescriptor(short), throwsFormatException);

      // The HID vector carries class-specific descriptors (bLength 9,
      // type 0x21) — after skipping unknown types the interface/endpoint
      // tree stays complete.
      final hid = vectors.singleWhere((v) => v.vid == '16c0');
      final c = parseConfigurationDescriptor(hid.configurations.single.$2);
      expect(c.interfaces.single.endpoints, hasLength(2));
    });

    // Each rejection branch is pinned individually: wTotalLength strictly
    // matches the actual byte count so the rejection lands on the intended
    // branch instead of the leading length check.
    test('子描述符头不完整：残 1 字节拒', () {
      final blob = Uint8List.fromList([
        9, 2, 10, 0, 1, 1, 0, 0x80, 0x19,
        9, // a stray byte: short of a sub-descriptor header (bLength + type)
      ]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test('子描述符越界：末端端点声明长于在场字节拒（中途截断）', () {
      // The second endpoint declares 7 bytes but only 3 are present
      // (wTotalLength = 28 matches the stream).
      final blob = Uint8List.fromList([
        9, 2, 28, 0, 1, 1, 0, 0x80, 0x19,
        9, 4, 0, 0, 2, 0xff, 0xff, 0xff, 0,
        7, 5, 0x81, 2, 64, 0, 0, // complete endpoint 1
        7, 5, 0x02, // endpoint 2: only 3 bytes present
      ]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test('端点 bLength < 7 拒（声明 5 字节全在场仍拒）', () {
      final blob = Uint8List.fromList([
        9, 2, 23, 0, 1, 1, 0, 0x80, 0x19,
        9, 4, 0, 0, 1, 0xff, 0xff, 0xff, 0,
        5, 5, 0x81, 3, 8, // endpoint bLength 5 < 7 (all 5 bytes present)
      ]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test('端点先于任何接口描述符拒（树不一致）', () {
      final blob = Uint8List.fromList([
        9, 2, 16, 0, 1, 1, 0, 0x80, 0x19,
        7, 5, 0x81, 3, 8, 0, 0, // endpoint appears before any interface
      ]);
      expect(() => parseConfigurationDescriptor(blob), throwsFormatException);
    });

    test('字符串描述符：< 2 字节拒（头都不完整）', () {
      expect(
        () => parseStringDescriptor(Uint8List.fromList([0x02])),
        throwsFormatException,
      );
      expect(() => parseStringDescriptor(Uint8List(0)), throwsFormatException);
    });

    test('字符串描述符：UTF-16LE 解码；type != 3 拒', () {
      final good = Uint8List.fromList([
        2 + 4, 3,
        0x41, 0x00, 0x42, 0x00, // 'A''B'
      ]);
      expect(parseStringDescriptor(good), 'AB');

      final bad = Uint8List.fromList([2, 2]);
      expect(() => parseStringDescriptor(bad), throwsFormatException);

      // Odd trailing byte (device short-packet form): the stray tail is
      // dropped without throwing.
      final odd = Uint8List.fromList([5, 3, 0x41, 0x00, 0x42]);
      expect(parseStringDescriptor(odd), 'A');
    });

    group('parseStringDescriptorLanguages（0139：LANGID 列表——USB 2.0 §9.6.7）', () {
      test('单 LANGID 向量（绝大多数设备形态：仅 0x0409）', () {
        // bLength 4 / STRING / LANGID 0x0409 (fake backend default).
        expect(
          parseStringDescriptorLanguages(
            Uint8List.fromList([0x04, 0x03, 0x09, 0x04]),
          ),
          [0x0409],
        );
      });

      test('多 LANGID 向量：小端数组逐对解码、保序', () {
        expect(
          parseStringDescriptorLanguages(
            Uint8List.fromList([
              0x08, 0x03,
              0x09, 0x04, // 0x0409 en-US
              0x04, 0x08, // 0x0804 zh-CN
              0x11, 0x04, // 0x0411 ja
            ]),
          ),
          [0x0409, 0x0804, 0x0411],
        );
      });

      test('奇数尾字节（残尾）丢弃不抛——nusb from_fn 半对半止对位', () {
        expect(
          parseStringDescriptorLanguages(
            Uint8List.fromList([0x05, 0x03, 0x09, 0x04, 0x42]),
          ),
          [0x0409],
        );
      });

      test('空载荷（bLength = 2）= 空 LANGID 列表，协议形态合法不抛', () {
        expect(
          parseStringDescriptorLanguages(Uint8List.fromList([0x02, 0x03])),
          isEmpty,
        );
      });

      test('type != 3 / 截断 → FormatException（与字符串解析同口径）', () {
        expect(
          () => parseStringDescriptorLanguages(Uint8List.fromList([2, 2])),
          throwsFormatException,
        );
        expect(
          () => parseStringDescriptorLanguages(Uint8List.fromList([0x04])),
          throwsFormatException,
        );
      });
    });
  });
}
