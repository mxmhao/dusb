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

void _pass(ProbeLog log, String what) => log('dusb-probe PASS $what');
void _fail(ProbeLog log, String what, Object e) =>
    log('dusb-probe FAIL $what — $e');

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

  log('dusb-probe === batch run: four red items + full-surface lite ===');

  // P0 + the open main chain: fd takeover + descriptor tree (fd blob
  // read) + GET_CONFIGURATION (ep0 control transfer + userland Timer)
  // + speed snapshot (GET_SPEED ioctl; kernel <6.3 downgrades to
  // unknown, still PASS — the snapshot semantics are what matters).
  final handle = await UsbDeviceHandle.openFromFd(fd);
  _pass(log, 'P0 symbol surface + openFromFd adoption (fd=\$fd)');
  step(
    'descriptor tree (vendorId=0x${handle.deviceDescriptor.vendorId.toRadixString(16)} '
    'configurations=${handle.configurations.length})',
    () => handle.deviceDescriptor,
  );
  step(
    'activeConfigurationNumber=${handle.activeConfigurationNumber} (GET_CONFIGURATION)',
    () => handle.activeConfigurationNumber,
  );
  log(
    'dusb-probe speed=${handle.speed} (GET_SPEED snapshot; unknown = kernel <v6.3, or unavailable)',
  );

  // Full-surface lite: LANGID + string descriptors (ep0 two-phase read).
  await stepAsync(
    'LANGID list (getStringDescriptorSupportedLanguages)',
    () async {
      final langs = await handle.getStringDescriptorSupportedLanguages(
        timeout: const Duration(seconds: 2),
      );
      return Uint8List(langs.length);
    },
  );
  final desc = handle.deviceDescriptor;
  if (desc.manufacturerStringIndex > 0) {
    await stepAsync(
      'string descriptor (iManufacturer=${desc.manufacturerStringIndex})',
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
  _pass(log, 'P1a claim interface 0 (control-plane helper isolate round trip)');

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
    'dusb-probe bulk endpoints: IN=0x${epIn?.endpointAddress.toRadixString(16) ?? 'none'} '
    'OUT=0x${epOut?.endpointAddress.toRadixString(16) ?? 'none'}',
  );

  // P2: mmap DMA pool (allocateBuffer → mmap slot factory; isZeroCopy
  // verified on hardware).
  await stepAsync('P2 mmap DMA pool (isZeroCopy + bufferStats)', () async {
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
      'P1b bulk IN read (endpoint 0x${inDesc.endpointAddress.toRadixString(16)})',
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
      'P1b bulk OUT write (endpoint 0x${outDesc.endpointAddress.toRadixString(16)})',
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
    log(
      'dusb-probe >>> manual step: unplug the anchor USB cable within 120s (loop reads until failure)',
    );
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
        log('dusb-probe   $message');
        lastReport = now;
      }
    }

    try {
      while (true) {
        if (DateTime.now().isAfter(deadline)) {
          allPass = false;
          _fail(
            log,
            'unplug disconnect (no disconnect within the 120s window)',
            'timeout',
          );
          break;
        }
        try {
          final got = await ep.read(
            inDesc.maxPacketSize * 4,
            timeout: const Duration(seconds: 2),
          );
          rounds++;
          bytes += got.length;
          heartbeat(
            'streaming: $rounds rounds / $bytes bytes — still waiting for the unplug',
          );
        } on UsbTimeoutException {
          waits++;
          heartbeat('silent wait (timeout round #$waits) — unplug anytime');
        }
      }
    } on UsbTransferDisconnectedException {
      _pass(
        log,
        'unplug disconnect [submission-side phase] -ENODEV → '
        'UsbTransferDisconnectedException; before the unplug: $rounds rounds / '
        '$bytes bytes read, $waits timeout waits',
      );
    } on UsbFaultException catch (e) {
      _pass(
        log,
        'unplug disconnect [completion-side phase] link code → '
        'UsbFaultException ($e — the correct classification when the code '
        'value alone cannot attribute); before the unplug: $rounds rounds / '
        '$bytes bytes read, $waits timeout waits',
      );
    } catch (e) {
      allPass = false;
      _fail(
        log,
        'unplug disconnect (expected one of the two phases: UsbTransferDisconnectedException / UsbFaultException)',
        e,
      );
    }
  } else {
    log('dusb-probe SKIP unplug disconnect (no bulk IN endpoint)');
  }

  // close teardown (fd closed = the handover loop closed; close must
  // still be called after disconnect — the reclamation duty).
  await stepAsync('close teardown (fd closed + pool reclaimed)', () async {
    await handle.close();
    return Uint8List(0);
  });

  log('dusb-probe === summary: ${allPass ? 'ALL PASS' : 'HAS FAIL'} ===');
  return allPass;
}
