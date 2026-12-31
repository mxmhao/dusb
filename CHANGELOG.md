# Changelog

## 0.1.1

- Fixed Windows transfers getting stuck forever when a device is
  unplugged while submissions are still being accepted: pending
  IRPs now settle through timeout-grace synthesis (endpoint and
  control transfers).
- Fixed the Linux hotplug pump wedging after the first uevent while
  a watcher is attached: the netlink socket is now non-blocking
  (`SOCK_NONBLOCK`) with bounded draining.
- Documented the watcher-less disconnect contract across the API
  surface.

## 0.1.0

Initial release.

- Pure-Dart FFI USB host library: talks straight to macOS IOKit,
  Windows WinUSB and Linux usbfs — no libusb, no bundled native
  artifacts, no native build step.
- Object chain `UsbDevice` → `open()` → `UsbDeviceHandle` →
  `claimInterface()` → `UsbInterface` → `endpoint()`; no context or
  init calls.
- Three transfer layers on every bulk/interrupt endpoint: one-shot
  `read`/`write` with per-transfer timeouts, Future-per-transfer
  `submit` with FIFO completion, pipelined `stream`/`sink` with
  runtime depth control (`setNumTransfers`).
- Two data channels: owned `Uint8List` by default (exactly one
  copy) and explicit zero-copy `UsbBuffer` leases backed by a
  handle-level pool (DMA-direct on all three desktop platforms via
  usbfs mmap on Linux).
- Device monitoring: single-subscription hotplug `Stream` with
  per-id attach/detach normalization, plus an optional
  merged-baseline mode (`includeExisting`).
- Structured device selection (`requestDevice`,
  `UsbDeviceSelector` with VID/PID/serial and class-triple
  matching), bus enumeration with platform subclasses, and
  full descriptor-tree parsing with strict validation (plus a
  lenient raw-descriptor blob walker for BOS/vendor descriptors).
- Typed exception hierarchy: complete catch surfaces for control
  transfers (`UsbControlException`) and endpoint transfers
  (`UsbTransferException`); partial data preserved on failed,
  timed-out and cancelled transfers; OS error codes attached.
- Android support as a `fromFd` subset
  (`UsbDeviceHandle.openFromFd`), for app-layer-managed device
  discovery and permissions; the same seam serves Linux desktop
  sandboxes.
- Windows driver guidance: `UsbIncompatibleDriverException` carries
  the detected driver name and structured repair hints (Zadig /
  vendor INF / WCID firmware / interface-GUID fix).
- `dusb` CLI companion (lsusb-style listing, hotplug watching and
  raw control transfers) with stable output.
