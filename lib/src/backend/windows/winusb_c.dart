/// FFI bindings for the Windows backend — winusb.dll.
///
/// Top-level lazy evaluation as in [win32_c]: importing this file on
/// non-Windows platforms triggers no system calls. WINUSB_INTERFACE_HANDLE
/// is a PVOID → `IntPtr`; WINUSB_SETUP_PACKET is [WinUsbSetupPacket]
/// passed **by value** (see that class's comment).
library;

import 'dart:ffi';

final DynamicLibrary _winusb = DynamicLibrary.open('winusb.dll');

/// WinUsb_Initialize(HANDLE, PWINUSB_INTERFACE_HANDLE) — file handle →
/// WinUSB handle of the **first interface in the group** (further
/// interfaces derive via [winUsbGetAssociatedInterface]).
final int Function(int, Pointer<IntPtr>) winUsbInitialize = _winusb
    .lookup<NativeFunction<Int32 Function(IntPtr, Pointer<IntPtr>)>>(
      'WinUsb_Initialize',
    )
    .asFunction();

/// WinUsb_Free(WINUSB_INTERFACE_HANDLE) — interface handle release.
final int Function(int) winUsbFree = _winusb
    .lookup<NativeFunction<Int32 Function(IntPtr)>>('WinUsb_Free')
    .asFunction();

/// WinUsb_GetAssociatedInterface(handle, associatedIndex, out) — group
/// first handle → associated interface handle. associatedIndex =
/// interface number − first interface number − 1 (association indices
/// count from 1); ERROR_NO_MORE_ITEMS = no such interface.
final int Function(int, int, Pointer<IntPtr>) winUsbGetAssociatedInterface =
    _winusb
        .lookup<NativeFunction<Int32 Function(IntPtr, Uint8, Pointer<IntPtr>)>>(
          'WinUsb_GetAssociatedInterface',
        )
        .asFunction();

/// WINUSB_SETUP_PACKET — the 8-byte control setup packet, passed **by
/// value** in a register (winusb.h `#pragma pack(1)`, offsets 0/1/2/4/6
/// with no padding). The DLL consumes the raw register bytes without
/// dereferencing — passing a pointer would send a heap address as the
/// setup packet.
final class WinUsbSetupPacket extends Struct {
  @Uint8()
  external int requestType;
  @Uint8()
  external int request;
  @Uint16()
  external int value;
  @Uint16()
  external int index;
  @Uint16()
  external int length;
}

/// WinUsb_ControlTransfer(handle, setup, buf, len, transferred*,
/// LPOVERLAPPED) — setup is [WinUsbSetupPacket] by value.
///
/// lpOverlapped is always non-null: completion arrives on the group TP_IO
/// chain (same family as Read/WritePipe) and the transferred out-param is
/// meaningless in that mode (actual bytes come from the completion
/// callback). Timeouts are user-space Dart timers + per-transfer
/// CancelIoEx; kernel-side PIPE_TRANSFER_TIMEOUT stays 0 so concurrent
/// transfers cannot overwrite each other's timeout.
final int Function(
  int,
  WinUsbSetupPacket,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  Pointer<Void>,
)
winUsbControlTransfer = _winusb
    .lookup<
      NativeFunction<
        Int32 Function(
          IntPtr,
          WinUsbSetupPacket,
          Pointer<Uint8>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Void>,
        )
      >
    >('WinUsb_ControlTransfer')
    .asFunction();

/// WinUsb_SetPipePolicy(handle, pipeId, policyType, valueLength, value).
final int Function(int, int, int, int, Pointer<Void>) winUsbSetPipePolicy =
    _winusb
        .lookup<
          NativeFunction<
            Int32 Function(IntPtr, Uint8, Uint32, Uint32, Pointer<Void>)
          >
        >('WinUsb_SetPipePolicy')
        .asFunction();

/// WinUsb_SetCurrentAlternateSetting(handle, UCHAR settingNumber) —
/// **by value** (the DLL takes the low register byte without
/// dereferencing; passing a pointer would send a heap address's low 8
/// bits). Unlike the PUCHAR **output** pointer form of
/// [winUsbGetCurrentAlternateSetting].
final int Function(int, int) winUsbSetCurrentAlternateSetting = _winusb
    .lookup<NativeFunction<Int32 Function(IntPtr, Uint8)>>(
      'WinUsb_SetCurrentAlternateSetting',
    )
    .asFunction();

/// WinUsb_GetCurrentAlternateSetting(handle, settingNumber*) — output parameter.
final int Function(int, Pointer<Uint8>) winUsbGetCurrentAlternateSetting =
    _winusb
        .lookup<NativeFunction<Int32 Function(IntPtr, Pointer<Uint8>)>>(
          'WinUsb_GetCurrentAlternateSetting',
        )
        .asFunction();

/// WIN_USB_PIPE_POLICY.PipeTransferTimeout = 0x03.
const pipeTransferTimeout = 0x03;

/// WIN_USB_PIPE_POLICY.RawIo = 0x07: bulk IN reads bypass WinUSB's
/// default buffering/batching. Hard constraint: read lengths must be a
/// multiple of maxPacketSize (enforced by the core submit layer).
/// Applied best-effort on first sight of an endpoint.
const rawIoPolicy = 0x07;

/// Control pipe ID (default endpoint — PIPE_TRANSFER_TIMEOUT target).
const winUsbControlPipeId = 0x00;

// ---------------------------------------------------------------------------
// Transfer submission and cancellation.
// ---------------------------------------------------------------------------

/// WinUsb_ReadPipe(handle, pipeID, buf, length, transferred*, LPOVERLAPPED)
/// — bulk/interrupt IN async submission (OVERLAPPED mode: transferred =
/// null, actual length arrives via the TP_IO callback). On FALSE,
/// GetLastError gives ERROR_IO_PENDING = accepted, anything else = submit
/// failure. pipeID is the endpoint address with direction bit.
final int Function(
  int,
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  Pointer<Void>,
)
winUsbReadPipe = _winusb
    .lookup<
      NativeFunction<
        Int32 Function(
          IntPtr,
          Uint8,
          Pointer<Uint8>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Void>,
        )
      >
    >('WinUsb_ReadPipe')
    .asFunction();

/// WinUsb_WritePipe(handle, pipeID, buf, length, transferred*, LPOVERLAPPED)
/// — OUT submission; length = 0 sends a ZLP down the USB stack.
final int Function(
  int,
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  Pointer<Void>,
)
winUsbWritePipe = _winusb
    .lookup<
      NativeFunction<
        Int32 Function(
          IntPtr,
          Uint8,
          Pointer<Uint8>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Void>,
        )
      >
    >('WinUsb_WritePipe')
    .asFunction();

/// WinUsb_AbortPipe(handle, pipeID) — endpoint-level cancellation
/// (`cancelAll` carrier): all in-flight IO on the endpoint completes with
/// ERROR_OPERATION_ABORTED (delivered through real callbacks). Snapshot
/// semantics — later submissions are unaffected.
final int Function(int, int) winUsbAbortPipe = _winusb
    .lookup<NativeFunction<Int32 Function(IntPtr, Uint8)>>('WinUsb_AbortPipe')
    .asFunction();

/// WinUsb_ResetPipe(handle, pipeID) — clears an endpoint STALL
/// (CLEAR_FEATURE(ENDPOINT_HALT) + data toggle reset).
final int Function(int, int) winUsbResetPipe = _winusb
    .lookup<NativeFunction<Int32 Function(IntPtr, Uint8)>>('WinUsb_ResetPipe')
    .asFunction();
