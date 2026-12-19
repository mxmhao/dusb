/// The dusb exception hierarchy — two layers with non-leaking
/// delivery channels: device/handle level (enumeration, open, claim,
/// configuration, control transfers, handle-side string reads) and
/// transfer level (the [UsbTransferException] subfamily — one failed
/// bulk/interrupt transfer; `catch (UsbTransferException)` catches
/// exactly these). A control transfer's failure spans both families —
/// its complete catch surface is the [UsbControlException] marker
/// interface.
///
/// Design: exceptions rather than Results (Dart convention); types
/// are enumerable but with fallbacks ([UsbOtherException] /
/// [UsbUnknownTransferException] carry the raw OS code — future
/// versions may remap new situations into new named exceptions, so
/// keep a fallback branch).
library;

import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Common base of all dusb exceptions.
///
/// [osErrorCode] is the raw OS error code — Linux errno, Windows
/// WIN32 error, or macOS IOReturn. Cross-platform code should rely
/// on exception types, never on concrete code values.
abstract base class UsbException implements Exception {
  const UsbException(this.message, {this.osErrorCode});

  /// Human-readable error description.
  final String message;

  /// Raw OS error code; null when no underlying error corresponds.
  final int? osErrorCode;

  @override
  String toString() {
    final code = osErrorCode;
    return code == null
        ? '$runtimeType: $message'
        : '$runtimeType: $message (os error '
              '${formatOsErrorCode(code, Platform.operatingSystem)})';
  }
}

/// Renders the [UsbException.osErrorCode] value for display:
/// decimal on Linux (errno convention, signed values printed as-is,
/// including negative URB-completion errnos like `-108`) and Windows
/// (Win32 convention, e.g. `os error 31`); unsigned 32-bit hex padded
/// to eight digits on macOS (`os error 0xe000404f` — the IOReturn
/// shape used by IOKit headers). The "os error " prefix is assembled
/// by [UsbException.toString]; this function produces only the code
/// segment. Android reuses the Linux usbfs backend and its decimal
/// form. Purely a test-surface extraction (Platform is not
/// injectable).
@visibleForTesting
String formatOsErrorCode(int code, String os) {
  if (os == 'macos') {
    // IOReturn arrives as a signed 32-bit value; display as unsigned
    // 32-bit hex.
    return '0x${(code & 0xffffffff).toRadixString(16).padLeft(8, '0')}';
  }
  return '$code';
}

/// Marker interface: the **complete catch surface** for
/// control-transfer failures (`controlTransferIn`/`Out` on both
/// [UsbDeviceHandle] and [UsbInterface]). Ten types attach — device
/// level: [UsbDisconnectedException], [UsbControlTimeoutException],
/// [UsbIncompatibleDriverException], [UsbUnsupportedException],
/// [UsbHandleInvalidatedException], [UsbUnknownException]; transfer
/// level: the Cancelled / Invalidated teardowns; control-path
/// subtypes [UsbControlStallException] / [UsbControlFaultException]
/// (endpoint STALL / Fault surface as their parents, **not** caught
/// here). Fallback: `catch (UsbException)`. Overcatch: endpoint
/// teardown in mixing code (rare, cheap); Windows setAltSetting
/// timeout/cancel failures (deliberate precise typing).
abstract interface class UsbControlException implements Exception {}

/// ---------- Device / handle level ----------

/// The target device is gone (unplugged or removed by the system).
final class UsbDisconnectedException extends UsbException
    implements UsbControlException {
  const UsbDisconnectedException(super.message, {super.osErrorCode});
}

/// A device-level operation on a handle whose IO was invalidated by
/// `reset()` / `setConfiguration()` ends with this type. Same
/// mechanism as [UsbDisconnectedException] but a **distinct cause**:
/// the device is usually still present (or the caller induced the
/// re-enumeration) — recover by re-`listDevices()` + `open()`, not by
/// waiting for a reconnect. Scope covers only the handle and objects
/// derived from it; enumeration snapshots are unaffected.
final class UsbHandleInvalidatedException extends UsbException
    implements UsbControlException {
  const UsbHandleInvalidatedException(super.message, {super.osErrorCode});
}

/// A resource is busy: the interface is claimed by another process
/// (or this one), double claim, and the like.
final class UsbBusyException extends UsbException {
  const UsbBusyException(super.message, {super.osErrorCode});
}

/// Insufficient permissions. Typically: an unprivileged Linux user
/// without `/dev/bus/usb` write access (udev rules needed).
final class UsbPermissionDeniedException extends UsbException {
  const UsbPermissionDeniedException(super.message, {super.osErrorCode});
}

/// Target not found: device/interface/endpoint absent, or the
/// enumeration snapshot went stale.
final class UsbNotFoundException extends UsbException {
  const UsbNotFoundException(super.message, {super.osErrorCode});
}

/// The current platform does not support this operation. Typically:
/// [UsbDeviceHandle.setConfiguration] / [UsbDeviceHandle.reset] on
/// Windows.
///
/// Note: a wrong or incompletely installed Windows driver surfaces
/// as [UsbIncompatibleDriverException], which is a direct
/// [UsbException] subclass and **not** a subtype of this one (a
/// repairable configuration problem is not structural absence) —
/// catching this type will not catch it.
final class UsbUnsupportedException extends UsbException
    implements UsbControlException {
  const UsbUnsupportedException(super.message, {super.osErrorCode});
}

/// Driver-repair path hints (Windows).
enum UsbDriverRemediation {
  /// Off-the-shelf device: rebind WinUSB with Zadig (which generates
  /// and installs an INF containing `DeviceInterfaceGUIDs`). Rebinding
  /// disables the device's original function.
  useZadig,

  /// Fleet/enterprise deployment: distribute a signed INF with the
  /// device, `pnputil /add-driver … /install`.
  useVendorInf,

  /// Device author: implement WCID in firmware (MS OS descriptors
  /// declaring `USB\MS_COMP_WINUSB`) — automatic Winusb.inf load on
  /// Windows 8+, no installer.
  useWcidFirmware,

  /// The driver already is WinUSB but the installation is incomplete
  /// (missing the `DeviceInterfaceGUIDs` registry value): reinstall
  /// with an INF that writes the interface GUID (Zadig's generated
  /// INF does).
  fixInterfaceGuid,
}

/// Windows: the device/interface function driver is not WinUSB (or
/// WinUSB is installed incompletely), so the interface cannot be
/// claimed. A direct [UsbException] subclass — `catch
/// (UsbUnsupportedException)` does **not** catch it; use `catch
/// (UsbException)` as the cross-platform fallback, or two explicit
/// catches when distinguishing. Four trigger situations share this
/// type, distinguished by [hints]: a class/vendor driver; a failed
/// driver-name query ([driverName] null); a usbccgp child interface
/// whose driver is not WinUSB; WinUSB missing
/// `DeviceInterfaceGUIDs`. Program on [driverName] / [hints] only —
/// never parse the message.
final class UsbIncompatibleDriverException extends UsbException
    implements UsbControlException {
  const UsbIncompatibleDriverException(
    super.message, {
    super.osErrorCode,
    this.driverName,
    this.hints = const [],
  });

  /// The currently bound function-driver name (verbatim from the
  /// registry: typically `WinUSB` / `usbccgp` / `HidUsb` /
  /// `USBSTOR`; compare case-insensitively); null = query failed.
  final String? driverName;

  /// Candidate repair paths in recommended order (values in
  /// [UsbDriverRemediation]).
  ///
  /// Callers **must not** mutate the returned list (the default is
  /// `const []`; constructors should pass compile-time constants or
  /// otherwise immutable lists — exception instances are shared
  /// fact carriers across call surfaces).
  final List<UsbDriverRemediation> hints;
}

/// Control-transfer timeout (a device-level operation; no partial
/// data semantics — the convenience-layer transfer timeout is
/// [UsbTimeoutException]).
final class UsbControlTimeoutException extends UsbException
    implements UsbControlException {
  const UsbControlTimeoutException(super.message, {super.osErrorCode});
}

/// A device-level failure not in a known category (fallback). Its
/// [UsbException.osErrorCode] situation may be remapped into a new
/// exception type in the future — always keep a fallback branch.
/// Carries no `partialData` / `actualLength` (device-level
/// operations have no partial-data semantics). The transfer-side
/// counterparts are [UsbOtherException] /
/// [UsbUnknownTransferException].
final class UsbUnknownException extends UsbException
    implements UsbControlException {
  const UsbUnknownException(super.message, {super.osErrorCode});
}

/// A **malformed descriptor** in a handle-side string read:
/// [UsbDeviceHandle.getStringDescriptor] /
/// [UsbDeviceHandle.getStringDescriptorSupportedLanguages] retrieved
/// data successfully but failed to parse it locally (type not 3,
/// truncation, similar device-side garbage). A direct [UsbException]
/// subclass, deliberately **not** attached to [UsbControlException]
/// (the retrieval succeeded — not a control-transfer failure);
/// `osErrorCode` always null. The query family and open chain keep
/// malformed responses as [UsbUnknownException] — the split is
/// deliberate: this type means "the device returns garbage" (fix the
/// device / firmware), Unknown means "an unrecognized OS failure"
/// (investigate the system).
final class UsbInvalidDescriptorException extends UsbException {
  const UsbInvalidDescriptorException(super.message);
}

/// ---------- Transfer level ----------

/// Base of a failed transfer — chiefly bulk/interrupt endpoint
/// transfers; the Cancelled / Invalidated teardown of control
/// transfers belongs here by **mechanism** (no partialData
/// semantics).
///
/// A failed transfer **may still carry partial data**: bytes may
/// have completed by the moment of cancellation / disconnect /
/// STALL. Resume paths should read [partialData] to decide where to
/// resend from.
abstract base class UsbTransferException extends UsbException {
  const UsbTransferException(
    super.message, {
    super.osErrorCode,
    this.actualLength = 0,
    this.partialData,
  });

  /// Bytes successfully transferred before the failure.
  final int actualLength;

  /// Partial data already received at failure (non-null when the IN
  /// direction makes it meaningful).
  ///
  /// **Always an owned copy**: even when the transfer used the lease
  /// channel, this data is copied out — exception objects may outlive
  /// the buffer and must not alias pool memory.
  final Uint8List? partialData;
}

/// Convenience-layer transfer timeout (a `read` / `write` with
/// `timeout` expiring; the underlying transfer has already been
/// individually cancelled).
///
/// [partialData] / [actualLength] follow
/// [UsbTransferCancelledException]: data received before expiry is
/// delivered (always an owned copy — for non-idempotent streaming
/// reads, discarding pre-timeout bytes loses position; carrying them
/// obliges nothing, discarding is what's irreversible). Control
/// timeouts are device-level: [UsbControlTimeoutException].
final class UsbTimeoutException extends UsbTransferException {
  const UsbTimeoutException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// A transfer error not in a known category. Its
/// [UsbException.osErrorCode] situation may be remapped into a new
/// exception type in the future — always keep a fallback branch.
///
/// Typical appearance: the submission syscall itself failed (e.g.
/// ENOMEM) — the transfer never went out, `partialData` is always
/// null and `actualLength` always 0. The device-level unknown
/// fallback is [UsbUnknownException].
final class UsbOtherException extends UsbTransferException {
  const UsbOtherException(super.message, {super.osErrorCode});
}

/// The transfer was cancelled by `cancelAll()`. Cancellation is not
/// immediate: this is the final state, delivered after the transfer
/// truly settled (possibly with partial data).
final class UsbTransferCancelledException extends UsbTransferException
    implements UsbControlException {
  const UsbTransferCancelledException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// Endpoint STALL: the device refused this transfer. Retry after
/// `clearHalt()`.
///
/// When the Windows completion code `ERROR_GEN_FAILURE` (31) cannot
/// distinguish STALL from a link error, the subclass
/// [UsbAmbiguousStallException] appears instead — the
/// `catch (UsbStallException)` surface is unchanged; catch the
/// subclass for precise handling.
final class UsbStallException extends UsbTransferException {
  const UsbStallException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// Control-path STALL subtype: extends [UsbStallException] (existing
/// `catch (UsbStallException)` surfaces unchanged) and implements
/// [UsbControlException] — the complete catch surface for
/// control-transfer failures covers STALL.
///
/// Appears only on the control path (macOS `kIOUSBPipeStalled`,
/// Windows `ERROR_GEN_FAILURE` — ep0 STALL being that code's main
/// cause, Linux `-EPIPE`); descriptor/config query conveniences
/// routed through the control map inherit it. Endpoint STALL always
/// surfaces as the parent type.
final class UsbControlStallException extends UsbStallException
    implements UsbControlException {
  const UsbControlStallException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// Probably a STALL but a link-level fault cannot be ruled out —
/// appears only when the Windows completion code is
/// `ERROR_GEN_FAILURE` (31), under which device STALL and link
/// errors (e.g. the device not answering IN tokens) complete with
/// the same code; macOS / Linux codes are injective and always use
/// the parent class.
///
/// Handling is the opposite of the parent: repeated Stall with this
/// type and no improvement from `clearHalt()` suggests a link error
/// — treat it as a Fault (check cables / signal quality) instead of
/// retrying forever.
final class UsbAmbiguousStallException extends UsbStallException {
  const UsbAmbiguousStallException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// The device detached while the transfer was in flight.
final class UsbTransferDisconnectedException extends UsbTransferException {
  const UsbTransferDisconnectedException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// An in-flight transfer settled because the handle's IO was
/// invalidated: from the moment `reset()` / `setConfiguration()`
/// takes effect, in-flight transfers and new submits end with this
/// type (streams / sinks tear down the same way).
///
/// Same mechanism as [UsbTransferDisconnectedException] but a
/// **distinct cause**: disconnect = device unreachable (waiting for
/// reconnection applies); this type = caller-induced invalidation —
/// recover by re-`listDevices()` + `open()` and **do not wait for a
/// Connected event** on its account (reset produces no event pair;
/// macOS setConfiguration does produce an alternation pair).
final class UsbTransferInvalidatedException extends UsbTransferException
    implements UsbControlException {
  const UsbTransferInvalidatedException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// A bus-level fault (CRC / babble / data timeout and other link
/// errors). The control-transfer path surfaces the subtype
/// [UsbControlFaultException].
final class UsbFaultException extends UsbTransferException {
  const UsbFaultException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// Control-path bus-fault subtype: extends [UsbFaultException]
/// (existing `catch (UsbFaultException)` surfaces unchanged) and
/// implements [UsbControlException].
///
/// Appears only on the control path (macOS Overrun / NotResponding;
/// Linux link errnos etime / eproto / eilseq / eoverflow / ecomm).
/// The Windows control map has **no Fault row** — `ERROR_GEN_FAILURE`
/// takes Stall semantics and link errors merge into it (a known
/// limitation). Endpoint faults always surface as the parent type.
final class UsbControlFaultException extends UsbFaultException
    implements UsbControlException {
  const UsbControlFaultException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// The transfer submission was refused (a simulated completion): no
/// error at submission time — the transfer ends with this exception
/// instead. An **argument-error** type (typically: an IN submission
/// length that is not a multiple of maxPacketSize; zero-length
/// transfers, buffer misuse and explicit-`length` misuse land here
/// too) — a caller bug; **retrying is pointless**.
///
/// Deliberately distinct from [UsbEndpointExclusiveException]
/// (opposite remedies demand distinct types); program on the type,
/// never on the message.
final class UsbInvalidTransferException extends UsbTransferException {
  const UsbInvalidTransferException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// Interrupt-endpoint exclusivity refusal (a simulated completion;
/// **macOS interrupt endpoints only** — that endpoint type has no
/// per-transfer timeout carrier, so a timed convenience call demands
/// the endpoint free of active pipelines and in-flight transfers;
/// bulk endpoints carry per-transfer timeouts and coexist without
/// refusals). A violation in either direction settles with this type
/// from the completion side — a **timing conflict, not an argument
/// error: retrying after the blocking convenience call settles
/// succeeds** (opposite remedy to [UsbInvalidTransferException],
/// hence the distinct type). Program on the type, never the message.
final class UsbEndpointExclusiveException extends UsbTransferException {
  const UsbEndpointExclusiveException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}

/// An unrecognized transfer completion state.
/// [UsbException.osErrorCode] holds the raw platform status; future
/// versions may remap it into a named exception.
final class UsbUnknownTransferException extends UsbTransferException {
  const UsbUnknownTransferException(
    super.message, {
    super.osErrorCode,
    super.actualLength,
    super.partialData,
  });
}
