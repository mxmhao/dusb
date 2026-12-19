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
    expect(got.length, v.expect.length, reason: '${v.name}: entry count');
    for (var i = 0; i < v.expect.length; i++) {
      expect(
        got[i].descriptorType,
        v.expect[i].descriptorType,
        reason: '${v.name}: entry $i descriptorType',
      );
      expect(
        got[i].length,
        v.expect[i].length,
        reason: '${v.name}: entry $i length',
      );
      expect(
        got[i].bytes,
        v.expect[i].bytes,
        reason: '${v.name}: entry $i bytes',
      );
    }
  }

  test(
    'vector family coverage pinned: two positive entries + three bad tails + all-broken + stray tail + empty blob',
    () {
      expect(vectors, hasLength(8));
      expect(
        vectors.map((v) => v.boundary).toSet(),
        {
          'positive', // x2 (BOS / vendor: same class, different vectors)
          'zero-pad-tail',
          'blength-one',
          'blength-out-of-bounds',
          'all-broken',
          'stray-tail',
          'empty',
        },
        reason:
            'the boundary family named at acceptance must be complete (the two positive vectors share one boundary class)',
      );
    },
  );

  test('positive path: the two BOS descriptors consumed exactly', () {
    final v = vectorNamed('walker-bos-two-descriptors');
    final got = parseDescriptorBlob(v.blob);
    expectItems(got, v);
    // Read-only value-object surface (same as the config tree): the
    // returned list is frozen.
    expect(() => got.add(got.first), throwsUnsupportedError);
  });

  test(
    'positive path: vendor blob — type 0xFF and nonstandard lengths taken verbatim without interpretation',
    () {
      final v = vectorNamed('walker-vendor-two-descriptors');
      expectItems(parseDescriptorBlob(v.blob), v);
    },
  );

  test(
    'bytes = an independent copy of the blob (rewriting the blob afterwards does not bleed through)',
    () {
      final v = vectorNamed('walker-bos-two-descriptors');
      final blob = Uint8List.fromList(v.blob);
      final got = parseDescriptorBlob(blob);
      blob[0] = 0xAA;
      expect(
        got.first.bytes[0],
        0x05,
        reason: 'entry bytes are a copy, not a view',
      );
    },
  );

  test(
    'bad tail · zero-pad tail (bLength = 0): iteration terminates without throwing',
    () {
      final v = vectorNamed('walker-zero-pad-tail');
      expectItems(parseDescriptorBlob(v.blob), v);
    },
  );

  test(
    'bad tail · bLength = 1 (nonzero < 2): iteration terminates without throwing',
    () {
      final v = vectorNamed('walker-blength-one');
      expectItems(parseDescriptorBlob(v.blob), v);
    },
  );

  test(
    'bad tail · bLength beyond the remaining bound (mid-stream truncation): terminates without throwing, partial progress kept',
    () {
      final v = vectorNamed('walker-blength-out-of-bounds');
      expectItems(parseDescriptorBlob(v.blob), v);
    },
  );

  test('all-broken (first entry out of bounds) → empty list', () {
    final v = vectorNamed('walker-all-broken');
    expectItems(parseDescriptorBlob(v.blob), v);
    expect(parseDescriptorBlob(v.blob), isEmpty);
  });

  test('stray tail < 2 (lone byte): silent termination without throwing', () {
    final v = vectorNamed('walker-stray-single-byte');
    expectItems(parseDescriptorBlob(v.blob), v);
  });

  test('empty blob → empty list', () {
    final v = vectorNamed('walker-empty');
    expectItems(parseDescriptorBlob(v.blob), v);
    expect(parseDescriptorBlob(v.blob), isEmpty);
  });

  group(
    'bad-tail logging face (one-shot debug_hints parity with nusb `warn!`)',
    () {
      test('bLength<2 branch: one-shot hint (zero-pad-tail carrier)', () {
        parseDescriptorBlob(vectorNamed('walker-zero-pad-tail').blob);
        expect(debugHintLog, contains('descriptor-blength-too-small'));
        // One-shot semantics: repeated walks do not log again.
        parseDescriptorBlob(vectorNamed('walker-zero-pad-tail').blob);
        expect(
          debugHintLog.where((k) => k == 'descriptor-blength-too-small'),
          hasLength(1),
        );
      });

      test(
        'bLength<2 branch, nonzero shape (bLength=1): logs under the same key',
        () {
          parseDescriptorBlob(vectorNamed('walker-blength-one').blob);
          expect(debugHintLog, contains('descriptor-blength-too-small'));
        },
      );

      test(
        'out-of-bounds branch: one-shot hint (mid-stream truncation and all-broken share the key)',
        () {
          parseDescriptorBlob(vectorNamed('walker-blength-out-of-bounds').blob);
          expect(debugHintLog, contains('descriptor-blength-out-of-bounds'));
          // The all-broken vector shares the branch — the one-shot key stays
          // single.
          parseDescriptorBlob(vectorNamed('walker-all-broken').blob);
          expect(
            debugHintLog.where((k) => k == 'descriptor-blength-out-of-bounds'),
            hasLength(1),
          );
        },
      );

      test(
        'silent face: positive paths / stray tail < 2 / empty blob log nothing',
        () {
          parseDescriptorBlob(vectorNamed('walker-bos-two-descriptors').blob);
          parseDescriptorBlob(
            vectorNamed('walker-vendor-two-descriptors').blob,
          );
          parseDescriptorBlob(vectorNamed('walker-stray-single-byte').blob);
          parseDescriptorBlob(vectorNamed('walker-empty').blob);
          expect(
            debugHintLog.where((k) => k.startsWith('descriptor-')),
            isEmpty,
            reason:
                'the stray-tail < 2 branch has no nusb warn — parity keeps it silent; positive paths and the empty blob have no bad tail',
          );
        },
      );
    },
  );
}
