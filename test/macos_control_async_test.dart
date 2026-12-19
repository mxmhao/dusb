// Control-transfer async pure-function regressions: kernel timeout
// rounding and the refcon range dispatch encoding. Pure Dart layer (no
// dylib touched — macos_backend.dart top-level bindings are lazily
// evaluated), runnable in CI on all platforms.
import 'package:dusb/src/backend/macos/macos_backend.dart';
import 'package:test/test.dart';

void main() {
  group('kernelTimeoutMs（TO 双值取整——pipe 与控制传输提交面共用）', () {
    test('null = 永不（0）', () {
      expect(kernelTimeoutMs(null), 0);
    });

    test('整毫秒原样透传', () {
      expect(kernelTimeoutMs(const Duration(milliseconds: 5000)), 5000);
      expect(kernelTimeoutMs(const Duration(seconds: 1)), 1000);
    });

    test('亚毫秒正时长取整到 1ms（绝不落 0 = 永不）', () {
      expect(kernelTimeoutMs(const Duration(microseconds: 500)), 1);
      expect(kernelTimeoutMs(const Duration(microseconds: 1)), 1);
    });

    test('Duration.zero 防御性取 1ms（核心层已拦立即超时——后端最近似值）', () {
      // Zero would be read by the kernel as "never time out" — the
      // opposite of an immediate timeout, so defensively use 1.
      expect(kernelTimeoutMs(Duration.zero), 1);
    });
  });

  group('控制传输 refcon 区间编码（与 pipe IO transferId 空间隔离）', () {
    test('基址远离 transferId 现实上界（全局单调小整数）', () {
      // transferIds start at 1 and are per-process monotonic — the
      // realistic ceiling is far below 2^32; the base sits at 2^62
      // (positive, inside the signed 64-bit Dart int domain), so the two
      // ranges never intersect.
      expect(kControlRefconBase, greaterThan(0xffffffff));
      expect(kControlRefconBase, 1 << 62);
    });

    test('分派判据：基址段为控制传输、小整数段为 pipe IO', () {
      expect(isControlRefcon(kControlRefconBase), isTrue);
      expect(isControlRefcon(kControlRefconBase + 12345), isTrue);
      expect(isControlRefcon(1), isFalse);
      expect(isControlRefcon(0xffffffff), isFalse);
    });
  });
}
