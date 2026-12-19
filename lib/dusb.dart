/// dusb — a pure-Dart FFI USB host library.
///
/// Talks straight to the operating system's USB stack (macOS IOKit /
/// Windows WinUSB / Linux usbfs) with no libusb and no bundled native
/// artifacts. API follows Dart conventions; inspired by Rust's nusb.
///
/// Core semantics (details live on the members they govern):
/// - Every transfer outcome — success, error, timeout, cancellation,
///   disconnect — is delivered through that transfer's `Future`;
///   submission never throws transfer errors synchronously.
/// - Two data channels: owned `Uint8List` copies by default, or
///   explicit `UsbBuffer` leases for zero-copy hot paths.
/// - Cancellation has a single granularity (`cancelAll`); timeout
///   vs cancellation — first fired decides the type.
/// - Monitoring: watch-then-list baseline; same-id events alternate.
library;

import 'src/bus.dart';
import 'src/device.dart';
import 'src/enumeration.dart';
import 'src/hotplug.dart';
import 'src/hotplug_core.dart' show watchDevicesImpl;
import 'src/selector.dart';

export 'src/bus.dart';
export 'src/descriptors.dart';
export 'src/device.dart';
export 'src/endpoint.dart';
// formatOsErrorCode is a test-only seam (Platform is not injectable); it is
// deliberately kept out of the public export surface.
export 'src/exceptions.dart' hide formatOsErrorCode;
export 'src/hotplug.dart';
export 'src/interface.dart';
export 'src/enumeration.dart'
    show UsbLinuxDevice, UsbWindowsDevice, UsbMacosDevice;
export 'src/selector.dart';
export 'src/stream_sink.dart' show UsbStream, UsbStreamSink;
export 'src/transfer.dart';

/// Lists all currently connected USB devices (external hubs included).
///
/// - No context/init concept: platform event machinery starts lazily on
///   first use.
/// - The result is a snapshot; device changes during the call are not
///   reflected. For continuous updates use [watchDevices].
/// - The device set is cross-platform consistent: external hubs included,
///   root hubs excluded on all platforms.
/// - Throws [UsbPermissionDeniedException] when the process lacks access
///   (e.g. no `/dev/bus/usb` permissions on Linux).
/// - Not supported on Android (`UnsupportedError`); device discovery
///   belongs to the app layer there — see [UsbDeviceHandle.openFromFd].
Future<List<UsbDevice>> listDevices() => listDevicesImpl();

/// Opens the first device matching any of [selectors].
///
/// - Multiple selectors combine with OR; non-null fields within a single
///   [UsbDeviceSelector] combine with AND.
/// - Returns `null` when nothing matches ("absent" is not an error).
/// - Match semantics follow [UsbDevice.matches]: synchronous, never
///   throws, and issues no control transfers.
/// - "First" follows the platform enumeration order (same as
///   [listDevices]); no topological stability is promised — use a
///   narrower selector when determinism matters.
/// - Not supported on Android (`UnsupportedError`).
Future<UsbDevice?> requestDevice(List<UsbDeviceSelector> selectors) =>
    requestDeviceImpl(selectors);

/// Lists the USB buses of the system.
///
/// - Order is not guaranteed (platform enumeration order); `busId` shapes
///   are platform-specific and not meant to be parsed. A bus whose id is
///   unavailable reports `null` rather than a fake value.
/// - Platform-specific fields live on the subclasses
///   [UsbLinuxBusInfo], [UsbWindowsBusInfo], [UsbMacosBusInfo].
/// - On Linux, [UsbLinuxBusInfo.rootHub] is the only public view of root
///   hub devices ([listDevices] excludes them).
/// - Not supported on Android (`UnsupportedError`).
Future<List<UsbBusInfo>> listBuses() => listBusesImpl();

/// Subscribes to device attach/detach events.
///
/// Semantics are documented on [UsbHotplugEvent]; this is a forwarding
/// facade over [watchDevices]. Not supported on Android (the stream
/// errors with `UnsupportedError`) — disconnect detection on `openFromFd`
/// handles does not rely on hotplug.
Stream<UsbHotplugEvent> watchDevices({bool includeExisting = false}) =>
    watchDevicesImpl(includeExisting: includeExisting);
