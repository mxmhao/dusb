# dusb

[![pub version](https://img.shields.io/pub/v/dusb.svg)](https://pub.dev/packages/dusb)
[![License: BSD-3-Clause](https://img.shields.io/badge/License-BSD--3--Clause-blue.svg)](https://github.com/mxmhao/dusb/blob/main/LICENSE)
[![Dart SDK ^3.12.2](https://img.shields.io/badge/Dart%20SDK-%5E3.12.2-0175C2.svg)](https://dart.dev)
[![CI](https://github.com/mxmhao/dusb/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mxmhao/dusb/actions/workflows/ci.yml)

English | [简体中文](README_zh.md)

A pure-Dart USB host library. dusb talks straight to the operating
system's USB stack — macOS IOKit, Windows WinUSB, Linux usbfs — via
dart:ffi, with **no libusb and no bundled native artifacts** (nothing
to compile, nothing to ship). The API follows Dart conventions
(Future/Stream, exceptions over results); the architecture is
inspired by Rust's [nusb].

[nusb]: https://github.com/kevinmehall/nusb

## Features

- **Three transfer layers** on every bulk/interrupt endpoint:
  one-shot `read`/`write` with timeout, Future-per-transfer `submit`
  with FIFO completion, and pipelined `stream`/`sink` with runtime
  depth control.
- **Two data channels**: owned `Uint8List` by default (exactly one
  copy), explicit zero-copy buffer leases for hot paths.
- **Hotplug** as a native single-subscription `Stream`, with per-id
  attach/detach normalization and a merged-baseline mode.
- **Typed exceptions**: a small enumerable hierarchy with OS error
  codes attached; every transfer outcome — including cancellation,
  timeout and disconnect — settles through that transfer's Future.
- **Structured device selection** (`requestDevice` +
  `UsbDeviceSelector`), bus enumeration with platform subclasses, and
  descriptor-tree parsing with strict validation.
- Works on the **Dart VM** (CLI tools, services, Flutter desktop
  apps) and — as a `fromFd` subset — on **Android**, where device
  discovery belongs to the app layer.

## Platform support

| | macOS | Windows | Linux | Android |
|---|---|---|---|---|
| Enumeration / hotplug | ✅ | ✅ | ✅ | via app layer (`UsbManager`) |
| Open / claim / transfers | ✅ | ✅ (WinUSB devices, see below) | ✅ | ✅ via `openFromFd(fd)` |
| Control transfers | interface-level | interface-level only | device + interface | device + interface |
| Zero-copy (DMA direct) | ✅ | ✅ | ✅ (usbfs mmap) | ✅ (same backend) |

Dart SDK ^3.12.2; pure Dart package, no native build step.

## Quickstart

```dart
import 'package:dusb/dusb.dart';

Future<void> main() async {
  // Enumerate; pick a device by VID/PID (no context / init calls).
  final dev = await requestDevice([
    const UsbDeviceSelector(vendorId: 0x1234, productId: 0x5678),
  ]);
  if (dev == null) return;

  // Object chain: open → claim → endpoint.
  final handle = await dev.open();
  final iface = await handle.claimInterface(0);
  final inEp = iface.endpoint(0x81) as UsbInEndpoint;   // address fixes direction
  final outEp = iface.endpoint(0x01) as UsbOutEndpoint;

  // One-shot with timeout …
  final reply = await inEp.read(512, timeout: const Duration(seconds: 2));
  await outEp.write(reply);

  // … Future-per-transfer with FIFO completion (several in flight =
  // a pipeline; completion order = submission order) …
  final f1 = inEp.submit(512);
  final f2 = inEp.submit(512);
  print('${(await f1).actualLength} + ${(await f2).actualLength} bytes');

  // … or pipelined streams and sinks.
  final sub = inEp.stream(numTransfers: 4).listen(print);
  await outEp.sink(bufferSize: 4096).close();

  await sub.cancel();
  await iface.release();
  await handle.close();   // full teardown: cancels, reclaims the pool, closes the fd
}
```

A complete tour — control transfers, string descriptors, interrupt
endpoints, hotplug, error handling and zero-copy leases — lives in
[example/quickstart.dart](example/quickstart.dart), kept equivalent
to the snippets here.

### Error handling

Failures carry types, not just messages — and partial data where it
exists:

```dart
try {
  await inEp.read(512);
} on UsbStallException {
  await inEp.clearHalt();
} on UsbTransferDisconnectedException catch (e) {
  print('device gone mid-transfer, got ${e.actualLength} bytes');
} on UsbTimeoutException catch (e) {
  print('timeout, got ${e.actualLength} bytes');
}
```

Control-transfer failures have a single complete catch surface,
`UsbControlException`; `UsbTransferException` covers endpoint
transfers; `UsbException` is the library-wide base.

### Zero-copy leases (opt-in)

For hot paths, allocate once and reuse: submit with a `UsbBuffer`
and the OS writes straight into pool memory (`r.data` is the buffer
view — copy it if you need it to outlive the next submission).
Buffer memory stays valid until `handle.close()`, so stale views
never dangle. See `UsbBuffer` API docs for the lease contract.

### Hotplug

```dart
final sub = watchDevices().listen((e) {
  switch (e) {
    case UsbDeviceConnected(:final device):
      print('connected: ${device.product}');
    case UsbDeviceDisconnected(:final id):
      print('gone: $id');
  }
});
```

Same-id attach/detach events strictly alternate; re-enumeration
pairs are delivered in full (re-list for a fresh view). `Connected`
does not promise `open()` succeeds immediately — retry in
timing-sensitive code.

## Platform notes

**Windows — drivers are a hard prerequisite.** Ordinary USB devices
ship bound to class drivers (HID, storage, serial …) and **cannot be
used by dusb without WinUSB**. Rebinding a driver disables the
device's original function immediately (keyboards stop typing, drive
letters vanish) — verify the VID/PID (`dusb -v` helps) before
touching anything. Repair paths: Zadig for one-off devices, a signed
INF via pnputil for fleet deployment, or WCID firmware for device
authors. Claiming an incompatible driver fails with
`UsbIncompatibleDriverException` carrying structured hints.

**Linux — permissions.** Enumeration, string getters and hotplug
watching need no privileges; anything from `open()` on needs write
access to the `/dev/bus/usb` device node (the usbfs completion
notification only fires for write-mode fds — read-only is not
enough, even for receive-only use). Fix it with a udev rule keyed on
VID/PID (`TAG+="uaccess"` for desktop sessions, or a group + mode
for services); `chmod` on the node evaporates on replug. A denied
`open()` throws `UsbPermissionDeniedException` with the guidance
inline.

**Android — fromFd subset.** `listDevices()` / `watchDevices()` /
`listBuses()` are unsupported on Android: discovery and the
permission dialog belong to the app layer
(`android.hardware.usb.UsbManager`). The library's entry point is
`UsbDeviceHandle.openFromFd(fd)` with the fd from
`UsbDeviceConnection.getFileDescriptor()` — everything after
(claim, control, bulk, streams) is identical to the desktop shape.
The same seam serves Linux desktop sandboxes (Flatpak /
xdg-desktop-portal brokered fds). A full worked example (Kotlin
permission flow + bulk roundtrip + unplug handling) lives in
[example/android_fromfd/](example/android_fromfd/).

## Differences from nusb

dusb follows nusb closely; the deliberate divergences:

- **Exception results instead of `Completion` values** — Dart
  convention; partial data rides on the exception
  (`actualLength` / `partialData`).
- **`UsbBuffer` leases instead of `Buffer` ownership transfer** —
  Dart's `Uint8List` has no ownership; "pool memory valid until
  close" replaces drop-time safety.
- **Sealed endpoint classes** (`UsbInEndpoint`/`UsbOutEndpoint`)
  instead of phantom-typed `Endpoint<EpType, Dir>`.
- **Root hubs excluded on every platform** (nusb includes them on
  macOS) — a cross-platform consistent device set wins; Linux's
  `rootHub` view remains reachable via `listBuses()`.
- **`reset()` / `setConfiguration()` invalidate the handle** instead
  of reset-and-continue — a uniform, cross-platform deterministic
  teardown (distinct exception types distinguish it from real
  disconnects; you still must `close()`).
- **Platform subclasses** (`UsbLinuxDevice`, `UsbWindowsDevice`,
  `UsbMacosDevice`, …) instead of platform-extension traits — the
  first place platform type names appear in the public API. Null
  means "unavailable", never a fabricated empty string.
- **Precise alt-setting error mapping** (Windows/Linux) where nusb
  folds everything into a generic error — "device rejected this alt"
  and "no response / timeout" are actionable distinctions.
- **Sink backpressure by internal queueing** — Dart's `void add`
  cannot block like nusb's write-side backpressure; the cap knob is
  `setNumTransfers`, exceeding it queues in memory (pace yourself).
- **Disconnect-time submission freeze on Windows** — in the window
  between disconnect delivery and close, new bulk submissions are
  settled with a Disconnected completion instead of being accepted
  into a hang; nusb (and libusb) hang there.
- **`speed` is a construction-time snapshot** (not a per-call
  ioctl), same on both the enumeration and `openFromFd` paths.

## License

BSD-3-Clause. See [LICENSE](LICENSE).
