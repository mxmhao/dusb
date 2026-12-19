/// Windows driver detection and [UsbIncompatibleDriverException]
/// construction: four branches sharing one type, distinguished by hints;
/// messages follow a diagnosis + destructive-action warning + fix-pointer
/// shape. Pure logic with no FFI — runs in tests on all platforms.
library;

import '../../exceptions.dart';

/// Fixed destructive-action warning sentence (branches 1–3).
const String driverRebindWarning =
    "Rebinding the driver to WinUSB will disable the device's current "
    'function (e.g. keyboard input, disk access).';

/// Fixed fix-pointer sentence (no hard-coded URL).
const String driverFixPointer =
    'Fix options: see the "windows-drivers" section of the dusb documentation.';

/// Branch 1: device driver is neither WinUSB nor usbccgp (class or vendor driver).
UsbIncompatibleDriverException deviceDriverIncompatible(String driverName) =>
    UsbIncompatibleDriverException(
      'device driver is "$driverName", not WinUSB or usbccgp. '
      '$driverRebindWarning $driverFixPointer',
      driverName: driverName,
      hints: const [
        UsbDriverRemediation.useZadig,
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useWcidFirmware,
      ],
    );

/// Branch 2: driver-name query failed ([osErrorCode] = the failing
/// CONFIGRET, optional). Hint order is reversed vs branches 1/3 — the
/// failure may be transient, so destructive actions must not lead.
UsbIncompatibleDriverException driverQueryFailed({int? osErrorCode}) =>
    UsbIncompatibleDriverException(
      'could not determine the driver for this device '
      '(detection query failed; retry before any repair action). '
      '$driverFixPointer',
      osErrorCode: osErrorCode,
      hints: const [
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useZadig,
      ],
    );

/// Branch 3: the target child interface of a usbccgp composite device has a non-WinUSB driver.
UsbIncompatibleDriverException interfaceDriverIncompatible(String driverName) =>
    UsbIncompatibleDriverException(
      'interface driver is "$driverName", not WinUSB. '
      '$driverRebindWarning $driverFixPointer',
      driverName: driverName,
      hints: const [
        UsbDriverRemediation.useZadig,
        UsbDriverRemediation.useVendorInf,
        UsbDriverRemediation.useWcidFirmware,
      ],
    );

/// Branch 4: driver is WinUSB but the `DeviceInterfaceGUIDs` registry
/// value is missing (same fix: reinstall with a GUID-declaring INF).
UsbIncompatibleDriverException winUsbMissingInterfaceGuid() =>
    UsbIncompatibleDriverException(
      'WinUSB is installed for this interface but its DeviceInterfaceGUIDs '
      'registry value is missing. '
      'Reinstalling with an INF that declares a device interface GUID '
      '(a Zadig-generated INF includes it) fixes this. '
      '$driverFixPointer',
      driverName: 'WinUSB',
      hints: const [UsbDriverRemediation.fixInterfaceGuid],
    );

/// Service-name comparison (registry-verbatim, case-insensitive).
bool isWinUsbService(String service) => service.toLowerCase() == 'winusb';

/// usbccgp (USB generic parent) — the legal composite parent form.
bool isCompositeParentService(String service) =>
    service.toLowerCase() == 'usbccgp';
