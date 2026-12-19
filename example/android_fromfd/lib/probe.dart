// Hardware-run probe sequence for the fromFd seam — the shell's batch
// driver:
//
// - P0 symbol surface: `openFromFd` itself is the probe — bionic
//   `DynamicLibrary.process()` symbol resolution along the whole chain
//   (errno slot included); failures surface here;
// - P1 isolate surface: claim (control-plane helper isolate round trip)
//   + bulk submission (usbfs event-pump spawn) — completion reclaim /
//   FIFO ordering verified on hardware;
// - P2 mmap DMA: `allocateBuffer` (mmap slot factory) +
//   `isZeroCopy` / `bufferStats` — the kernel usbfs shared-memory path
//   verified on hardware;
// - P3 permission flow: MainActivity's UsbManager dialog → fd handover
//   (this probe's entry fd is its product);
// - Full-surface lite: openFromFd → descriptor tree →
//   GET_CONFIGURATION → LANGID + string descriptors → bidirectional
//   bulk → (manual unplug) disconnect two-phase → close teardown (fd
//   closed).
//
// Every step logs PASS/FAIL, with a summary at the end.
library;

import 'dart:typed_data';

import 'package:dusb/dusb.dart';

/// Probe log sink (consumed by both the shell UI and the flutter run
/// console).
typedef ProbeLog = void Function(String line);

void _pass(ProbeLog log, String what) =>
    log('dusb-probe[android0140] PASS $what');
void _fail(ProbeLog log, String what, Object e) =>
    log('dusb-probe[android0140] FAIL $what —— $e');

/// P0 + P1 prerequisites + the full-surface lite main chain (fd = the
/// application layer's UsbManager handover product).
///
/// Unplug step: repeatedly submit 2s-bounded short reads until failure
/// — after the physical unplug, the next submission/completion ending
/// with `UsbTransferDisconnectedException` (endpoint-transfer-family
/// disconnect, -ENODEV lineage) is the PASS (120s total window).
Future<bool> runAndroidFromFdProbe(int fd, {required ProbeLog log}) async {
  var allPass = true;
  void step(String what, Object Function() fn) {
    try {
      fn();
      _pass(log, what);
    } catch (e) {
      allPass = false;
      _fail(log, what, e);
    }
  }

  Future<void> stepAsync(String what, Future<Object> Function() fn) async {
    try {
      await fn();
      _pass(log, what);
    } catch (e) {
      allPass = false;
      _fail(log, what, e);
    }
  }

  log('dusb-probe[android0140] === 批首跑：红四项 + 全要素 lite ===');

  // P0 + the open main chain: fd takeover + descriptor tree (fd blob
  // read) + GET_CONFIGURATION (ep0 control transfer + userland Timer)
  // + speed snapshot (GET_SPEED ioctl; kernel <6.3 downgrades to
  // unknown, still PASS — the snapshot semantics are what matters).
  final handle = await UsbDeviceHandle.openFromFd(fd);
  _pass(log, 'P0 符号面 + openFromFd 采用（fd=$fd）');
  step(
    '描述符树（vendorId=0x${handle.deviceDescriptor.vendorId.toRadixString(16)} '
    'configurations=${handle.configurations.length}）',
    () => handle.deviceDescriptor,
  );
  step(
    'activeConfigurationNumber=${handle.activeConfigurationNumber}（GET_CONFIGURATION）',
    () => handle.activeConfigurationNumber,
  );
  log(
    'dusb-probe[android0140] speed=${handle.speed}（GET_SPEED 快照；unknown = 内核 <v6.3 或不可得）',
  );

  // Full-surface lite: LANGID + string descriptors (ep0 two-phase read).
  await stepAsync('LANGID 列表（getStringDescriptorSupportedLanguages）', () async {
    final langs = await handle.getStringDescriptorSupportedLanguages(
      timeout: const Duration(seconds: 2),
    );
    return Uint8List(langs.length);
  });
  final desc = handle.deviceDescriptor;
  if (desc.manufacturerStringIndex > 0) {
    await stepAsync(
      '字符串描述符（iManufacturer=${desc.manufacturerStringIndex}）',
      () async {
        final s = await handle.getStringDescriptor(
          desc.manufacturerStringIndex,
          timeout: const Duration(seconds: 2),
        );
        return Uint8List(s.length);
      },
    );
  }

  // P1 + P2: claim (helper round trip) → endpoint discovery → mmap
  // pool → bidirectional bulk (pump spawn + completion reclaim).
  final iface = await handle.claimInterface(0);
  _pass(log, 'P1a claim 接口 0（控制面 helper isolate 往返）');

  // Endpoint auto-discovery (descriptor-driven first bidirectional bulk
  // pair; no hardcoding).
  final alt = iface.descriptor;
  UsbEndpointDescriptor? epIn, epOut;
  for (final e in alt.endpoints) {
    if (e.type != UsbEndpointType.bulk) continue;
    if (e.direction == UsbDirection.input) {
      epIn ??= e;
    } else {
      epOut ??= e;
    }
  }
  log(
    'dusb-probe[android0140] bulk 端点：IN=0x${epIn?.endpointAddress.toRadixString(16) ?? '无'} '
    'OUT=0x${epOut?.endpointAddress.toRadixString(16) ?? '无'}',
  );

  // P2: mmap DMA pool (allocateBuffer → mmap slot factory; isZeroCopy
  // verified on hardware).
  await stepAsync('P2 mmap DMA 池（isZeroCopy + bufferStats）', () async {
    final buf = handle.allocateBuffer(4096);
    try {
      buf.bytes.setAll(0, List.filled(64, 0xA5));
      return Uint8List.fromList([
        buf.isZeroCopy ? 1 : 0,
        handle.bufferStats.poolBytes,
      ]);
    } finally {
      buf.release();
    }
  });

  // P1b: bidirectional bulk (IN read stream / OUT write — pump poll
  // loop + URB reap).
  final inDesc = epIn;
  if (inDesc != null) {
    final ep = iface.endpoint(inDesc.endpointAddress) as UsbInEndpoint;
    await stepAsync(
      'P1b bulk IN 读（端点 0x${inDesc.endpointAddress.toRadixString(16)}）',
      () async {
        final got = await ep.read(
          inDesc.maxPacketSize * 4,
          timeout: const Duration(seconds: 3),
        );
        return Uint8List(got.length);
      },
    );
  }
  final outDesc = epOut;
  if (outDesc != null) {
    final ep = iface.endpoint(outDesc.endpointAddress) as UsbOutEndpoint;
    await stepAsync(
      'P1b bulk OUT 写（端点 0x${outDesc.endpointAddress.toRadixString(16)}）',
      () async {
        return await ep.write(
          Uint8List.fromList(List.filled(outDesc.maxPacketSize, 0x5A)),
          timeout: const Duration(seconds: 3),
        );
      },
    );
  }

  // Unplug disconnect (manual step): loop reads until failure — a
  // streaming firmware's bulk IN always has data ready, so a single
  // read never stalls and a passive wait window is useless; instead
  // repeatedly submit short reads (2s timeout each, 120s total window)
  // and PASS when either disconnect phase terminates the loop.
  //
  // Two-phase criteria: a transfer in flight exactly at unplug time is
  // completed by the HCD with a link error code → `UsbFaultException`
  // (e.g. overrun — the code value is indistinguishable from a real
  // link error, so Fault is the correct classification); a new
  // submission after the unplug is rejected with `-ENODEV` →
  // `UsbTransferDisconnectedException` (the submission side is always
  // this one). With a streaming firmware the in-flight window is tiny
  // and most terminations land on the submission side; with a silent
  // firmware they land on the completion side — both phases are
  // correct outcomes.
  //
  // A per-round timeout just extends the wait: with a silent device,
  // failing the whole round on one 2s timeout would flag every round
  // before the unplug as a failure; after the unplug the next read ends
  // with the disconnect family under either firmware shape, and window
  // exhaustion is the single deadline FAIL.
  if (inDesc != null) {
    log('dusb-probe[android0140] >>> 人工步骤：120s 内拔掉锚的 USB 线（循环读至失败）');
    final ep = iface.endpoint(inDesc.endpointAddress) as UsbInEndpoint;
    final deadline = DateTime.now().add(const Duration(seconds: 120));
    // Throttled summary (one line per second): a streaming firmware
    // completes each read within a few ms, and printing per round would
    // flood thousands of lines; both firmware shapes keep one visible
    // heartbeat.
    var rounds = 0;
    var bytes = 0;
    var waits = 0;
    var lastReport = DateTime.now();
    void heartbeat(String message) {
      final now = DateTime.now();
      if (now.difference(lastReport) >= const Duration(seconds: 1)) {
        log('dusb-probe[android0140]   $message');
        lastReport = now;
      }
    }

    try {
      while (true) {
        if (DateTime.now().isAfter(deadline)) {
          allPass = false;
          _fail(log, '拔线断连（120s 窗内未见断连）', 'timeout');
          break;
        }
        try {
          final got = await ep.read(
            inDesc.maxPacketSize * 4,
            timeout: const Duration(seconds: 2),
          );
          rounds++;
          bytes += got.length;
          heartbeat('在流读 $rounds 轮 / $bytes 字节——继续等拔线');
        } on UsbTimeoutException {
          waits++;
          heartbeat('静默在等（超时 $waits 轮）——随时拔线');
        }
      }
    } on UsbTransferDisconnectedException {
      _pass(
        log,
        '拔线断连【提交侧相位】-ENODEV → UsbTransferDisconnectedException；'
        '拔线前共读 $rounds 轮 / $bytes 字节、超时等待 $waits 轮',
      );
    } on UsbFaultException catch (e) {
      _pass(
        log,
        '拔线断连【完成侧相位】链路码 → UsbFaultException（$e——'
        '码值不可判连的正判形态，§5.1.3 表注）；拔线前共读 $rounds 轮 / '
        '$bytes 字节、超时等待 $waits 轮',
      );
    } catch (e) {
      allPass = false;
      _fail(
        log,
        '拔线断连（预期两相位之一：UsbTransferDisconnectedException / UsbFaultException）',
        e,
      );
    }
  } else {
    log('dusb-probe[android0140] SKIP 拔线断连（无 bulk IN 端点）');
  }

  // close teardown (fd closed = the handover loop closed; close must
  // still be called after disconnect — the reclamation duty).
  await stepAsync('close 收口（fd 关闭 + 池回收）', () async {
    await handle.close();
    return Uint8List(0);
  });

  log(
    'dusb-probe[android0140] === 汇总：${allPass ? 'ALL PASS' : 'HAS FAIL'} ===',
  );
  return allPass;
}
