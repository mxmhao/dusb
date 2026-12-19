// Direct test of the owned copy-out helper (the construction side of the
// default IN channel copy-out and the always-copy partialData path).
// Three contracts pinned:
// 1. exactly one copy, never an alias of the staging buffer (writing
//    staging back must not change an already delivered view);
// 2. independence across calls (deliveries must be fresh non-pooled
//    memory: a second call must not rewrite the first delivery);
// 3. the delivery outlives the staging buffer (the reverse direction
//    "staging dies → view survives" reliably pins the two lifetimes
//    apart; observing GC timing of "view dies → block freed" is not
//    reliable in CI).
//
// The direct test uses real FFI (malloc/memcpy/free resolved in-process,
// the same shape as the production path); byte-level correctness on the
// integration face is covered by the owned test family over the fake
// backend, which reaches this helper's memcpy on every platform CI.
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:dusb/src/backend/owned_copyout.dart';
import 'package:test/test.dart';

void main() {
  test(
    'byte correctness and non-staging aliasing: copied out exactly once, n may be shorter than the staging capacity',
    () {
      const cap = 512;
      final staging = calloc<Uint8>(cap);
      addTearDown(() => calloc.free(staging));
      for (var i = 0; i < cap; i++) {
        staging[i] = i & 0xff;
      }

      // Copy out the full n.
      final full = ownedCopyOut(staging, cap);
      expect(full.length, cap);
      expect(full, Uint8List.fromList(List.generate(cap, (i) => i & 0xff)));

      // Short-n copy-out (the actualLength / partialLength shape — first n bytes, no residue).
      final short = ownedCopyOut(staging, 300);
      expect(short.length, 300);
      expect(short, Uint8List.fromList(List.generate(300, (i) => i & 0xff)));

      // Not an alias of staging: writing staging back leaves delivered views unchanged (a real copy, not a view handoff).
      staging[0] = 0xff;
      expect(
        full[0],
        0,
        reason: 'the delivery is an owned copy, unaffected by staging rewrites',
      );
      expect(short[0], 0);
    },
  );

  test(
    'cross-call independence: fresh targets, no cross-aliasing (the fresh non-pooled contract pinned in CI)',
    () {
      const n = 256;
      final staging = calloc<Uint8>(n);
      addTearDown(() => calloc.free(staging));

      for (var i = 0; i < n; i++) {
        staging[i] = 0x11;
      }
      final first = ownedCopyOut(staging, n);
      expect(first.every((b) => b == 0x11), isTrue);

      // Second call with different content — if the target were reused (static block / pool slot), first would be rewritten.
      for (var i = 0; i < n; i++) {
        staging[i] = 0x22;
      }
      final second = ownedCopyOut(staging, n);
      expect(second.every((b) => b == 0x22), isTrue);
      expect(
        first.every((b) => b == 0x11),
        isTrue,
        reason:
            'every delivery is fresh non-pooled memory; earlier deliveries are not rewritten by later calls',
      );
      expect(identical(first, second), isFalse);

      // Non-aliasing: rewriting one delivery does not affect the other.
      first[0] = 0x99;
      expect(second[0], 0x22);
    },
  );

  test('the delivery outlives the staging release (lifetime observation)', () {
    const n = 1024;
    final staging = calloc<Uint8>(n);
    for (var i = 0; i < n; i++) {
      staging[i] = 0xab;
    }
    final view = ownedCopyOut(staging, n);
    calloc.free(
      staging,
    ); // staging returned (the same point where the registry settles) — the delivery must be unaffected

    expect(view.length, n);
    expect(
      view.every((b) => b == 0xab),
      isTrue,
      reason:
          'the delivery owns its memory (the finalizer manages the lifetime), decoupled from the staging release',
    );
    view[0] = 0x01; // writable view (asTypedList shape).
    expect(view[0], 0x01);
  });
}
