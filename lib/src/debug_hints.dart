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
  if (_debugMode) stderr.writeln('dusb(debug): $message');
}

/// Non-identical copy-path demotion hint: the data of `submit(data,
/// buffer:)` is not the same object as the buffer's current view — the
/// pooled allocation saved the staging but not this copy; usually a slip
/// away from the zero-copy posture (write into `buf.bytes`, then submit
/// `buf.bytes` itself).
void hintNonIdenticalCopy() => _hintOnce(
  'non-identical-copy',
  'submit(data, buffer:) with data not identical to buffer.bytes — the '
      'copy-in path was taken (allocation reused, the copy not saved); the '
      'zero-copy posture is to write into buf.bytes and submit buf.bytes '
      'itself',
);

/// Parameter-misuse simulated-completion hint: "misuse surfaces on the
/// completion side" decouples the error's stack from the call site; the
/// synchronous hint restores debuggability.
void hintInvalidTransferParam() => _hintOnce(
  'invalid-transfer-param',
  'parameter-misuse simulated completion (UsbInvalidTransferException) — '
      'the Future error is decoupled from the submitting call site\'s stack; '
      'check the submission parameters nearby (buffer state / cross-handle '
      '/ capacity / length domain / zero length)',
);

/// Explicit length beyond the current view length on an identical
/// submission: bytes outside the view are stale data — the risk face of a
/// silent "frame + stale tail" data error.
void hintStaleTail() => _hintOnce(
  'stale-tail',
  'identical submission with an explicit length beyond the current view '
      'length — bytes outside the view are stale data',
);

/// Mixed submission-face hint: bare submit / write / submitZlp while an
/// active sink exists on the same endpoint — the on-wire order relative to
/// the sink's enqueued data is not guaranteed (the sink queues and delays
/// the actual submission; FIFO orders only transfers that truly enter the
/// system). An endpoint should use a single submission face exclusively.
void hintMixedSubmissionFace() => _hintOnce(
  'mixed-submission-face',
  'an active sink exists on this endpoint: the on-wire order of bare '
      'submit/write/submitZlp against sink-enqueued data is not guaranteed '
      '(the sink queues and delays the actual submission) — an endpoint '
      'should use a single submission face exclusively',
);

/// Close buffer-leak report: count and total capacity of unreturned
/// buffers (development-time visibility; no release commitment).
void reportLeakedBuffers(int count, int totalCapacity) {
  if (count <= 0) return;
  _leakReports.add('close-leak:$count:$totalCapacity');
  if (_debugMode) {
    stderr.writeln(
      'dusb(debug): handle.close() reclaimed the handle-level pool — '
      '$count unreturned buffer(s), $totalCapacity bytes total capacity.',
    );
  }
}

/// Android desktop-face rejection hint: enumeration / hotplug / listBuses
/// are unavailable on Android — device discovery / permissions belong to
/// the app layer (android.hardware.usb.UsbManager); the library provides
/// only the `UsbDeviceHandle.openFromFd(fd)` seam.
void hintAndroidFaceRejected() => _hintOnce(
  'android-face-rejected',
  'enumeration / hotplug / listBuses are unsupported on Android — device '
      'discovery belongs to the app layer '
      '(android.hardware.usb.UsbManager); the library provides only the '
      'openFromFd seam',
);

/// Raw descriptor-blob traversal bad-tail hint, bLength < 2: the entry
/// header's declared length cannot point past itself (zero-padding tail /
/// bLength = 1); traversal terminates here.
void hintDescriptorBLengthTooSmall(int offset, int bLength) => _hintOnce(
  'descriptor-blength-too-small',
  'raw descriptor traversal terminated: bLength $bLength < 2 at offset '
      '$offset (zero-padding tail included); it cannot point past itself to '
      'the next descriptor — bytes after it yield no entries',
);

/// Raw descriptor-blob traversal bad-tail hint, bLength beyond the
/// remaining bytes: the declared length overruns the blob (mid-stream
/// truncation); traversal terminates here.
void hintDescriptorBLengthOutOfBounds(int offset, int bLength, int remaining) =>
    _hintOnce(
      'descriptor-blength-out-of-bounds',
      'raw descriptor traversal terminated: bLength $bLength at offset '
          '$offset exceeds the $remaining remaining bytes (truncated '
          'mid-stream) — bytes after it yield no entries',
    );
