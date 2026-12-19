/// Debug hint family.
///
/// One-shot hints (stderr, debug mode; one fire per hint kind per process
/// — repeats do not spam) plus the close buffer-leak report (recorded per
/// close, not one-shot). Hints and reports are also recorded into
/// in-process logs (`@visibleForTesting` readout), so regression
/// assertions do not depend on stderr capture.
library;

import 'dart:io';

import 'package:meta/meta.dart';

/// Debug-mode detection (the assert idiom — true under `dart test` / `dart
/// run --enable-asserts`, false in production AOT).
final bool _debugMode = (() {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  return enabled;
})();

final Set<String> _firedHints = {};
final List<String> _hintLog = [];
final List<String> _leakReports = [];

/// One-shot hints already fired (key order = firing order; regression
/// assertion face).
@visibleForTesting
List<String> get debugHintLog => List.unmodifiable(_hintLog);

/// Close buffer-leak reports, one entry per close that had unreturned
/// buffers.
@visibleForTesting
List<String> get debugCloseLeakReports => List.unmodifiable(_leakReports);

/// Clears the logs and one-shot marks (test isolation).
@visibleForTesting
void resetDebugLogs() {
  _firedHints.clear();
  _hintLog.clear();
  _leakReports.clear();
}

/// One-shot hint ([key] is the kind key, [message] the human-readable
/// text).
void _hintOnce(String key, String message) {
  if (!_firedHints.add(key)) return;
  _hintLog.add(key);
  if (_debugMode) stderr.writeln('dusb(debug)：$message');
}

/// Non-identical copy-path demotion hint: the data of `submit(data,
/// buffer:)` is not the same object as the buffer's current view — the
/// pooled allocation saved the staging but not this copy; usually a slip
/// away from the zero-copy posture (write into `buf.bytes`, then submit
/// `buf.bytes` itself).
void hintNonIdenticalCopy() => _hintOnce(
  'non-identical-copy',
  'submit(data, buffer:) 的 data 与 buffer.bytes 非同一对象——已走拷入路径'
      '（复用分配、不省拷贝）；零拷贝姿势 = 写入 buf.bytes 后提交 buf.bytes 本身'
      '。',
);

/// Parameter-misuse simulated-completion hint: "misuse surfaces on the
/// completion side" decouples the error's stack from the call site; the
/// synchronous hint restores debuggability.
void hintInvalidTransferParam() => _hintOnce(
  'invalid-transfer-param',
  '参数误用型模拟完成（UsbInvalidTransferException）——该 Future 错误与'
      '提交调用点的堆栈脱钩，请就近检查提交参数（缓冲状态 / 跨句柄 / 容量 / '
      '长度域 / 零长）',
);

/// Explicit length beyond the current view length on an identical
/// submission: bytes outside the view are stale data — the risk face of a
/// silent "frame + stale tail" data error.
void hintStaleTail() => _hintOnce(
  'stale-tail',
  'identical 提交的显式 length 越当前视图长度——视图外字节为陈旧数据'
      '（视图外为陈旧数据）',
);

/// Mixed submission-face hint: bare submit / write / submitZlp while an
/// active sink exists on the same endpoint — the on-wire order relative to
/// the sink's enqueued data is not guaranteed (the sink queues and delays
/// the actual submission; FIFO orders only transfers that truly enter the
/// system). An endpoint should use a single submission face exclusively.
void hintMixedSubmissionFace() => _hintOnce(
  'mixed-submission-face',
  '同端点存在活跃 sink：裸 submit/write/submitZlp 与 sink 入队数据的线上'
      '相对顺序不保证（sink 内部排队延迟实际提交）——端点宜独占使用一种'
      '提交面。',
);

/// Close buffer-leak report: count and total capacity of unreturned
/// buffers (development-time visibility; no release commitment).
void reportLeakedBuffers(int count, int totalCapacity) {
  if (count <= 0) return;
  _leakReports.add('close-leak:$count:$totalCapacity');
  if (_debugMode) {
    stderr.writeln(
      'dusb(debug)：handle.close() 回收句柄级池——未归还缓冲 $count 个、'
      '总容量 $totalCapacity 字节。',
    );
  }
}

/// Android desktop-face rejection hint: enumeration / hotplug / listBuses
/// are unavailable on Android — device discovery / permissions belong to
/// the app layer (android.hardware.usb.UsbManager); the library provides
/// only the `UsbDeviceHandle.openFromFd(fd)` seam.
void hintAndroidFaceRejected() => _hintOnce(
  'android-face-rejected',
  '枚举 / hotplug / listBuses 在 Android 不受支持——设备发现归应用层'
      '（android.hardware.usb.UsbManager），库仅提供 openFromFd 接缝。',
);

/// Raw descriptor-blob traversal bad-tail hint, bLength < 2: the entry
/// header's declared length cannot point past itself (zero-padding tail /
/// bLength = 1); traversal terminates here.
void hintDescriptorBLengthTooSmall(int offset, int bLength) => _hintOnce(
  'descriptor-blength-too-small',
  '裸描述符遍历终止：偏移 $offset 处 bLength $bLength < 2（含零填充尾），'
      '无法指向下一描述符——其后字节不产出条目。',
);

/// Raw descriptor-blob traversal bad-tail hint, bLength beyond the
/// remaining bytes: the declared length overruns the blob (mid-stream
/// truncation); traversal terminates here.
void hintDescriptorBLengthOutOfBounds(int offset, int bLength, int remaining) =>
    _hintOnce(
      'descriptor-blength-out-of-bounds',
      '裸描述符遍历终止：偏移 $offset 处 bLength $bLength 越剩余 $remaining '
          '字节（中途截断）——其后字节不产出条目。',
    );
