// Bare-descriptor walker (parseDescriptorBlob). Vectors are hand-computed
// byte ground truth (expectations hand-written, the loader cross-checks a
// two-field prefix, and nothing is recomputed through the implementation
// under test). Error semantics are lenient stop: a walker is not a
// validator, and a bad tail terminates iteration without throwing.
//
// Assertions go through the public export surface (package:dusb/dusb.dart)
// — descriptors.dart is exported wholesale, the walker has no separate
// show assembly.
import 'dart:typed_data';

import 'package:dusb/dusb.dart';
import 'package:dusb/src/debug_hints.dart';
import 'package:test/test.dart';

import 'helpers/walker_vectors.dart';

void main() {
  final vectors = loadWalkerVectors();

  setUp(resetDebugLogs);

  WalkerVector vectorNamed(String name) =>
      vectors.singleWhere((v) => v.name == name);

  /// Reconcile against hand-written ground truth (count + three fields).
  void expectItems(List<UsbRawDescriptor> got, WalkerVector v) {
    expect(got.length, v.expect.length, reason: '${v.name}: 条目数');
    for (var i = 0; i < v.expect.length; i++) {
      expect(
        got[i].descriptorType,
        v.expect[i].descriptorType,
        reason: '${v.name}: 条目 $i descriptorType',
      );
      expect(
        got[i].length,
        v.expect[i].length,
        reason: '${v.name}: 条目 $i length',
      );
      expect(got[i].bytes, v.expect[i].bytes, reason: '${v.name}: 条目 $i bytes');
    }
  }

  test('向量家族覆盖面钉：正路径双条 + 三坏尾 + 全坏 + 孤尾 + 空 blob', () {
    expect(vectors, hasLength(8));
    expect(vectors.map((v) => v.boundary).toSet(), {
      'positive', // x2 (BOS / vendor: same class, different vectors)
      'zero-pad-tail',
      'blength-one',
      'blength-out-of-bounds',
      'all-broken',
      'stray-tail',
      'empty',
    }, reason: '0144 验收点名的边界家族须齐（positive 两向量同界别）');
  });

  test('正路径：BOS 双 descriptor 恰好取尽', () {
    final v = vectorNamed('walker-bos-two-descriptors');
    final got = parseDescriptorBlob(v.blob);
    expectItems(got, v);
    // Read-only value-object surface (same as the config tree): the
    // returned list is frozen.
    expect(() => got.add(got.first), throwsUnsupportedError);
  });

  test('正路径：vendor blob——类型 0xFF 与非标长度不解读直取', () {
    final v = vectorNamed('walker-vendor-two-descriptors');
    expectItems(parseDescriptorBlob(v.blob), v);
  });

  test('bytes = blob 独立拷贝（取后改写 blob 不回渗）', () {
    final v = vectorNamed('walker-bos-two-descriptors');
    final blob = Uint8List.fromList(v.blob);
    final got = parseDescriptorBlob(blob);
    blob[0] = 0xAA;
    expect(got.first.bytes[0], 0x05, reason: '条目 bytes 为拷贝非视图');
  });

  test('坏尾·零填充尾（bLength = 0）：终止迭代不抛', () {
    final v = vectorNamed('walker-zero-pad-tail');
    expectItems(parseDescriptorBlob(v.blob), v);
  });

  test('坏尾·bLength = 1（非零 < 2）：终止迭代不抛', () {
    final v = vectorNamed('walker-blength-one');
    expectItems(parseDescriptorBlob(v.blob), v);
  });

  test('坏尾·bLength 越剩余界（中途截断）：终止不抛、部分进度保留', () {
    final v = vectorNamed('walker-blength-out-of-bounds');
    expectItems(parseDescriptorBlob(v.blob), v);
  });

  test('全坏（首条越界）→ 空表', () {
    final v = vectorNamed('walker-all-broken');
    expectItems(parseDescriptorBlob(v.blob), v);
    expect(parseDescriptorBlob(v.blob), isEmpty);
  });

  test('残尾 < 2（孤字节）：静默终止不抛', () {
    final v = vectorNamed('walker-stray-single-byte');
    expectItems(parseDescriptorBlob(v.blob), v);
  });

  test('空 blob → 空表', () {
    final v = vectorNamed('walker-empty');
    expectItems(parseDescriptorBlob(v.blob), v);
    expect(parseDescriptorBlob(v.blob), isEmpty);
  });

  group('坏尾打点面（nusb `warn!` 的 debug_hints 一次性对位）', () {
    test('bLength<2 分支：一次性提示（零填充尾载体）', () {
      parseDescriptorBlob(vectorNamed('walker-zero-pad-tail').blob);
      expect(debugHintLog, contains('descriptor-blength-too-small'));
      // One-shot semantics: repeated walks do not log again.
      parseDescriptorBlob(vectorNamed('walker-zero-pad-tail').blob);
      expect(
        debugHintLog.where((k) => k == 'descriptor-blength-too-small'),
        hasLength(1),
      );
    });

    test('bLength<2 分支非零形态（bLength=1）同键打点', () {
      parseDescriptorBlob(vectorNamed('walker-blength-one').blob);
      expect(debugHintLog, contains('descriptor-blength-too-small'));
    });

    test('越界分支：一次性提示（中途截断与全坏共享键）', () {
      parseDescriptorBlob(vectorNamed('walker-blength-out-of-bounds').blob);
      expect(debugHintLog, contains('descriptor-blength-out-of-bounds'));
      // The all-broken vector shares the branch — the one-shot key stays
      // single.
      parseDescriptorBlob(vectorNamed('walker-all-broken').blob);
      expect(
        debugHintLog.where((k) => k == 'descriptor-blength-out-of-bounds'),
        hasLength(1),
      );
    });

    test('静默面：正路径 / 残尾<2 / 空 blob 零打点', () {
      parseDescriptorBlob(vectorNamed('walker-bos-two-descriptors').blob);
      parseDescriptorBlob(vectorNamed('walker-vendor-two-descriptors').blob);
      parseDescriptorBlob(vectorNamed('walker-stray-single-byte').blob);
      parseDescriptorBlob(vectorNamed('walker-empty').blob);
      expect(
        debugHintLog.where((k) => k.startsWith('descriptor-')),
        isEmpty,
        reason: '残尾<2 分支 nusb 无 warn——对位保持静默；正路径与空 blob 无坏尾',
      );
    });
  });
}
