/// Bus information and `listBuses` platform views.
library;

import 'device.dart';

/// USB host controller type (plus an `unknown` fallback that absorbs
/// unrecognized names).
enum UsbControllerType { uhci, ohci, ehci, xhci, vhci, unknown }

/// Static view of one USB bus (the root hub of one host controller):
/// four cross-platform base fields, with platform handle surfaces on
/// the subclasses [UsbLinuxBusInfo] / [UsbWindowsBusInfo] /
/// [UsbMacosBusInfo].
///
/// - [busId]: platform-native bus identifier; `null` when unavailable
///   (never fabricated). Shapes differ per platform — display and
///   diagnostics only, not for parsing. No numeric `busNumber`
///   cross-platform (Linux exposes one via [UsbLinuxBusInfo.busnum]).
/// - [controllerType]: `unknown` when undeterminable.
/// - [driver]: controller-bound driver name, when available.
/// - [systemName]: system-side name, when available.
abstract class UsbBusInfo {
  const UsbBusInfo({
    required this.busId,
    required this.controllerType,
    this.driver,
    this.systemName,
  });

  /// Platform-native bus identifier (`null` when unavailable).
  final String? busId;

  /// Controller type (`unknown` when undeterminable).
  final UsbControllerType controllerType;

  /// Controller-bound driver name (`null` when unavailable).
  final String? driver;

  /// System-side name (`null` when unavailable).
  final String? systemName;
}

/// Linux bus view (element type of `listBuses()` on Linux).
final class UsbLinuxBusInfo extends UsbBusInfo {
  const UsbLinuxBusInfo({
    required super.busId,
    required super.controllerType,
    super.driver,
    super.systemName,
    required this.sysfsPath,
    required this.busnum,
    required this.rootHub,
  });

  /// sysfs path of the controller's root hub (canonicalized real path).
  final String sysfsPath;

  /// Numeric bus number (sysfs `busnum`, 1–255 — real on Linux).
  final int busnum;

  /// Device view of the root hub. [listDevices] excludes root hubs, so
  /// this field is the only public window onto them; the view behaves
  /// like any device and can be `open()`ed (subject to the same node
  /// permissions as ordinary devices).
  final UsbDevice rootHub;
}

/// Windows bus view (element type of `listBuses()` on Windows).
final class UsbWindowsBusInfo extends UsbBusInfo {
  const UsbWindowsBusInfo({
    required super.busId,
    required super.controllerType,
    super.driver,
    super.systemName,
    required this.instanceId,
    required this.parentInstanceId,
    required this.locationPaths,
    required this.devinst,
  });

  /// Root hub device instance id (`USB\ROOT_HUB(...)` form).
  final String instanceId;

  /// Controller (parent device) instance id.
  final String parentInstanceId;

  /// Raw `DEVPKEY_Device_LocationPaths` values of the root hub.
  final List<String> locationPaths;

  /// Root hub DevInst handle (cfgmgr32 device-tree positioning). A
  /// runtime handle: not guaranteed to stay valid across sessions.
  final int devinst;
}

/// macOS bus view (element type of `listBuses()` on macOS).
final class UsbMacosBusInfo extends UsbBusInfo {
  const UsbMacosBusInfo({
    required super.busId,
    required super.controllerType,
    super.driver,
    super.systemName,
    required this.locationId,
    required this.registryEntryId,
    required this.className,
    required this.providerClassName,
    this.name,
  });

  /// Controller IOKit locationID (`busId` is its top two hex digits).
  final int locationId;

  /// Controller registry entry ID (monotonic within a boot; stable
  /// across replug sessions).
  final int registryEntryId;

  /// Controller IOClass (SoC-specific subclasses on Apple Silicon, e.g.
  /// `AppleT8132USBXHCI` — don't hardcode Intel shapes in snapshots).
  final String className;

  /// Controller IOProviderClass (e.g. `AppleARMIODevice`).
  final String providerClassName;

  /// Instance-level nub name from the parent chain's `name` property
  /// (e.g. `usb-drd0`; same source as `systemName`, `null` when absent).
  final String? name;
}
