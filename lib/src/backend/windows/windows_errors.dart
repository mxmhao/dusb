/// Win32 completion codes → public exception mapping (control paths) and
/// transfer-family category mapping. See [mapWinTransferCompletionError]
/// and [mapWinSubmitError] for the completion-side tables.
library;

import '../../backend.dart' show BackendTransferError;
import '../../exceptions.dart';
import 'win32_c.dart';

/// Win32 code mapping for control paths. STALL and cancellation finish
/// as transfer-family types; timeout / disconnect / unknown map to the
/// device-level family.
UsbException mapWinControlError(int err, String what) {
  switch (err) {
    case errorGenFailure:
      // ep0 STALL is the dominant meaning of this code on control paths;
      // surfaced as the control-specific subtype. The ambiguous-stall
      // subtype for this non-injective code belongs to the transfer
      // completion side only.
      return UsbControlStallException(
        'dusb: $what rejected by the device with STALL (request unsupported, or missing index)',
        osErrorCode: err,
      );
    case errorSemTimeout:
    case errorTimeout:
      return UsbControlTimeoutException(
        'dusb: $what control transfer timed out',
        osErrorCode: err,
      );
    case errorFileNotFound:
    case errorDeviceNotConnected:
    case errorNoSuchDevice:
      return UsbDisconnectedException(
        'dusb: device disconnected during $what',
        osErrorCode: err,
      );
    case errorOperationAborted:
    case errorRequestAborted:
      return UsbTransferCancelledException(
        'dusb: $what cancelled',
        osErrorCode: err,
      );
    default:
      return UsbUnknownException(
        'dusb: $what failed (Win32 code $err)',
        osErrorCode: err,
      );
  }
}

/// Control-transfer **completion-side** classification: completion code ×
/// user-space timeout flag → exception. A user-space timer cancels with
/// the same code 995 as close/release cancellations, so [timedOut] is the
/// discriminator; timeout exceptions carry no osErrorCode (there is no
/// kernel timeout code to carry).
UsbException mapWinControlCompletion(
  int result, {
  required bool timedOut,
  required String what,
}) {
  if (timedOut &&
      (result == errorOperationAborted || result == errorRequestAborted)) {
    return UsbControlTimeoutException('dusb: $what control transfer timed out');
  }
  return mapWinControlError(result, what);
}

/// Win32 code mapping for the alt-setting family: ERROR_NOT_FOUND →
/// NotFound, ERROR_BAD_COMMAND → Disconnected (nusb parity); the rest
/// classify precisely instead of collapsing into a generic error.
///
/// GEN_FAILURE is constructed here as the parent type rather than
/// delegating to [mapWinControlError], whose GEN_FAILURE row would leak a
/// control-specific subtype into setAltSetting failures (setAltSetting is
/// outside the `UsbControlException` marker interface). SEM_TIMEOUT /
/// ABORTED still flow through the delegation below, so alt-setting
/// timeouts/cancellations surface as ControlTimeout / Cancelled.
UsbException mapWinAltSettingError(int err, String what) => switch (err) {
  errorNotFound => UsbNotFoundException(
    'dusb: $what — alt setting nonexistent',
    osErrorCode: err,
  ),
  errorBadCommand => UsbDisconnectedException(
    'dusb: device disconnected during $what',
    osErrorCode: err,
  ),
  errorGenFailure => UsbStallException(
    'dusb: $what rejected by the device with STALL (request unsupported, or missing index)',
    osErrorCode: err,
  ),
  _ => mapWinControlError(err, what),
};

/// Transfer-family **completion-side** table: Win32 completion code →
/// backend category. Exception assembly belongs to the library core (the
/// backend reports only category and length). ERROR_GEN_FAILURE takes the
/// ambiguousStall subtype meaning here (the core assembles
/// `UsbAmbiguousStallException`); codes outside the table → unknown with
/// [BackendTransferFailed.platformCode]. Convenience-layer timeouts do
/// not pass through this table: the post-CancelIoEx
/// ERROR_OPERATION_ABORTED reports cancelled and the core's timerFired
/// flag reclassifies it as a timeout.
BackendTransferError mapWinTransferCompletionError(int err) => switch (err) {
  // STALL and link errors share this code (non-injective) — always the
  // subtype, so catching the parent type behaves the same.
  errorGenFailure => BackendTransferError.ambiguousStall,
  errorFileNotFound ||
  errorDeviceNotConnected ||
  errorNoSuchDevice => BackendTransferError.disconnected,
  errorOperationAborted ||
  errorRequestAborted => BackendTransferError.cancelled,
  _ => BackendTransferError.unknown,
};

/// Transfer-family **submit-side** failure classification — same code
/// table as the completion side, different fallback: disconnect codes →
/// disconnected, genuine unknowns (ENOMEM etc.) → other (the transfer was
/// never sent, so the core takes no FIFO slot).
BackendTransferError mapWinSubmitError(int err) => switch (err) {
  // Wider disconnect set than the completion side: ERROR_BAD_COMMAND is a
  // submit-side disconnect (unknown in the completion table).
  errorBadCommand ||
  errorFileNotFound ||
  errorDeviceNotConnected ||
  errorNoSuchDevice => BackendTransferError.disconnected,
  _ => BackendTransferError.other,
};
