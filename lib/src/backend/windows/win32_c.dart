/// FFI bindings for the Windows backend — cfgmgr32 (CM_ enumeration),
/// kernel32 (hub ioctl carriers), registry keys, and GUID parsing.
///
/// Top-level lazy evaluation (`DynamicLibrary.open` deferred to first use):
/// importing this file on non-Windows platforms triggers no system calls.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

final DynamicLibrary _cfgmgr32 = DynamicLibrary.open('cfgmgr32.dll');
final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');
final DynamicLibrary _advapi32 = DynamicLibrary.open('advapi32.dll');
final DynamicLibrary _ole32 = DynamicLibrary.open('ole32.dll');

// ---------------------------------------------------------------------------
// cfgmgr32: enumeration and devnode properties.
//
// CONFIGRET is a DWORD (32-bit unsigned under LLP64); CR codes are always
// < 2^31, so Uint32 returns are exact.
// ---------------------------------------------------------------------------

/// CM_Get_Device_Interface_List_SizeW(PULONG, LPGUID, PCWSTR, ULONG).
final int Function(Pointer<Uint32>, Pointer<Void>, Pointer<Utf16>, int)
cmGetDeviceInterfaceListSizeW = _cfgmgr32
    .lookup<
      NativeFunction<
        Uint32 Function(Pointer<Uint32>, Pointer<Void>, Pointer<Utf16>, Uint32)
      >
    >('CM_Get_Device_Interface_List_SizeW')
    .asFunction();

/// CM_Get_Device_Interface_ListW(LPGUID, PCWSTR, PWSTR, ULONG, ULONG)。
///
/// Output is a MULTI_SZ (double-NUL terminated); [cmListFlagPresent] (=0)
/// filters phantoms at the kernel level (flag=1 is ALL_DEVICES).
final int Function(Pointer<Void>, Pointer<Utf16>, Pointer<Uint16>, int, int)
cmGetDeviceInterfaceListW = _cfgmgr32
    .lookup<
      NativeFunction<
        Uint32 Function(
          Pointer<Void>,
          Pointer<Utf16>,
          Pointer<Uint16>,
          Uint32,
          Uint32,
        )
      >
    >('CM_Get_Device_Interface_ListW')
    .asFunction();

/// CM_Locate_DevNodeW(PDEVINST, PCWSTR, ULONG) — NORMAL(0) lookup failure
/// means a phantom device. Case-insensitive.
final int Function(Pointer<Uint32>, Pointer<Utf16>, int)
cmLocateDevNodeW = _cfgmgr32
    .lookup<
      NativeFunction<Uint32 Function(Pointer<Uint32>, Pointer<Utf16>, Uint32)>
    >('CM_Locate_DevNodeW')
    .asFunction();

/// CM_Get_DevNode_PropertyW(DEVINST, DEVPROPKEY*, DEVPROPTYPE*, PBYTE,
/// PULONG, ULONG) — devnode property read.
final int Function(
  int,
  Pointer<Uint8>,
  Pointer<Uint32>,
  Pointer<Uint8>,
  Pointer<Uint32>,
  int,
)
cmGetDevNodePropertyW = _cfgmgr32
    .lookup<
      NativeFunction<
        Uint32 Function(
          Uint32,
          Pointer<Uint8>,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
          Uint32,
        )
      >
    >('CM_Get_DevNode_PropertyW')
    .asFunction();

/// CM_Get_Parent(PDEVINST, DEVINST, ULONG) — DEVINST-family function with
/// **no W suffix** (the W-form symbol does not exist).
final int Function(Pointer<Uint32>, int, int) cmGetParent = _cfgmgr32
    .lookup<NativeFunction<Uint32 Function(Pointer<Uint32>, Uint32, Uint32)>>(
      'CM_Get_Parent',
    )
    .asFunction();

/// CM_Get_Device_IDW(DEVINST, PWSTR, ULONG, ULONG) — devinst → canonical
/// instance ID (case-preserving).
final int Function(int, Pointer<Utf16>, int, int) cmGetDeviceIdW = _cfgmgr32
    .lookup<
      NativeFunction<Uint32 Function(Uint32, Pointer<Utf16>, Uint32, Uint32)>
    >('CM_Get_Device_IDW')
    .asFunction();

/// CM_Get_Child(PDEVINST, DEVINST, ULONG) — first child devnode (CR
/// failure when there are none).
final int Function(Pointer<Uint32>, int, int) cmGetChild = _cfgmgr32
    .lookup<NativeFunction<Uint32 Function(Pointer<Uint32>, Uint32, Uint32)>>(
      'CM_Get_Child',
    )
    .asFunction();

/// CM_Get_Sibling(PDEVINST, DEVINST, ULONG) — next sibling (fails at end).
final int Function(Pointer<Uint32>, int, int) cmGetSibling = _cfgmgr32
    .lookup<NativeFunction<Uint32 Function(Pointer<Uint32>, Uint32, Uint32)>>(
      'CM_Get_Sibling',
    )
    .asFunction();

/// CM_Open_DevNode_Key(DEVINST, REGSAM, ULONG, REGDISPOSITION, PHKEY,
/// ULONG) — devnode hardware key (`Enum\<instanceId>\Device Parameters`,
/// where the DeviceInterfaceGUIDs value lives).
final int Function(int, int, int, int, Pointer<IntPtr>, int) cmOpenDevNodeKey =
    _cfgmgr32
        .lookup<
          NativeFunction<
            Uint32 Function(
              Uint32,
              Uint32,
              Uint32,
              Uint32,
              Pointer<IntPtr>,
              Uint32,
            )
          >
        >('CM_Open_DevNode_Key')
        .asFunction();

/// CM_Get_Device_Interface_PropertyW(LPCWSTR, const DEVPROPKEY*,
/// DEVPROPTYPE*, PBYTE, PULONG, ULONG) — property read keyed by device
/// interface path. See [devpropKeyDeviceInstanceId].
final int Function(
  Pointer<Utf16>,
  Pointer<Uint8>,
  Pointer<Uint32>,
  Pointer<Uint8>,
  Pointer<Uint32>,
  int,
)
cmGetDeviceInterfacePropertyW = _cfgmgr32
    .lookup<
      NativeFunction<
        Uint32 Function(
          Pointer<Utf16>,
          Pointer<Uint8>,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
          Uint32,
        )
      >
    >('CM_Get_Device_Interface_PropertyW')
    .asFunction();

// ---------------------------------------------------------------------------
// cfgmgr32: CM_Register_Notification family (hotplug).
// ---------------------------------------------------------------------------

/// PCM_NOTIFY_CALLBACK native shape. The C prototype returns DWORD, but a
/// listener must be declared with a **Void return** — cfgmgr32 ignores the
/// return value for DEVICEINTERFACE filters.
typedef CmNotifyCallbackNative =
    Void Function(
      IntPtr hNotify,
      Pointer<Void> context,
      Uint32 action,
      Pointer<Uint8> eventData, // dangling — valid only during the callback
      Uint32 eventDataSize,
    );

/// CM_Register_Notification(PCM_NOTIFY_FILTER, PVOID, PCM_NOTIFY_CALLBACK,
/// PHCMNOTIFICATION) (Win8+). Observed failures all return CR_INVALID_DATA
/// 0x1F (wrong cbSize, unknown FilterType).
final int Function(
  Pointer<Uint8>,
  Pointer<Void>,
  Pointer<NativeFunction<CmNotifyCallbackNative>>,
  Pointer<Pointer<Void>>,
)
cmRegisterNotification = _cfgmgr32
    .lookup<
      NativeFunction<
        Uint32 Function(
          Pointer<Uint8>,
          Pointer<Void>,
          Pointer<NativeFunction<CmNotifyCallbackNative>>,
          Pointer<Pointer<Void>>,
        )
      >
    >('CM_Register_Notification')
    .asFunction();

/// CM_Unregister_Notification(HCMNOTIFICATION) — blocks until in-flight
/// callbacks return; must not be called from its own callback (deadlock).
final int Function(Pointer<Void>) cmUnregisterNotification = _cfgmgr32
    .lookup<NativeFunction<Uint32 Function(Pointer<Void>)>>(
      'CM_Unregister_Notification',
    )
    .asFunction();

// ---------------------------------------------------------------------------
// advapi32 / ole32: registry values and GUID parsing.
// ---------------------------------------------------------------------------

/// RegGetValueW(HKEY, LPCWSTR subkey (null = own key), LPCWSTR value name,
/// DWORD flags, LPDWORD type (nullable), PVOID data, LPDWORD byte count) —
/// ERROR_MORE_DATA growth-and-retry belongs to the caller.
final int Function(
  int,
  Pointer<Utf16>,
  Pointer<Utf16>,
  int,
  Pointer<Uint32>,
  Pointer<Uint8>,
  Pointer<Uint32>,
)
regGetValueW = _advapi32
    .lookup<
      NativeFunction<
        Int32 Function(
          IntPtr,
          Pointer<Utf16>,
          Pointer<Utf16>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
        )
      >
    >('RegGetValueW')
    .asFunction();

/// RegCloseKey(HKEY).
final int Function(int) regCloseKey = _advapi32
    .lookup<NativeFunction<Int32 Function(IntPtr)>>('RegCloseKey')
    .asFunction();

/// IIDFromString(PCWSTR, LPIID) — `{xxxxxxxx-....}` text → 16-byte GUID
/// memory block (ole32; HRESULT, S_OK=0).
final int Function(Pointer<Utf16>, Pointer<Uint8>) iidFromString = _ole32
    .lookup<NativeFunction<Int32 Function(Pointer<Utf16>, Pointer<Uint8>)>>(
      'IIDFromString',
    )
    .asFunction();

// ---------------------------------------------------------------------------
// kernel32: hub handles and ioctl.
// ---------------------------------------------------------------------------

/// CreateFileW(LPCWSTR, DWORD, DWORD, SECURITY_ATTRIBUTES*, DWORD, DWORD,
/// HANDLE) — synchronous handle for hub interface paths (no OVERLAPPED).
final int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
createFileW = _kernel32
    .lookup<
      NativeFunction<
        IntPtr Function(
          Pointer<Utf16>,
          Uint32,
          Uint32,
          Pointer<Void>,
          Uint32,
          Uint32,
          IntPtr,
        )
      >
    >('CreateFileW')
    .asFunction();

final int Function(int) closeHandle = _kernel32
    .lookup<NativeFunction<Int32 Function(IntPtr)>>('CloseHandle')
    .asFunction();

/// DeviceIoControl(HANDLE, DWORD, LPVOID, DWORD, LPVOID, DWORD, LPDWORD,
/// LPOVERLAPPED) — synchronous (lpOverlapped = null).
final int Function(
  int,
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
  Pointer<Void>,
)
deviceIoControl = _kernel32
    .lookup<
      NativeFunction<
        Int32 Function(
          IntPtr,
          Uint32,
          Pointer<Uint8>,
          Uint32,
          Pointer<Uint8>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Void>,
        )
      >
    >('DeviceIoControl')
    .asFunction();

final int Function() getLastError = _kernel32
    .lookup<NativeFunction<Uint32 Function()>>('GetLastError')
    .asFunction();

// ---------------------------------------------------------------------------
// kernel32: TP_IO threadpool and single-transfer cancellation.
// ---------------------------------------------------------------------------

/// PTP_WIN32_IO_CALLBACK native shape (six-parameter prototype) — the
/// strongly typed second argument of [createThreadpoolIo].
typedef TpioCallbackNative =
    Void Function(
      Pointer<Void> instance,
      Pointer<Void> context,
      Pointer<Void> overlapped,
      Uint32 result,
      IntPtr bytesTransferred,
      Pointer<Void> io,
    );

/// CreateThreadpoolIo(HANDLE, PTP_WIN32_IO_CALLBACK, PVOID context,
/// PTP_CALLBACK_ENVIRON) — bound **once per group** (file-handle level);
/// every OVERLAPPED handed to WinUsb_*Pipe must be preceded by
/// [startThreadpoolIo]. Returns 0 on failure (GetLastError).
final int Function(
  int,
  Pointer<NativeFunction<TpioCallbackNative>>,
  Pointer<Void>,
  Pointer<Void>,
)
createThreadpoolIo = _kernel32
    .lookup<
      NativeFunction<
        IntPtr Function(
          IntPtr,
          Pointer<NativeFunction<TpioCallbackNative>>,
          Pointer<Void>,
          Pointer<Void>,
        )
      >
    >('CreateThreadpoolIo')
    .asFunction();

/// StartThreadpoolIo(PTP_IO) — must be called before WinUsb_*Pipe (the
/// one lifetime rule to remember).
final void Function(int) startThreadpoolIo = _kernel32
    .lookup<NativeFunction<Void Function(IntPtr)>>('StartThreadpoolIo')
    .asFunction();

/// CancelThreadpoolIo(PTP_IO) — paired with Start on submit failure,
/// otherwise the threadpool pending count leaks.
final void Function(int) cancelThreadpoolIo = _kernel32
    .lookup<NativeFunction<Void Function(IntPtr)>>('CancelThreadpoolIo')
    .asFunction();

/// CloseThreadpoolIo(PTP_IO) — releases after outstanding callbacks have
/// run (does not wait for the IO itself; CancelIoEx first).
final void Function(int) closeThreadpoolIo = _kernel32
    .lookup<NativeFunction<Void Function(IntPtr)>>('CloseThreadpoolIo')
    .asFunction();

/// CancelIoEx(HANDLE, LPOVERLAPPED) — single-transfer cancellation;
/// overlapped = null cancels all in-flight IO on the handle.
final int Function(int, Pointer<Void>) cancelIoEx = _kernel32
    .lookup<NativeFunction<Int32 Function(IntPtr, Pointer<Void>)>>('CancelIoEx')
    .asFunction();

// ---------------------------------------------------------------------------
// Constants (GUIDs and DEVPKEY fmtids in memory byte order).
// ---------------------------------------------------------------------------

/// CONFIGRET success.
const crSuccess = 0;

/// CM_Get_Device_Interface_List flag: PRESENT = 0 (**not** 1 — 1 is
/// ALL_DEVICES, which includes historical remnants).
const cmListFlagPresent = 0;

/// CM_NOTIFY_FILTER FilterType: DEVICEINTERFACE. **Verified = 0** (the
/// docs' enum order disagrees with the SDK header; header order is
/// DEVICEINTERFACE=0 / DEVICEHANDLE=1 / DEVICEINSTANCE=2).
const cmNotifyFilterTypeDeviceInterface = 0;

/// sizeof(CM_NOTIFY_FILTER) = 16-byte header + 400-byte union
/// (DeviceInstance.InstanceId[MAX_DEVICE_ID_LEN=200] is the largest).
const sizeofCmNotifyFilter = 416;

/// CM_NOTIFY_ACTION values: DEVICEINTERFACEARRIVAL = 0 /
/// DEVICEINTERFACEREMOVAL = 1 (a 32-bit C enum; compare as integers).
const cmNotifyActionDeviceInterfaceArrival = 0;
const cmNotifyActionDeviceInterfaceRemoval = 1;

/// Union offset after the CM_NOTIFY_FILTER header DWORDs (GUID slot).
const cmNotifyFilterOffsetUnion = 16;

/// DEVPROP_TYPE_STRING (0x12).
const devpropTypeString = 0x12;

/// DEVPROP_TYPE_STRING_LIST (0x12 | DEVPROP_TYPEMOD_LIST = 0x2012).
const devpropTypeStringList = 0x2012;

/// DEVPROP_TYPE_UINT32 (0x0007).
const devpropTypeUint32 = 0x0007;

/// {A5DCBF10-6530-11D2-901F-00C04FB951ED} GUID_DEVINTERFACE_USB_DEVICE.
///
/// Top-level final = process-wide cache: contents are constant, so
/// per-call allocation would only leak.
final Pointer<Void> guidDevInterfaceUsbDevice = _guid(
  0x10,
  0xBF,
  0xDC,
  0xA5,
  0x30,
  0x65,
  0xD2,
  0x11, //
  0x90,
  0x1F,
  0x00,
  0xC0,
  0x4F,
  0xB9,
  0x51,
  0xED,
);

/// {F18A0E88-C30C-11D0-8815-00A0C906BED8} GUID_DEVINTERFACE_USB_HUB.
final Pointer<Void> guidDevInterfaceUsbHub = _guid(
  0x88,
  0x0E,
  0x8A,
  0xF1,
  0x0C,
  0xC3,
  0xD0,
  0x11, //
  0x88,
  0x15,
  0x00,
  0xA0,
  0xC9,
  0x06,
  0xBE,
  0xD8,
);

Pointer<Void> _guid(
  int b0,
  int b1,
  int b2,
  int b3,
  int b4,
  int b5,
  int b6,
  int b7,
  int b8,
  int b9,
  int b10,
  int b11,
  int b12,
  int b13,
  int b14,
  int b15,
) {
  final raw = calloc<Uint8>(16);
  raw.asTypedList(16).setAll(0, [
    b0,
    b1,
    b2,
    b3,
    b4,
    b5,
    b6,
    b7,
    b8,
    b9,
    b10,
    b11,
    b12,
    b13,
    b14,
    b15,
  ]);
  return raw.cast<Void>();
}

// ---------------------------------------------------------------------------
// DEVPROPKEY ({GUID fmtid; WORD pid}, 20 bytes; fmtid in memory order).
// ---------------------------------------------------------------------------

/// a45c254e-df1c-4efd-8020-67d146a850e0 family (Device_* keys).
const _fmtidA45c = [
  0x4E, 0x25, 0x5C, 0xA4, 0x1C, 0xDF, 0xFD, 0x4E, //
  0x80, 0x20, 0x67, 0xD1, 0x46, 0xA8, 0x50, 0xE0,
];

/// 540b947e-8b40-45bc-a8a2-6a0b894cbda2 family (BusReportedDeviceDesc).
const _fmtid540b = [
  0x7E, 0x94, 0x0B, 0x54, 0x40, 0x8B, 0xBC, 0x45, //
  0xA8, 0xA2, 0x6A, 0x0B, 0x89, 0x4C, 0xBD, 0xA2,
];

/// 4340a6c5-93fa-4706-972c-7b648008a5a7 family (Device_Parent — a separate
/// fmtid; A45C pid 4 is CompatibleIds, a type mismatch that silently reads
/// null).
const _fmtid4340 = [
  0xC5, 0xA6, 0x40, 0x43, 0xFA, 0x93, 0x06, 0x47, //
  0x97, 0x2C, 0x7B, 0x64, 0x80, 0x08, 0xA5, 0xA7,
];

/// 78c34fc8-104a-4aca-9ea4-524d52996e57 family (DeviceInterface_* keys;
/// memory order = Data1/Data2/Data3 little-endian + Data4 verbatim).
const _fmtid78c3 = [
  0xC8, 0x4F, 0xC3, 0x78, 0x4A, 0x10, 0xCA, 0x4A, //
  0x9E, 0xA4, 0x52, 0x4D, 0x52, 0x99, 0x6E, 0x57,
];

Pointer<Uint8> _devpropkey(List<int> fmtid, int pid) {
  final p = calloc<Uint8>(20);
  p.asTypedList(20).setAll(0, fmtid);
  p.cast<Uint16>().asTypedList(10)[8] = pid; // offset 16
  return p;
}

/// DEVPKEY_Device_Service (pid 6) — function driver name (driver field).
final Pointer<Uint8> devpropKeyDeviceService = _devpropkey(_fmtidA45c, 6);

/// DEVPKEY_Device_Address (pid 30) — port on the parent hub (not the USB
/// bus address, which comes from _EX byte 25).
final Pointer<Uint8> devpropKeyDeviceAddress = _devpropkey(_fmtidA45c, 30);

/// DEVPKEY_Device_LocationPaths (pid 37) — portChain source.
final Pointer<Uint8> devpropKeyDeviceLocationPaths = _devpropkey(
  _fmtidA45c,
  37,
);

/// DEVPKEY_Device_BusReportedDeviceDesc (pid 4) — product cache.
final Pointer<Uint8> devpropKeyBusReportedDeviceDesc = _devpropkey(
  _fmtid540b,
  4,
);

/// DEVPKEY_Device_HardwareIds (pid 3) — usbccgp child PDO interface-number
/// discriminator (`...&MI_nn` suffix).
final Pointer<Uint8> devpropKeyDeviceHardwareIds = _devpropkey(_fmtidA45c, 3);

/// DEVPKEY_Device_Parent (pid 8, 4340 family) — parent devnode instance ID
/// (root hub → controller location).
final Pointer<Uint8> devpropKeyDeviceParent = _devpropkey(_fmtid4340, 8);

/// DEVPKEY_Device_DeviceDesc (pid 2) — Device Manager display name
/// (localized; tests must not hard-code it).
final Pointer<Uint8> devpropKeyDeviceDeviceDesc = _devpropkey(_fmtidA45c, 2);

/// DEVPKEY_Device_InstanceId (pid 256, 78c3 family) — symlink path →
/// owning devnode's instance ID (STRING type).
final Pointer<Uint8> devpropKeyDeviceInstanceId = _devpropkey(_fmtid78c3, 256);

// ---------------------------------------------------------------------------
// Hub ioctl codes and _EX layout constants.
// ---------------------------------------------------------------------------

/// IOCTL_USB_GET_NODE_CONNECTION_INFORMATION_EX (CTL_CODE(FILE_DEVICE_USB
/// = 0x22, 0x112, METHOD_BUFFERED, FILE_ANY_ACCESS)).
const ioctlUsbGetNodeConnectionInformationEx = 0x220448;

/// IOCTL_USB_GET_DESCRIPTOR_FROM_NODE_CONNECTION (function 0x104 = 260;
/// 0x110 is GET_NODE_CONNECTION_ATTRIBUTES — do not mix them up).
const ioctlUsbGetDescriptorFromNodeConnection = 0x220410;

/// IOCTL_USB_GET_NODE_CONNECTION_INFORMATION_EX_V2 (function 0x117 = 279,
/// METHOD_BUFFERED — Win8+ SuperSpeed-era extension).
const ioctlUsbGetNodeConnectionInformationExV2 = 0x22045C;

/// _V2 input SupportedUsbProtocols bits (USB110|USB200|USB300 — the
/// protocol versions the caller understands).
const usbProtocolsV2Input = 0x07;

/// _V2 output Flags: operating at Super (or higher) / Super-capable (or
/// higher) (usbioctl.h bits 0/1).
const v2FlagOperatingAtSuperSpeedOrHigher = 0x01;
const v2FlagSuperSpeedCapableOrHigher = 0x02;

/// _V2 output Flags: operating at SuperSpeedPlus / SuperSpeedPlus-capable
/// (bits 2/3; a Gen2 device on a Gen2 port sets all four = 0x0F, on a Gen1
/// port = 0x0B — reports operating speed, not capability).
const v2FlagOperatingAtSuperSpeedPlusOrHigher = 0x04;
const v2FlagSuperSpeedPlusCapableOrHigher = 0x08;

/// wLength cap for descriptor ioctls (input buffer = 12-byte header + data).
const hubDescriptorMaxLength = 4095;

/// _EX output buffer offsets (packed layout).
const exOffsetDeviceDescriptor = 4; // 18-byte device descriptor
const exOffsetCurrentConfigurationValue = 22;
const exOffsetSpeed = 23; // USB_DEVICE_SPEED low byte
const exOffsetDeviceIsHub = 24;
const exOffsetDeviceAddress = 25; // USHORT LE
const exOffsetNumberOfOpenPipes = 27; // ULONG LE
const exOffsetConnectionStatus = 31; // ULONG LE
const exOffsetPipeList = 35; // 11 bytes per entry (packed)

/// USB_DEVICE_SPEED enum (values at _EX offset 23).
const usbDeviceSpeedLow = 0;
const usbDeviceSpeedFull = 1;
const usbDeviceSpeedHigh = 2;
const usbDeviceSpeedSuper = 3;

/// 4 = SuperSpeedPlus: beyond the 22621/20348 SDK enums (usbspec.h stops
/// at UsbSuperSpeed=3) — a documented value, not a header contract. The
/// primary speed check uses _V2 flags; this value only feeds the _V2
/// fallback, where USBHUB3's Speed field for Gen2 is unverified and may
/// report Super.
const usbDeviceSpeedSuperPlus = 4;

/// USB_CONNECTION_STATUS (values at _EX offset 31): NoDeviceConnected=0 /
/// DeviceConnected=1, the rest are failure codes — enumeration only
/// accepts 1.
const usbConnectionStatusDeviceConnected = 1;

/// CreateFileW parameters.
const genericRead = 0x80000000;
const genericWrite = 0x40000000;
const fileShareReadWrite = 3;
const openExisting = 3;

/// FILE_FLAG_OVERLAPPED (0x40000000) — required for WinUSB device
/// interface handles (prerequisite of WinUsb_Initialize).
const fileFlagOverlapped = 0x40000000;

/// INVALID_HANDLE_VALUE (intptr -1).
const invalidHandleValue = -1;

// ---------------------------------------------------------------------------
// Registry (CM_Open_DevNode_Key / RegGetValueW parameters).
// ---------------------------------------------------------------------------

/// KEY_READ — read-only hardware key.
const keyRead = 0x00020019;

/// RegDisposition_OpenExisting = 1 (do not create).
const regDispositionOpenExisting = 1;

/// CM_REGISTRY_HARDWARE = 0 (hardware key).
const cmRegistryHardware = 0;

/// RRF_RT_REG_SZ / RRF_RT_REG_MULTI_SZ — allowed type bits for
/// DeviceInterfaceGUID(s) (both forms in one call).
const rrfRtRegSz = 0x00000002;
const rrfRtRegMultiSz = 0x00000020;

// ---------------------------------------------------------------------------
// Win32 completion codes.
// ---------------------------------------------------------------------------

const errorSuccess = 0;
const errorFileNotFound = 2; // 2
const errorAccessDenied = 5; // 5
const errorNotEnoughMemory =
    8; // 8 (ERROR_NOT_ENOUGH_MEMORY — malloc failure, maps to other)
const errorBadCommand = 22; // 22 (setAltSetting disconnect counterpart)
const errorGenFailure =
    31; // 31 (STALL / link error share this code — non-injective)
const errorSemTimeout = 121; // 121 (control-transfer kernel timeout)
const errorMoreData = 234; // 234 (registry value growth retry)
const errorNoMoreItems = 259; // 259 (GetAssociatedInterface: no such interface)
const errorNoSuchDevice = 433; // 433
const errorRequestAborted =
    1235; // 1235 (ERROR_REQUEST_ABORTED, cancellation family)
const errorOperationAborted = 995; // 995 (cancellation family)
const errorIoPending =
    997; // 997 (ERROR_IO_PENDING — submission accepted, not an error)
const errorDeviceNotConnected = 1167; // 1167
const errorNotFound = 1168; // 1168 (alt setting not found)
const errorTimeout = 1460; // 1460 (second timeout code)

/// HRESULT S_OK (IIDFromString success).
const sOk = 0;
