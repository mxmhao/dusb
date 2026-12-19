/// Runnable counterpart of the README quickstart; enumerates a device by
/// VID/PID and exercises the API surface.
library;

import 'dart:typed_data';

import 'package:dusb/dusb.dart';

Future<void> main() async {
  // ── 1. Enumeration and device identity ─────────────────────────────
  final devices = await listDevices();
  final dev = devices.firstWhere(
    (d) => d.vendorId == 0x1234 && d.productId == 0x5678,
  );
  final name = dev.product ?? 'VID/PID ${dev.vendorId}/${dev.productId}';
  print('found: $name');
  print(
    'serial: ${dev.serialNumber ?? "(null fallback; querySerialNumberString can confirm)"}',
  );

  // 1b. Structured selectors: selectors OR together, non-null fields
  // within one selector all AND; no match yields null.
  final picked = await requestDevice([
    const UsbDeviceSelector(vendorId: 0x1234, productId: 0x5678),
    const UsbDeviceSelector(serialNumber: 'ABC123'),
  ]);
  if (picked != null && picked.matches(const UsbDeviceSelector(klass: 0x0A))) {
    print(
      'CDC class device: ${picked.product}',
    ); // klass matches device- or interface-level class
  }

  // 1c. Group devices by bus: join on busId (null = unavailable; filter first).
  // ignore: unused_local_variable
  final byBus = <String, List<UsbDevice>>{
    for (final bus in await listBuses())
      if (bus.busId != null)
        bus.busId!: devices.where((d) => d.busId == bus.busId).toList(),
  };

  // ── 2. Open + descriptor tree + claim ──────────────────────────────
  final handle = await dev.open();
  print(
    'speed: ${handle.speed.name}',
  ); // speed snapshot carried over from enumeration
  final desc = handle.deviceDescriptor;
  print(
    'USB ${desc.usbVersion.toRadixString(16)}, ${handle.configurations.length} configs',
  );
  for (final config in handle.configurations) {
    for (final ifc in config.interfaces) {
      print('interface ${ifc.interfaceNumber} alt ${ifc.alternateSetting}');
      for (final ep in ifc.endpoints) {
        print(
          '  ep 0x${ep.endpointAddress.toRadixString(16)} ${ep.type} ${ep.direction}',
        );
      }
    }
  }
  final iface = await handle.claimInterface(0);

  // ── 3. Control transfer (read vendor string) ───────────────────────
  final manufacturer = await handle.getStringDescriptor(
    desc.manufacturerStringIndex,
    timeout: const Duration(seconds: 1),
  );
  print('manufacturer: $manufacturer');

  // 3b. LANGID enumeration: most devices report only [0x0409].
  // ignore: unused_local_variable
  final langs = await handle.getStringDescriptorSupportedLanguages(
    timeout: const Duration(seconds: 1),
  );

  // ── 4. The three bulk layers ───────────────────────────────────────
  final inEp = iface.endpoint(0x81) as UsbInEndpoint;
  final outEp = iface.endpoint(0x01) as UsbOutEndpoint;

  // 4a. Convenience one-shot
  final reply = await inEp.read(512, timeout: const Duration(seconds: 2));
  await outEp.write(reply);

  // 4b. Core submit: concurrent in-flight transfers, FIFO completion
  final f1 = inEp.submit(512);
  final f2 = inEp.submit(512);
  await outEp.submit(reply);
  final r1 = await f1; // submitted first completes first
  final r2 = await f2;
  print('got ${r1.actualLength} + ${r2.actualLength} bytes');

  // 4c. Pipeline
  final sub = inEp.stream(numTransfers: 4).listen(print);
  await outEp.sink(bufferSize: 4096).close();

  // ── 5. Interrupt (read one event) + hotplug ────────────────────────
  final intEp = iface.endpoint(0x82) as UsbInEndpoint;
  final event = await intEp.read(64);
  print('interrupt event: ${event.length} bytes');

  final hotplug = watchDevices().listen((e) {
    switch (e) {
      case UsbDeviceConnected(:final device):
        print('connected: VID ${device.vendorId}');
      case UsbDeviceDisconnected(:final id):
        print('gone: $id');
    }
  });

  // ── 6. Error handling ──────────────────────────────────────────────
  try {
    await inEp.read(512);
  } on UsbStallException {
    await inEp.clearHalt();
  } on UsbTransferDisconnectedException catch (e) {
    print('device gone mid-transfer, partial ${e.actualLength} bytes');
  } on UsbTimeoutException catch (e) {
    // Timeout sits in the UsbTransferException family (the base class
    // catches all); carries partial data received, same as cancellation.
    print('timeout, partial ${e.actualLength} bytes');
  }

  // ── 7. Zero-copy lease ─────────────────────────────────────────────
  final buf = inEp.allocateBuffer(64 * 1024); // costly: allocate once, reuse
  for (var i = 0; i < 3; i++) {
    final r = await inEp.submit(64 * 1024, buffer: buf);
    print(
      'frame $i: ${r.actualLength} bytes',
    ); // r.data is the current view of buf.bytes
    final keep = Uint8List.fromList(r.data); // ignore: unused_local_variable
    // ^ To keep the data beyond the next iteration, copy it out first.
  }
  buf.release(); // back to the pool; do not use buf afterwards (old views stay readable until close)

  // OUT zero-copy: allocate at max frame size, write into the view, submit
  // the identical buffer with an explicit length.
  final frame = r2.data; // example frame (owned copy from the default channel)
  final obuf = outEp.allocateBuffer(
    4096,
  ); // one max-frame allocation covers variable frames
  obuf.bytes.setAll(0, frame);
  await outEp.submit(
    obuf.bytes,
    buffer: obuf,
    length: frame.length,
  ); // zero-copy submission (bytes on wire = length)
  obuf.release(); // back to the pool

  await iface.release();
  await sub.cancel();
  await hotplug.cancel();
  await handle.close(); // full teardown (no preconditions; release not
  // required first): cancelAll on all endpoints → pool reclaim (Debug
  // reports leak counts) → close fd / dismantle the registry
}

/// 2b. Android / Linux desktop-sandbox fromFd seam.
///
/// The fd is obtained by the application layer (Android: the UsbManager
/// permission flow plus `UsbDeviceConnection.getFileDescriptor()` — a
/// full Kotlin walkthrough lives in `example/android_fromfd/`; Flatpak:
/// opened through the xdg-desktop-portal proxy).
/// fd ownership transfers on construction and `close()` closes it during
/// teardown; the handle chain (claim / control transfers / bulk) is
/// identical to `open()`. speed is a construction-time
/// `USBDEVFS_GET_SPEED` ioctl snapshot (kernel >= 6.3; older kernels
/// report unknown).
// ignore: unused_element
Future<void> fromFdDemo(int fdFromAppLayer) async {
  final handle = await UsbDeviceHandle.openFromFd(fdFromAppLayer);
  print('fromFd speed: ${handle.speed.name}');
  // …claimInterface / control transfers / bulk mirror sections 2–4 above.
  // On Android, listDevices / watchDevices / listBuses throw
  // UnsupportedError — device discovery belongs to the application layer…
  await handle.close(); // the fd is closed here (idempotent)
}
