// Control-transfer async pure-function regressions: kernel timeout
// rounding and the refcon range dispatch encoding. Pure Dart layer (no
// dylib touched — macos_backend.dart top-level bindings are lazily
// evaluated), runnable in CI on all platforms.
import 'package:dusb/src/backend/macos/macos_backend.dart';
import 'package:test/test.dart';

void main() {
  group(
    'kernelTimeoutMs (TO dual-value rounding — shared by the pipe and control-transfer submit faces)',
    () {
      test('null = never (0)', () {
        expect(kernelTimeoutMs(null), 0);
      });

      test('whole milliseconds pass through as-is', () {
        expect(kernelTimeoutMs(const Duration(milliseconds: 5000)), 5000);
        expect(kernelTimeoutMs(const Duration(seconds: 1)), 1000);
      });

      test(
        'sub-millisecond positive durations round up to 1ms (never 0 = never)',
        () {
          expect(kernelTimeoutMs(const Duration(microseconds: 500)), 1);
          expect(kernelTimeoutMs(const Duration(microseconds: 1)), 1);
        },
      );

      test(
        'Duration.zero defensively maps to 1ms (the core layer already intercepts immediate timeouts — the nearest backend value)',
        () {
          // Zero would be read by the kernel as "never time out" — the
          // opposite of an immediate timeout, so defensively use 1.
          expect(kernelTimeoutMs(Duration.zero), 1);
        },
      );
    },
  );

  group(
    'control-transfer refcon range encoding (isolated from the pipe IO transferId space)',
    () {
      test(
        'the base sits far above the realistic transferId ceiling (globally monotonic small integers)',
        () {
          // transferIds start at 1 and are per-process monotonic — the
          // realistic ceiling is far below 2^32; the base sits at 2^62
          // (positive, inside the signed 64-bit Dart int domain), so the two
          // ranges never intersect.
          expect(kControlRefconBase, greaterThan(0xffffffff));
          expect(kControlRefconBase, 1 << 62);
        },
      );

      test(
        'dispatch criteria: the base range = control transfers, the small-integer range = pipe IO',
        () {
          expect(isControlRefcon(kControlRefconBase), isTrue);
          expect(isControlRefcon(kControlRefconBase + 12345), isTrue);
          expect(isControlRefcon(1), isFalse);
          expect(isControlRefcon(0xffffffff), isFalse);
        },
      );
    },
  );
}
