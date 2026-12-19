/// macOS backend FFI bindings: IOKitLib / CoreFoundation symbols and
/// the COM vtable mirrors (`IOUSBDeviceStruct650` /
/// `IOUSBInterfaceStruct700`), plus the `DUSB_TRACE_VTABLE` tracing
/// hook.
///
/// **The vtable slot order must match the SDK `IOUSBLib.h` field order**
/// (iOS-only conditional slots excluded), checked slot by slot against
/// nusb's bindgen output — one slot off is memory corruption with zero
/// diagnostics.
///
/// Symbols come from explicitly opened framework dylibs; top-level
/// bindings evaluate lazily, so non-macOS platforms never touch them.
library;

// Vtable slot field names deliberately mirror the SDK headers
// (UpperCamelCase) — slot-by-slot checkability over Dart style.
// ignore_for_file: non_constant_identifier_names, library_private_types_in_public_api

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// ---------------------------------------------------------------------------
// IOReturn constants (IOReturn.h; the two kIOUSB* ones come from
// usb/USB.h's iokit_usb_err macro family).
// ---------------------------------------------------------------------------

/// IOReturn is a **signed** 32-bit kern_return_t: the `0xE000……`
/// range is negative in the signed view. FFI `Int32` returns arrive
/// sign-extended, so the constants must carry the same sign (the
/// `- 0x100000000` fold) — otherwise `switch`/`==` comparisons never
/// match (a positive literal silently falls into the unknown bucket).
const int kIOReturnSuccess = 0;
const int kIOReturnNoDevice = 0xe00002c0 - 0x100000000;
const int kIOReturnNoResources = 0xe00002be - 0x100000000;
// 0xE00002C7 = kIOReturnUnsupported (easily mistaken for
// NotPermitted; both map to PermissionDenied in the user-client
// creation-rejection context).
const int kIOReturnNotPermitted = 0xe00002e2 - 0x100000000;
const int kIOReturnUnsupported = 0xe00002c7 - 0x100000000;
const int kIOReturnBadArgument = 0xe00002c2 - 0x100000000;
const int kIOReturnExclusiveAccess = 0xe00002c5 - 0x100000000;
const int kIOReturnNotOpen = 0xe00002cd - 0x100000000;
// Device unavailable (real unplug and ReEnumerate both surface it at
// submit time). 0x2d8 is kIOReturnNotReady — not kIOReturnOffline
// (0x2d7), an earlier mislabel; the classification is unaffected.
const int kIOReturnNotReady = 0xe00002d8 - 0x100000000;
// Control-transfer short read counts as success (as in nusb).
const int kIOReturnUnderrun = 0xe00002e7 - 0x100000000;
// Completion family: Overrun / NotResponding → fault; Aborted →
// cancelled.
const int kIOReturnOverrun = 0xe00002e8 - 0x100000000;
const int kIOReturnAborted = 0xe00002eb - 0x100000000;
const int kIOReturnNotResponding = 0xe00002ed - 0x100000000;
const int kIOReturnNotFound = 0xe00002f0 - 0x100000000;
const int kIOUSBPipeStalled = 0xe000404f - 0x100000000;
const int kIOUSBTransactionTimeout = 0xe0004051 - 0x100000000;

// -- Pipe property constants (IOUSBLib.h; GetPipeProperties values) --

const int kUSBOut = 0;
const int kUSBIn = 1;
const int kUSBBulk = 2;
const int kUSBInterrupt = 3;

/// kIOUSBFindInterfaceDontCare (IOUSBLib.h) — the wildcard value for
/// every `IOUSBFindInterfaceRequest` field.
const int kIOUSBFindInterfaceDontCare = 0xffff;

/// kIOMainPortDefault = MACH_PORT_NULL = 0.
const int kIOMainPortDefault = 0;

/// kCFStringEncodingUTF8.
const int kCFStringEncodingUTF8 = 0x08000100;

/// kCFNumberFloat64Type — IOKit stores property CFNumbers as Float64
/// in practice (locationID lives as a double; an SInt64 read gets the
/// raw floating bit pattern).
const int kCFNumberFloat64Type = 6;

// ---------------------------------------------------------------------------
// CF UUID constants (CFPlugInCOM; byte order checked against the SDK
// headers).
// ---------------------------------------------------------------------------

/// kIOUSBDeviceUserClientTypeID.
final Pointer<Void> kIOUsbDeviceUserClientTypeId = _getConstantUuidWithBytes(
  nullptr,
  0x9d,
  0xc7,
  0xb7,
  0x80,
  0x9e,
  0xc0,
  0x11,
  0xd4,
  0xa5,
  0x4f,
  0x00,
  0x0a,
  0x27,
  0x05,
  0x28,
  0x61,
);

/// kIOUSBInterfaceUserClientTypeID.
final Pointer<Void> kIOUsbInterfaceUserClientTypeId = _getConstantUuidWithBytes(
  nullptr,
  0x2d,
  0x97,
  0x86,
  0xc6,
  0x9e,
  0xf3,
  0x11,
  0xd4,
  0xad,
  0x51,
  0x00,
  0x0a,
  0x27,
  0x05,
  0x28,
  0x61,
);

/// kIOCFPlugInInterfaceID.
final Pointer<Void> kIOCFPlugInInterfaceId = _getConstantUuidWithBytes(
  nullptr,
  0xC2,
  0x44,
  0xE8,
  0x58,
  0x10,
  0x9C,
  0x11,
  0xD4,
  0x91,
  0xD4,
  0x00,
  0x50,
  0xE4,
  0xC6,
  0x42,
  0x6F,
);

/// kIOUSBDeviceInterfaceID650 (pinned to 650 for macOS 10.10 support).
final Pointer<Void> kIOUSBDeviceInterfaceId650 = _getConstantUuidWithBytes(
  _systemAllocator,
  0x4A,
  0xAC,
  0x1B,
  0x2E,
  0x24,
  0xC2,
  0x47,
  0x6A,
  0x96,
  0x4D,
  0x91,
  0x33,
  0x35,
  0x34,
  0xF2,
  0xCC,
);

/// The same UUID as 16 raw bytes (the REFIID argument for
/// QueryInterface — filled directly from the header values, bypassing
/// a by-value struct return binding).
const List<int> kIOUsbDeviceInterfaceId650 = [
  0x4A,
  0xAC,
  0x1B,
  0x2E,
  0x24,
  0xC2,
  0x47,
  0x6A,
  0x96,
  0x4D,
  0x91,
  0x33,
  0x35,
  0x34,
  0xF2,
  0xCC,
];

/// kIOUSBInterfaceInterfaceID700.
final Pointer<Void> kIOUSBInterfaceInterfaceId700 = _getConstantUuidWithBytes(
  _systemAllocator,
  0x17,
  0xF9,
  0xE5,
  0x9C,
  0xB0,
  0xA1,
  0x40,
  0x1D,
  0x9A,
  0xC0,
  0x8D,
  0xE2,
  0x7A,
  0xC6,
  0x04,
  0x7E,
);

/// The same UUID as [kIOUSBInterfaceInterfaceId700] in 16 raw bytes
/// (the by-value REFIID argument for QueryInterface; the List/Pointer
/// naming pair mirrors the device-side 650 constants).
const List<int> kIOUsbInterfaceInterfaceId700 = [
  0x17,
  0xF9,
  0xE5,
  0x9C,
  0xB0,
  0xA1,
  0x40,
  0x1D,
  0x9A,
  0xC0,
  0x8D,
  0xE2,
  0x7A,
  0xC6,
  0x04,
  0x7E,
];

// ---------------------------------------------------------------------------
// Struct mirrors (arm64/x64 layouts verified identical).
// ---------------------------------------------------------------------------

/// CFUUIDBytes: 16 bytes.
final class CFUUIDBytes extends Struct {
  @Array(16)
  external Array<Uint8> bytes;
}

/// `IOUSBDevRequestTO` (repr(C), 32 bytes on arm64/x64;
/// noDataTimeout / completionTimeout carry one timeout value, 0 =
/// never).
final class IOUsbDevRequestTO extends Struct {
  @Uint8()
  external int bmRequestType;
  @Uint8()
  external int bRequest;
  @Uint16()
  external int wValue;
  @Uint16()
  external int wIndex;
  @Uint16()
  external int wLength;
  external Pointer<Uint8> pData;
  @Uint32()
  external int wLenDone;
  @Uint32()
  external int noDataTimeout;
  @Uint32()
  external int completionTimeout;
}

/// `IOUSBFindInterfaceRequest` (4 × UInt16; all-DontCare = 0xFFFF
/// matches everything — **not 0**: an all-zero request matches only
/// class-0 interfaces, so MSC (class 8) and friends come up empty).
final class IOUsbFindInterfaceRequest extends Struct {
  @Uint16()
  external int bInterfaceClass;
  @Uint16()
  external int bInterfaceSubClass;
  @Uint16()
  external int bInterfaceProtocol;
  @Uint16()
  external int bAlternateSetting;
}

/// Configuration descriptor header (kernel-cache view; wTotalLength
/// fixes the blob length).
final class IOUsbConfigurationDescriptorStruct extends Struct {
  @Uint8()
  external int bLength;
  @Uint8()
  external int bDescriptorType;
  @Uint16()
  external int wTotalLength;
  @Uint8()
  external int bNumInterfaces;
  @Uint8()
  external int bConfigurationValue;
  @Uint8()
  external int iConfiguration;
  @Uint8()
  external int bmAttributes;
  @Uint8()
  external int maxPower;
}

// ---------------------------------------------------------------------------
// COM vtable mirrors — the slot order is the correctness face (see
// the library doc).
// ---------------------------------------------------------------------------

/// Placeholder slot signature for slots no call path touches yet —
/// the slot's **byte offset** is the layout fact; the signature only
/// constrains actual calls and is sharpened as paths land.
typedef _Placeholder = Pointer<NativeFunction<Int32 Function(Pointer<Void>)>>;

/// **First-four-slot mirror** of the `IOCFPlugInInterface` vtable
/// (IUNKNOWN_C_GUTS — the call face is QueryInterface and Release,
/// both within the first four slots). The full struct has 9 slots; the
/// tail (version/revision UInt16 pair + Probe/Start/Stop) is not
/// mirrored — accessing the first four slots is unaffected by tail
/// layout (an all-pointer segment, no padding).
final class IOCFPlugInInterfaceStruct extends Struct {
  external Pointer<Void> reserved;

  /// REFIID is a `const CFUUIDBytes` passed **by value** (a 16-byte
  /// struct on arm64 register pairs); passing a pointer instead is
  /// rejected with MIG_BAD_ARGUMENTS.
  external Pointer<
    NativeFunction<
      Int32 Function(Pointer<Void>, CFUUIDBytes, Pointer<Pointer<Void>>)
    >
  >
  QueryInterface;
  external Pointer<NativeFunction<Uint32 Function(Pointer<Void>)>> AddRef;
  external Pointer<NativeFunction<Uint32 Function(Pointer<Void>)>> Release;
}

/// `IOUSBDeviceStruct650` vtable (50 slots = _reserved + 3 IUnknown +
/// 46 methods; the iOS-only GetDeviceAsyncNotificationPort slot is not
/// compiled). Slot numbers double as tracing indices.
final class IOUSBDeviceStruct650 extends Struct {
  external Pointer<Void> reserved; // slot 0
  external Pointer<
    NativeFunction<
      Int32 Function(Pointer<Void>, CFUUIDBytes, Pointer<Pointer<Void>>)
    >
  >
  QueryInterface; // slot 1
  external Pointer<NativeFunction<Uint32 Function(Pointer<Void>)>> AddRef; // 2
  external Pointer<NativeFunction<Uint32 Function(Pointer<Void>)>> Release; // 3
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>)>
  >
  CreateDeviceAsyncEventSource; // 4
  external _Placeholder GetDeviceAsyncEventSource; // 5
  external _Placeholder CreateDeviceAsyncPort; // 6
  external _Placeholder GetDeviceAsyncPort; // 7
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>)>>
  USBDeviceOpen; // 8
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>)>>
  USBDeviceClose; // 9
  external _Placeholder GetDeviceClass; // 10
  external _Placeholder GetDeviceSubClass; // 11
  external _Placeholder GetDeviceProtocol; // 12
  external _Placeholder GetDeviceVendor; // 13
  external _Placeholder GetDeviceProduct; // 14
  external _Placeholder GetDeviceReleaseNumber; // 15
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>)>
  >
  GetDeviceAddress; // 16
  external _Placeholder GetDeviceBusPowerAvailable; // 17
  external _Placeholder GetDeviceSpeed; // 18
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>)>
  >
  GetNumberOfConfigurations; // 19
  external _Placeholder GetLocationID; // 20
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Uint8,
        Pointer<Pointer<IOUsbConfigurationDescriptorStruct>>,
      )
    >
  >
  GetConfigurationDescriptorPtr; // 21
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>)>
  >
  GetConfiguration; // 22
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>, Uint8)>>
  SetConfiguration; // 23
  external _Placeholder GetBusFrameNumber; // 24
  external _Placeholder ResetDevice; // 25
  external _Placeholder DeviceRequest; // 26
  external _Placeholder DeviceRequestAsync; // 27
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Pointer<IOUsbFindInterfaceRequest>,
        Pointer<Uint32>,
      )
    >
  >
  CreateInterfaceIterator; // 28
  external _Placeholder USBDeviceOpenSeize; // 29
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<IOUsbDevRequestTO>)>
  >
  DeviceRequestTO; // 30
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Pointer<IOUsbDevRequestTO>,
        Pointer<NativeFunction<IoAsyncCallback1Native>>,
        Pointer<Void>,
      )
    >
  >
  DeviceRequestAsyncTO; // 31
  external _Placeholder USBDeviceSuspend; // 32
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>)>>
  USBDeviceAbortPipeZero; // 33
  external _Placeholder USBGetManufacturerStringIndex; // 34
  external _Placeholder USBGetProductStringIndex; // 35
  external _Placeholder USBGetSerialNumberStringIndex; // 36
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>, Uint32)>>
  USBDeviceReEnumerate; // 37
  external _Placeholder GetBusMicroFrameNumber; // 38
  external _Placeholder GetIOUSBLibVersion; // 39
  external _Placeholder GetBusFrameNumberWithTime; // 40
  external _Placeholder GetUSBDeviceInformation; // 41
  external _Placeholder RequestExtraPower; // 42
  external _Placeholder ReturnExtraPower; // 43
  external _Placeholder GetExtraPowerAllocated; // 44
  external _Placeholder GetBandwidthAvailableForDevice; // 45
  external _Placeholder SetConfigurationV2; // 46
  external _Placeholder RegisterForNotification; // 47
  external _Placeholder UnregisterNotification; // 48
  external _Placeholder AcknowledgeNotification; // 49
}

/// `IOUSBInterfaceStruct700` vtable (74 slots = _reserved + 3 IUnknown
/// + 70 methods; three iOS-only slots are not compiled). Claimed-path
/// slots (open/close/release, the alt-setting pair, the pipe family)
/// are sharpened; the rest stay placeholders.
final class IOUSBInterfaceStruct700 extends Struct {
  external Pointer<Void> reserved; // slot 0
  external _Placeholder QueryInterface; // 1
  external _Placeholder AddRef; // 2
  external Pointer<NativeFunction<Uint32 Function(Pointer<Void>)>> Release; // 3
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>)>
  >
  CreateInterfaceAsyncEventSource; // 4
  external _Placeholder GetInterfaceAsyncEventSource; // 5
  external _Placeholder CreateInterfaceAsyncPort; // 6
  external _Placeholder GetInterfaceAsyncPort; // 7
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>)>>
  USBInterfaceOpen; // 8
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>)>>
  USBInterfaceClose; // 9
  external _Placeholder GetInterfaceClass; // 10
  external _Placeholder GetInterfaceSubClass; // 11
  external _Placeholder GetInterfaceProtocol; // 12
  external _Placeholder GetDeviceVendor; // 13
  external _Placeholder GetDeviceProduct; // 14
  external _Placeholder GetDeviceReleaseNumber; // 15
  external _Placeholder GetConfigurationValue; // 16
  external _Placeholder GetInterfaceNumber; // 17
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>)>
  >
  GetAlternateSetting; // 18
  external Pointer<
    NativeFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>)>
  >
  GetNumEndpoints; // 19
  external _Placeholder GetLocationID; // 20
  external _Placeholder GetDevice; // 21
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>, Uint8)>>
  SetAlternateInterface; // 22
  external _Placeholder GetBusFrameNumber; // 23
  external _Placeholder ControlRequest; // 24
  external _Placeholder ControlRequestAsync; // 25
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Uint8,
        Pointer<Uint8>,
        Pointer<Uint8>,
        Pointer<Uint8>,
        Pointer<Uint16>,
        Pointer<Uint8>,
      )
    >
  >
  GetPipeProperties; // 26
  external _Placeholder GetPipeStatus; // 27
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>, Uint8)>>
  AbortPipe; // 28
  external _Placeholder ResetPipe; // 29
  external _Placeholder ClearPipeStall; // 30
  external _Placeholder ReadPipe; // 31
  external _Placeholder WritePipe; // 32
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Uint8,
        Pointer<Uint8>,
        Uint32,
        Pointer<
          NativeFunction<Void Function(Pointer<Void>, Int32, Pointer<Void>)>
        >,
        Pointer<Void>,
      )
    >
  >
  ReadPipeAsync; // 33
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Uint8,
        Pointer<Uint8>,
        Uint32,
        Pointer<
          NativeFunction<Void Function(Pointer<Void>, Int32, Pointer<Void>)>
        >,
        Pointer<Void>,
      )
    >
  >
  WritePipeAsync; // 34
  external _Placeholder ReadIsochPipeAsync; // 35
  external _Placeholder WriteIsochPipeAsync; // 36
  external _Placeholder ControlRequestTO; // 37
  external _Placeholder ControlRequestAsyncTO; // 38
  external _Placeholder ReadPipeTO; // 39
  external _Placeholder WritePipeTO; // 40
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Uint8,
        Pointer<Uint8>,
        Uint32,
        Uint32,
        Uint32,
        Pointer<
          NativeFunction<Void Function(Pointer<Void>, Int32, Pointer<Void>)>
        >,
        Pointer<Void>,
      )
    >
  >
  ReadPipeAsyncTO; // 41
  external Pointer<
    NativeFunction<
      Int32 Function(
        Pointer<Void>,
        Uint8,
        Pointer<Uint8>,
        Uint32,
        Uint32,
        Uint32,
        Pointer<
          NativeFunction<Void Function(Pointer<Void>, Int32, Pointer<Void>)>
        >,
        Pointer<Void>,
      )
    >
  >
  WritePipeAsyncTO; // 42
  external _Placeholder USBInterfaceGetStringIndex; // 43
  external _Placeholder USBInterfaceOpenSeize; // 44
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>, Uint8)>>
  ClearPipeStallBothEnds; // 45
  external _Placeholder SetPipePolicy; // 46
  external _Placeholder GetBandwidthAvailable; // 47
  external _Placeholder GetEndpointProperties; // 48
  external _Placeholder LowLatencyReadIsochPipeAsync; // 49
  external _Placeholder LowLatencyWriteIsochPipeAsync; // 50
  external _Placeholder LowLatencyCreateBuffer; // 51
  external _Placeholder LowLatencyDestroyBuffer; // 52
  external _Placeholder GetBusMicroFrameNumber; // 53
  external _Placeholder GetFrameListTime; // 54
  external _Placeholder GetIOUSBLibVersion; // 55
  external _Placeholder FindNextAssociatedDescriptor; // 56
  external _Placeholder FindNextAltInterface; // 57
  external _Placeholder GetBusFrameNumberWithTime; // 58
  external _Placeholder GetPipePropertiesV2; // 59
  external _Placeholder GetPipePropertiesV3; // 60
  external _Placeholder GetEndpointPropertiesV3; // 61
  external _Placeholder SupportsStreams; // 62
  external _Placeholder CreateStreams; // 63
  external _Placeholder GetConfiguredStreams; // 64
  external _Placeholder ReadStreamsPipeTO; // 65
  external _Placeholder WriteStreamsPipeTO; // 66
  external _Placeholder ReadStreamsPipeAsyncTO; // 67
  external _Placeholder WriteStreamsPipeAsyncTO; // 68
  external _Placeholder AbortStreamsPipe; // 69
  external _Placeholder RegisterForNotification; // 70
  external _Placeholder UnregisterNotification; // 71
  external _Placeholder AcknowledgeNotification; // 72
  external _Placeholder RegisterDriver; // 73
}

/// IOAsyncCallback1 (IOKitLib.h): `(refcon, IOReturn result, void*
/// arg0)` — the completion callback signature for pipe IO, arg0 = the
/// actual byte count. Re-enters on the pump isolate's run loop thread.
typedef IoAsyncCallback1Native =
    Void Function(Pointer<Void> refcon, Int32 result, Pointer<Void> arg0);

// ---------------------------------------------------------------------------
// Symbol lookups (lazy top-level evaluation).
// ---------------------------------------------------------------------------

final DynamicLibrary _iokit = DynamicLibrary.open(
  '/System/Library/Frameworks/IOKit.framework/IOKit',
);
final DynamicLibrary _cf = DynamicLibrary.open(
  '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
);

// -- IOKitLib ----------------------------------------------------------------

final Pointer<Void> Function(Pointer<Utf8>) ioServiceMatching = _iokit
    .lookup<NativeFunction<Pointer<Void> Function(Pointer<Utf8>)>>(
      'IOServiceMatching',
    )
    .asFunction();

final int Function(int, Pointer<Void>, Pointer<Uint32>) getMatchingServices =
    _iokit
        .lookup<
          NativeFunction<Int32 Function(Uint32, Pointer<Void>, Pointer<Uint32>)>
        >('IOServiceGetMatchingServices')
        .asFunction();

final int Function(int) iteratorNext = _iokit
    .lookup<NativeFunction<Uint32 Function(Uint32)>>('IOIteratorNext')
    .asFunction();

final int Function(int) objectRelease = _iokit
    .lookup<NativeFunction<Int32 Function(Uint32)>>('IOObjectRelease')
    .asFunction();

/// Handle +1 (lending a handle out of an enumeration callback — the
/// iterator releases the original right after).
final int Function(int) objectRetain = _iokit
    .lookup<NativeFunction<Int32 Function(Uint32)>>('IOObjectRetain')
    .asFunction();

final int Function(int, Pointer<Utf8>) objectConformsTo = _iokit
    .lookup<NativeFunction<Int32 Function(Uint32, Pointer<Utf8>)>>(
      'IOObjectConformsTo',
    )
    .asFunction();

final int Function(int, Pointer<Uint64>) getRegistryEntryID = _iokit
    .lookup<NativeFunction<Int32 Function(Uint32, Pointer<Uint64>)>>(
      'IORegistryEntryGetRegistryEntryID',
    )
    .asFunction();

/// options = IOOptionBits (UInt32); handles are UInt32 (io_object_t is
/// an unsigned mach_port_t).
final int Function(int, Pointer<Pointer<Void>>, Pointer<Void>, int)
createCFProperties = _iokit
    .lookup<
      NativeFunction<
        Int32 Function(Uint32, Pointer<Pointer<Void>>, Pointer<Void>, Uint32)
      >
    >('IORegistryEntryCreateCFProperties')
    .asFunction();

final int Function(int, Pointer<Utf8>, Pointer<Uint32>) getChildIterator =
    _iokit
        .lookup<
          NativeFunction<Int32 Function(Uint32, Pointer<Utf8>, Pointer<Uint32>)>
        >('IORegistryEntryGetChildIterator')
        .asFunction();

/// Out-param = io_registry_entry_t (UInt32, same as the iterator
/// out-params).
final int Function(int, Pointer<Utf8>, Pointer<Uint32>) getParentEntry = _iokit
    .lookup<
      NativeFunction<Int32 Function(Uint32, Pointer<Utf8>, Pointer<Uint32>)>
    >('IORegistryEntryGetParentEntry')
    .asFunction();

/// Recursively searches the parent chain for a property (options=0x3 =
/// kIORegistryIterateParents|Recursively). **The key is a CFStringRef**
/// (an opaque CF object — build it with `stringCreateWithCString`;
/// passing raw C-string bytes is a SEGV); the plane is an io_string_t
/// (raw C string). A hit returns a CF value (**caller CFReleases**);
/// a miss/failure = nullptr.
final Pointer<Void> Function(
  int,
  Pointer<Utf8>,
  Pointer<Void>,
  Pointer<Void>,
  int,
)
registryEntrySearchCFProperty = _iokit
    .lookup<
      NativeFunction<
        Pointer<Void> Function(
          Uint32,
          Pointer<Utf8>,
          Pointer<Void>,
          Pointer<Void>,
          Uint32,
        )
      >
    >('IORegistryEntrySearchCFProperty')
    .asFunction();

final int Function(
  int,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Pointer<Pointer<NativeType>>>,
  Pointer<Int32>,
)
createPlugInInterfaceForService = _iokit
    .lookup<
      NativeFunction<
        Int32 Function(
          Uint32,
          Pointer<Void>,
          Pointer<Void>,
          Pointer<Pointer<Pointer<NativeType>>>,
          Pointer<Int32>,
        )
      >
    >('IOCreatePlugInInterfaceForService')
    .asFunction();

// -- CoreFoundation ----------------------------------------------------------

final void Function(Pointer<Void>) cfRelease = _cf
    .lookup<NativeFunction<Void Function(Pointer<Void>)>>('CFRelease')
    .asFunction();

final Pointer<Void> Function(Pointer<Void>, Pointer<Void>) dictGetValue = _cf
    .lookup<
      NativeFunction<Pointer<Void> Function(Pointer<Void>, Pointer<Void>)>
    >('CFDictionaryGetValue')
    .asFunction();

/// Returns Boolean (UInt8, matching the C prototype).
final int Function(Pointer<Void>, int, Pointer<Void>) numberGetValue = _cf
    .lookup<
      NativeFunction<Uint8 Function(Pointer<Void>, Uint32, Pointer<Void>)>
    >('CFNumberGetValue')
    .asFunction();

/// Same as [numberGetValue] — returns Boolean (UInt8).
final int Function(Pointer<Void>, Pointer<Utf8>, int, int) stringGetCString =
    _cf
        .lookup<
          NativeFunction<
            Uint8 Function(Pointer<Void>, Pointer<Utf8>, Int64, Uint32)
          >
        >('CFStringGetCString')
        .asFunction();

/// CFStringGetLength — the UTF-16 code-unit count (CFIndex = Int64).
final int Function(Pointer<Void>) stringGetLength = _cf
    .lookup<NativeFunction<Int64 Function(Pointer<Void>)>>('CFStringGetLength')
    .asFunction();

final Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, int)
stringCreateWithCString = _cf
    .lookup<
      NativeFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Uint32)
      >
    >('CFStringCreateWithCString')
    .asFunction();

final int Function(Pointer<Void>) cfGetTypeID = _cf
    .lookup<NativeFunction<UintPtr Function(Pointer<Void>)>>('CFGetTypeID')
    .asFunction();

// -- CFRunLoop (event pump: helper isolate + bounded-slice loop) --

/// kCFRunLoopDefaultMode (a CFStringRef global; the slice-loop mode
/// argument — commonModes is a mode **set** and is not a valid
/// RunInMode mode argument).
final Pointer<Void> kCFRunLoopDefaultMode = _cf
    .lookup<Pointer<Void>>('kCFRunLoopDefaultMode')
    .value;

/// `CFRunLoopRunInMode` results (`CFRunLoopRunResult`, SInt32; four
/// states per CFRunLoop.h) — consumers dispatch on these constants.
const int kCFRunLoopRunFinished = 1;

/// Stopped by `CFRunLoopStop` (the cross-thread quench main channel
/// or the stop source's self-stop callout) — the slice loop's exit
/// signal.
const int kCFRunLoopRunStopped = 2;

/// Slice timed out (0.1s per slice — the loop continues).
const int kCFRunLoopRunTimedOut = 3;

/// Returned after handling a source (only with
/// returnAfterSourceHandled=true; the slice loop passes false and
/// never sees this).
const int kCFRunLoopRunHandledSource = 4;

/// CFRunLoopRunInMode(mode, seconds, returnAfterSourceHandled) —
/// **three arguments, no run loop parameter** (slices the current
/// thread's loop; the pump's slice-loop carrier).
final int Function(Pointer<Void>, double, int) cfRunLoopRunInMode = _cf
    .lookup<NativeFunction<Int32 Function(Pointer<Void>, Double, Int32)>>(
      'CFRunLoopRunInMode',
    )
    .asFunction();

final Pointer<Void> Function() cfRunLoopGetCurrent = _cf
    .lookup<NativeFunction<Pointer<Void> Function()>>('CFRunLoopGetCurrent')
    .asFunction();

final void Function() cfRunLoopRun = _cf
    .lookup<NativeFunction<Void Function()>>('CFRunLoopRun')
    .asFunction();

/// Cross-thread legal (and the wakeable channel for quenching) — used
/// only on the teardown path.
final void Function(Pointer<Void>) cfRunLoopStop = _cf
    .lookup<NativeFunction<Void Function(Pointer<Void>)>>('CFRunLoopStop')
    .asFunction();

/// Adds a source to a (possibly other-thread-running) run loop — the
/// standard cross-thread registration path (the loop locks internally
/// and wakes to rescan its sources).
final void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
cfRunLoopAddSource = _cf
    .lookup<
      NativeFunction<Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)>
    >('CFRunLoopAddSource')
    .asFunction();

final void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
cfRunLoopRemoveSource = _cf
    .lookup<
      NativeFunction<Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)>
    >('CFRunLoopRemoveSource')
    .asFunction();

/// kCFRunLoopCommonModes (a CFStringRef global; symbol address as
/// value slot, same technique as [_systemAllocator]).
final Pointer<Void> kCFRunLoopCommonModes = _cf
    .lookup<Pointer<Void>>('kCFRunLoopCommonModes')
    .value;

// -- libSystem (real sleeping for retry back-offs, no busy-wait) --

final DynamicLibrary _libSystem = DynamicLibrary.open(
  '/usr/lib/libSystem.dylib',
);

/// `usleep(useconds_t)` — a real blocking sleep (zero CPU spin; the
/// return value has no consumer in a retry-interval context). Caller:
/// [sleepMillis].
final void Function(int us) usleepUs = _libSystem
    .lookup<NativeFunction<Void Function(Uint32)>>('usleep')
    .asFunction();

/// NoResources retry back-off (a real FFI sleep). Blocks the
/// **calling thread** — a synchronous-FFI freeze like any other, which
/// is why the open chain (this retry included) runs on the
/// control-plane helper isolate: the freeze hits only the helper
/// thread. The path is rare (≤5 × 1ms).
void sleepMillis(int ms) => usleepUs(ms * 1000);

// -- CFRunLoopSource stop channel (quench backstop + keep-alive) --
//    The pump's dedicated stop source: ① the fired flag set by
//    `CFRunLoopSourceSignal` lives on the source object and survives
//    run start — closing the incubation window where a pre-run
//    CFRunLoopStop is swallowed by the per-run flag reset; ② a live
//    source keeps the loop non-empty (a loop with zero sources/timers
//    exits immediately).

/// `CFRunLoopSourceContext` (version 0) — field order per
/// CFRunLoop.h; the pump allocates it zeroed (info=null, callbacks
/// null) and only fills [.perform] (the callout).
final class CFRunLoopSourceContext extends Struct {
  @Int64()
  external int version;

  external Pointer<Void> info;

  external Pointer<NativeFunction<Pointer<Void> Function(Pointer<Void>)>>
  retain;

  external Pointer<NativeFunction<Void Function(Pointer<Void>)>> release;

  external Pointer<NativeFunction<Pointer<Utf8> Function(Pointer<Void>)>>
  copyDescription;

  external Pointer<NativeFunction<Uint8 Function(Pointer<Void>, Pointer<Void>)>>
  equal;

  external Pointer<NativeFunction<UintPtr Function(Pointer<Void>)>> hash;

  external Pointer<
    NativeFunction<Void Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>)>
  >
  schedule;

  external Pointer<
    NativeFunction<Void Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>)>
  >
  cancel;

  /// perform = `void (*)(void* info)` — the callout when the source
  /// fires.
  external Pointer<NativeFunction<Void Function(Pointer<Void>)>> perform;
}

/// `CFRunLoopSourceCreate(allocator, order, context)` — returns +1
/// (CF creation rule); attaching adds the loop's +1; teardown order =
/// Remove + Release the owned reference.
final Pointer<Void> Function(
  Pointer<Void>,
  int,
  Pointer<CFRunLoopSourceContext>,
)
cfRunLoopSourceCreate = _cf
    .lookup<
      NativeFunction<
        Pointer<Void> Function(
          Pointer<Void>,
          Int64,
          Pointer<CFRunLoopSourceContext>,
        )
      >
    >('CFRunLoopSourceCreate')
    .asFunction();

/// `CFRunLoopSourceSignal(source)` — sets the source's fired flag
/// (object state, **not reset when a run starts**, unlike
/// CFRunLoopStop's per-run flag). Cross-thread legal (the signal +
/// wake pair, as in libusb's darwin backend).
final void Function(Pointer<Void>) cfRunLoopSourceSignal = _cf
    .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
      'CFRunLoopSourceSignal',
    )
    .asFunction();

/// `CFRunLoopWakeUp(rl)` — wakes a blocked run loop (paired with
/// Signal so it rescans its sources).
final void Function(Pointer<Void>) cfRunLoopWakeUp = _cf
    .lookup<NativeFunction<Void Function(Pointer<Void>)>>('CFRunLoopWakeUp')
    .asFunction();

// -- IONotificationPort (hotplug double registration:
//    kIOFirstMatchNotification + kIOTerminatedNotification) --

/// `IOServiceMatchingNotificationHandler`: `void (*)(void* refcon,
/// io_iterator_t iterator)` — fires on the notification port's run
/// loop thread (this library's pump isolate, via an isolateLocal
/// same-thread re-entry).
typedef IoServiceMatchingCallbackNative = Void Function(Pointer<Void>, Uint32);

final Pointer<Void> Function(int) ioNotificationPortCreate = _iokit
    .lookup<NativeFunction<Pointer<Void> Function(Uint32)>>(
      'IONotificationPortCreate',
    )
    .asFunction();

final void Function(Pointer<Void>) ioNotificationPortDestroy = _iokit
    .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
      'IONotificationPortDestroy',
    )
    .asFunction();

/// Get rule (**no** CFRelease — the source belongs to the port and is
/// released by Destroy).
final Pointer<Void> Function(Pointer<Void>) ioNotificationPortGetRunLoopSource =
    _iokit
        .lookup<NativeFunction<Pointer<Void> Function(Pointer<Void>)>>(
          'IONotificationPortGetRunLoopSource',
        )
        .asFunction();

/// `IOServiceAddMatchingNotification(port, notificationType, matching,
/// callback, refcon, &notification)` — the dictionary reference is
/// consumed (CF_RELEASES_ARGUMENT); the returned iterator is +1
/// (IOObjectRelease). **Only a drained iterator arms later events**
/// (stated in IOKitLib.h).
final int Function(
  Pointer<Void>,
  Pointer<Utf8>,
  Pointer<Void>,
  Pointer<NativeFunction<IoServiceMatchingCallbackNative>>,
  Pointer<Void>,
  Pointer<Uint32>,
)
ioServiceAddMatchingNotification = _iokit
    .lookup<
      NativeFunction<
        Int32 Function(
          Pointer<Void>,
          Pointer<Utf8>,
          Pointer<Void>,
          Pointer<NativeFunction<IoServiceMatchingCallbackNative>>,
          Pointer<Void>,
          Pointer<Uint32>,
        )
      >
    >('IOServiceAddMatchingNotification')
    .asFunction();

/// `kIOFirstMatchNotification` (an IOKitKeys.h `#define` literal — no
/// exported symbol to look up, so it lives as a top-level native
/// string). Fires when the first match completes (the enumeration view
/// is readable).
final Pointer<Utf8> kIOFirstMatchNotification = 'IOServiceFirstMatch'
    .toNativeUtf8();

/// `kIOTerminatedNotification` (an IOKitKeys.h `#define` literal —
/// `"IOServiceTerminate"`, **not** `…Terminated`; the SDK spells it so).
final Pointer<Utf8> kIOTerminatedNotification = 'IOServiceTerminate'
    .toNativeUtf8();

// -- TypeID family: CFTypeID = UInt64 (uniformly UintPtr here);
//    dataGetLength's CFIndex stays IntPtr (signed). --

final int Function() cfNumberGetTypeID = _cf
    .lookup<NativeFunction<UintPtr Function()>>('CFNumberGetTypeID')
    .asFunction();

/// CFData trio — the controller `name` property is CFData ASCII with
/// a trailing NUL (strip the NUL to get the string).
final int Function() cfDataGetTypeID = _cf
    .lookup<NativeFunction<UintPtr Function()>>('CFDataGetTypeID')
    .asFunction();

final int Function(Pointer<Void>) dataGetLength = _cf
    .lookup<NativeFunction<IntPtr Function(Pointer<Void>)>>('CFDataGetLength')
    .asFunction();

final Pointer<Uint8> Function(Pointer<Void>) dataGetBytePtr = _cf
    .lookup<NativeFunction<Pointer<Uint8> Function(Pointer<Void>)>>(
      'CFDataGetBytePtr',
    )
    .asFunction();

final int Function() cfStringGetTypeID = _cf
    .lookup<NativeFunction<UintPtr Function()>>('CFStringGetTypeID')
    .asFunction();

final Pointer<Void> Function(
  Pointer<Void>,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
  int,
)
cfUuidGetConstantWithBytes = _cf
    .lookup<
      NativeFunction<
        Pointer<Void> Function(
          Pointer<Void>,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
          Uint8,
        )
      >
    >('CFUUIDGetConstantUUIDWithBytes')
    .asFunction();

/// kCFAllocatorSystemDefault (a CF global variable: the symbol address
/// is the value slot). Degrades to NULL if unresolvable — the
/// Get-constant family returns singletons, the allocator takes no
/// part.
final Pointer<Void> _systemAllocator = _lookupSystemAllocator();

Pointer<Void> _lookupSystemAllocator() {
  try {
    // A CFAllocatorRef global: lookup<Pointer<Void>> yields a pointer
    // to the slot, .value its content.
    return _cf.lookup<Pointer<Void>>('kCFAllocatorSystemDefault').value;
  } on ArgumentError {
    return nullptr;
  }
}

Pointer<Void> _getConstantUuidWithBytes(
  Pointer<Void> allocator,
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
) => cfUuidGetConstantWithBytes(
  allocator,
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
);

// ---------------------------------------------------------------------------
// DUSB_TRACE_VTABLE tracing (a macOS-backend debug facility, not part
// of the public API).
// ---------------------------------------------------------------------------

/// Enabled by the environment variable `DUSB_TRACE_VTABLE=1`.
final bool traceVtableEnabled =
    Platform.environment['DUSB_TRACE_VTABLE'] == '1';

/// Traces and performs one vtable slot call. Output looks like
/// `IOKit: IOUSBDeviceStruct650[slot 21] GetConfigurationDescriptorPtr(0x…)`.
T traceVtable<T>(
  String interface,
  int slot,
  String method,
  Pointer<Void> self,
  T Function() call,
) {
  if (!traceVtableEnabled) return call();
  stderr.writeln(
    'IOKit: $interface[slot $slot] $method'
    '(0x${self.address.toRadixString(16)})',
  );
  return call();
}

// ---------------------------------------------------------------------------
// COM interface wrappers (call side: vtable[self slot](self, args…)).
// ---------------------------------------------------------------------------

/// An `IOCFPlugInInterface` instance — used only to QueryInterface
/// for the target interface and Release right after.
final class CFPlugIn {
  CFPlugIn._(this._self);

  final Pointer<Pointer<IOCFPlugInInterfaceStruct>> _self;

  /// The output of IOCreatePlugInInterfaceForService
  /// (`IOCFPlugInInterface **`).
  factory CFPlugIn.fromRaw(Pointer<Pointer<NativeType>> raw) =>
      CFPlugIn._(raw.cast());

  /// QueryInterface for the target interface; the output is +1 (the
  /// caller owes the Release). [uuid] is the 16-byte interface ID;
  /// returns the untyped instance pointer for the caller to cast.
  Pointer<NativeType> queryInterface(List<int> uuid) {
    final iid = calloc<CFUUIDBytes>();
    final out = calloc<Pointer<NativeType>>();
    try {
      for (var i = 0; i < 16; i++) {
        iid.ref.bytes[i] = uuid[i];
      }
      final kr = traceVtable(
        'IOCFPlugInInterface',
        1,
        'QueryInterface',
        _self.cast(),
        () => _queryInterface(_self.cast(), iid.ref, out.cast()),
      );
      if (kr != kIOReturnSuccess || out.value == nullptr) {
        throw StateError(
          'dusb: QueryInterface failed (0x${kr.toRadixString(16)}) — '
          'Apple documents it as never failing (nusb null-checks alike)',
        );
      }
      return out.value;
    } finally {
      calloc.free(iid);
      calloc.free(out);
    }
  }

  /// The plugin's own Release (dropped right after the exchange).
  void release() {
    traceVtable(
      'IOCFPlugInInterface',
      3,
      'Release',
      _self.cast(),
      () => _release(_self.cast()),
    );
  }

  late final int Function(Pointer<Void>, CFUUIDBytes, Pointer<Pointer<Void>>)
  _queryInterface = _self.value.ref.QueryInterface.asFunction();

  late final int Function(Pointer<Void>) _release = _self.value.ref.Release
      .asFunction();
}

/// An `IOUSBDeviceInterface650` instance — the carrier for open /
/// descriptor reads / ep0.
final class UsbDevice650 {
  UsbDevice650._(this._self);

  /// The instance (`IOUSBDeviceStruct650 **` — points at the vtable
  /// pointer slot).
  final Pointer<Pointer<IOUSBDeviceStruct650>> _self;

  factory UsbDevice650.fromRaw(Pointer<NativeType> raw) =>
      UsbDevice650._(raw.cast());

  Pointer<Void> get _voidSelf => _self.cast();

  /// The instance's raw address (crosses isolates as an int; the
  /// helper rebuilds via `fromRaw(fromAddress(…))`).
  int get rawAddress => _self.address;

  static const _iface = 'IOUSBDeviceStruct650';

  // Vtable slot functions (one lazy conversion each).
  late final int Function(Pointer<Void>) _open = _self.value.ref.USBDeviceOpen
      .asFunction();
  late final int Function(Pointer<Void>) _close = _self.value.ref.USBDeviceClose
      .asFunction();
  late final int Function(
    Pointer<Void>,
    int,
    Pointer<Pointer<IOUsbConfigurationDescriptorStruct>>,
  )
  _getConfigDescriptorPtr = _self.value.ref.GetConfigurationDescriptorPtr
      .asFunction();
  late final int Function(
    Pointer<Void>,
    Pointer<IOUsbDevRequestTO>,
    Pointer<NativeFunction<IoAsyncCallback1Native>>,
    Pointer<Void>,
  )
  _deviceRequestAsyncTO = _self.value.ref.DeviceRequestAsyncTO.asFunction();
  late final int Function(Pointer<Void>) _abortPipeZero = _self
      .value
      .ref
      .USBDeviceAbortPipeZero
      .asFunction();
  late final int Function(Pointer<Void>, Pointer<Pointer<Void>>)
  _createDeviceAsyncEventSource = _self.value.ref.CreateDeviceAsyncEventSource
      .asFunction();
  late final int Function(Pointer<Void>) _release = _self.value.ref.Release
      .asFunction();

  /// USBDeviceOpen (slot 8) — exclusive open; failures (ExclusiveAccess
  /// etc.) are the caller's to degrade or report.
  int usbDeviceOpen() => traceVtable(
    _iface,
    8,
    'USBDeviceOpen',
    _voidSelf,
    () => _open(_voidSelf),
  );

  /// USBDeviceClose (slot 9) — a failure after unplug is ignorable.
  int usbDeviceClose() => traceVtable(
    _iface,
    9,
    'USBDeviceClose',
    _voidSelf,
    () => _close(_voidSelf),
  );

  /// SetConfiguration (slot 23) — selects a configuration (`0` =
  /// unconfigure). Preconditions and completion-code mapping live in
  /// the device handle; this wrapper only passes the IOReturn
  /// through.
  int setConfiguration(int configurationValue) => traceVtable(
    _iface,
    23,
    'SetConfiguration',
    _voidSelf,
    () => _setConfiguration(_voidSelf, configurationValue),
  );

  /// GetConfiguration (slot 22) — a kernel-maintained **cache read** of
  /// the current configuration value (no ep0 IO; the device need not
  /// be exclusively open). Returns (IOReturn, value); the value is
  /// meaningless on failure.
  (int, int) getConfiguration() {
    final out = calloc<Uint8>();
    try {
      final kr = traceVtable(
        _iface,
        22,
        'GetConfiguration',
        _voidSelf,
        () => _getConfiguration(_voidSelf, out),
      );
      return (kr, kr == kIOReturnSuccess ? out.value : 0);
    } finally {
      calloc.free(out);
    }
  }

  /// GetNumberOfConfigurations (slot 19) — a cached count read
  /// (the single-configuration criterion for the guess fallback).
  /// Returns (IOReturn, count).
  (int, int) getNumberOfConfigurations() {
    final out = calloc<Uint8>();
    try {
      final kr = traceVtable(
        _iface,
        19,
        'GetNumberOfConfigurations',
        _voidSelf,
        () => _getNumberOfConfigurations(_voidSelf, out),
      );
      return (kr, kr == kIOReturnSuccess ? out.value : 0);
    } finally {
      calloc.free(out);
    }
  }

  /// USBDeviceReEnumerate (slot 37) — port reset + re-enumeration
  /// (terminate+rematch: the device object is destroyed and rebuilt —
  /// the source of the event pair). `ResetDevice` (slot 25) has been a
  /// no-op since macOS 10.11.
  int reEnumerate() => traceVtable(
    _iface,
    37,
    'USBDeviceReEnumerate',
    _voidSelf,
    () => _reEnumerate(_voidSelf, 0),
  );

  /// GetConfigurationDescriptorPtr (slot 21) — the kernel-cache blob
  /// (wTotalLength bytes), copied out as owned bytes (the blob memory
  /// belongs to the kernel — never aliased). Failure returns
  /// (IOReturn, null); exception mapping is the caller's.
  (int, Uint8List?) copyConfigurationBlob(int configIndex) {
    final ptr = calloc<Pointer<IOUsbConfigurationDescriptorStruct>>();
    try {
      final kr = traceVtable(
        _iface,
        21,
        'GetConfigurationDescriptorPtr',
        _voidSelf,
        () => _getConfigDescriptorPtr(_voidSelf, configIndex, ptr),
      );
      if (kr != kIOReturnSuccess || ptr.value == nullptr) {
        return (kr, null);
      }
      final desc = ptr.value;
      final length = desc.ref.wTotalLength;
      return (kr, Uint8List.fromList(desc.cast<Uint8>().asTypedList(length)));
    } finally {
      calloc.free(ptr);
    }
  }

  /// DeviceRequestAsyncTO (slot 31) — the ep0 async control transfer.
  ///
  /// The completion callback is the same [IoAsyncCallback1Native]
  /// family as Read·WritePipeAsync: `arg0` = wLenDone, the actual byte
  /// count (matching nusb's transfer_callback and libusb's
  /// darwin_async_io_callback). The req struct may be freed once the
  /// submit returns (the kernel copies the request); [data] stays with
  /// the caller until completion (IN: kernel DMA writes back).
  ///
  /// [timeoutMs] fills both timeout fields, 0 = never. Returns
  /// IOReturn — a non-Success is settled in place by the caller.
  int deviceRequestAsyncTO({
    required int bmRequestType,
    required int bRequest,
    required int wValue,
    required int wIndex,
    required int wLength,
    required Pointer<Uint8> data,
    int timeoutMs = 0,
    required Pointer<NativeFunction<IoAsyncCallback1Native>> callback,
    required Pointer<Void> refcon,
  }) {
    final reqPtr = calloc<IOUsbDevRequestTO>();
    try {
      reqPtr.ref
        ..bmRequestType = bmRequestType
        ..bRequest = bRequest
        ..wValue = wValue
        ..wIndex = wIndex
        ..wLength = wLength
        ..pData = data
        ..wLenDone = 0
        ..noDataTimeout = timeoutMs
        ..completionTimeout = timeoutMs;
      return traceVtable(
        _iface,
        31,
        'DeviceRequestAsyncTO',
        _voidSelf,
        () => _deviceRequestAsyncTO(_voidSelf, reqPtr, callback, refcon),
      );
    } finally {
      calloc.free(reqPtr);
    }
  }

  /// USBDeviceAbortPipeZero (slot 33) — the ep0 whole-pipe cancel
  /// (close-teardown step 1): in-flight transfers each call back with
  /// `kIOReturnAborted` via the device event source. The IOKit
  /// AbortPipe family retires synchronously — kernel-side access to
  /// user buffers has stopped when the call returns (the completion
  /// **delivery** may still lag a couple of ms through the pump slice).
  int usbDeviceAbortPipeZero() => traceVtable(
    _iface,
    33,
    'USBDeviceAbortPipeZero',
    _voidSelf,
    () => _abortPipeZero(_voidSelf),
  );

  /// CreateDeviceAsyncEventSource (slot 4) — the device-level async
  /// completion event source (+1 to the caller; the detacher does
  /// `CFRunLoopRemoveSource` + `CFRelease`).
  int createDeviceAsyncEventSource(Pointer<Pointer<Void>> sourceOut) =>
      traceVtable(
        _iface,
        4,
        'CreateDeviceAsyncEventSource',
        _voidSelf,
        () => _createDeviceAsyncEventSource(_voidSelf, sourceOut),
      );

  /// Release (slot 3) — returns the instance reference (at dispose).
  void release() =>
      traceVtable(_iface, 3, 'Release', _voidSelf, () => _release(_voidSelf));

  late final int Function(
    Pointer<Void>,
    Pointer<IOUsbFindInterfaceRequest>,
    Pointer<Uint32>,
  )
  _createInterfaceIterator = _self.value.ref.CreateInterfaceIterator
      .asFunction();
  late final int Function(Pointer<Void>, int) _setConfiguration = _self
      .value
      .ref
      .SetConfiguration
      .asFunction();
  late final int Function(Pointer<Void>, Pointer<Uint8>) _getConfiguration =
      _self.value.ref.GetConfiguration.asFunction();
  late final int Function(Pointer<Void>, Pointer<Uint8>)
  _getNumberOfConfigurations = _self.value.ref.GetNumberOfConfigurations
      .asFunction();
  late final int Function(Pointer<Void>, int) _reEnumerate = _self
      .value
      .ref
      .USBDeviceReEnumerate
      .asFunction();

  /// CreateInterfaceIterator (slot 28) — an all-DontCare request
  /// enumerates every interface service of the device's current
  /// configuration. Returns an iterator handle: walk it with
  /// `iteratorNext` (each item +1, released via `objectRelease`), then
  /// release the iterator itself.
  int createInterfaceIterator() {
    final req = calloc<IOUsbFindInterfaceRequest>()
      ..ref.bInterfaceClass = kIOUSBFindInterfaceDontCare
      ..ref.bInterfaceSubClass = kIOUSBFindInterfaceDontCare
      ..ref.bInterfaceProtocol = kIOUSBFindInterfaceDontCare
      ..ref.bAlternateSetting = kIOUSBFindInterfaceDontCare;
    final iter = calloc<Uint32>();
    try {
      final kr = traceVtable(
        _iface,
        28,
        'CreateInterfaceIterator',
        _voidSelf,
        () => _createInterfaceIterator(_voidSelf, req, iter),
      );
      if (kr != kIOReturnSuccess) {
        throw StateError(
          'CreateInterfaceIterator -> 0x${kr.toRadixString(16)}',
        );
      }
      return iter.value;
    } finally {
      calloc.free(req);
      calloc.free(iter);
    }
  }
}

/// An `IOUSBInterfaceInterface700` instance — the carrier for claim
/// and the subsequent transfer face.
final class UsbInterface700 {
  UsbInterface700._(this._self);

  /// The instance (`IOUSBInterfaceStruct700 **` — points at the
  /// vtable pointer slot).
  final Pointer<Pointer<IOUSBInterfaceStruct700>> _self;

  factory UsbInterface700.fromRaw(Pointer<NativeType> raw) =>
      UsbInterface700._(raw.cast());

  Pointer<Void> get _voidSelf => _self.cast();

  /// The instance's raw address (crosses isolates as an int).
  int get rawAddress => _self.address;

  static const _iface = 'IOUSBInterfaceStruct700';

  late final int Function(Pointer<Void>) _open = _self
      .value
      .ref
      .USBInterfaceOpen
      .asFunction();
  late final int Function(Pointer<Void>) _close = _self
      .value
      .ref
      .USBInterfaceClose
      .asFunction();
  late final int Function(Pointer<Void>) _release = _self.value.ref.Release
      .asFunction();
  late final int Function(Pointer<Void>, Pointer<Uint8>) _getAlternateSetting =
      _self.value.ref.GetAlternateSetting.asFunction();
  late final int Function(Pointer<Void>, int) _setAlternateInterface = _self
      .value
      .ref
      .SetAlternateInterface
      .asFunction();

  /// USBInterfaceOpen (slot 8) — claim. `kIOReturnExclusiveAccess`
  /// means occupied (Busy mapping is the caller's); macOS has no
  /// kernel-detach concept (detachAndClaim == claim).
  int usbInterfaceOpen() => traceVtable(
    _iface,
    8,
    'USBInterfaceOpen',
    _voidSelf,
    () => _open(_voidSelf),
  );

  /// USBInterfaceClose (slot 9) — release; a failure after unplug is
  /// ignorable.
  int usbInterfaceClose() => traceVtable(
    _iface,
    9,
    'USBInterfaceClose',
    _voidSelf,
    () => _close(_voidSelf),
  );

  /// Release (slot 3) — returns the instance reference.
  void release() =>
      traceVtable(_iface, 3, 'Release', _voidSelf, () => _release(_voidSelf));

  /// GetAlternateSetting (slot 18) — reads the device-side current alt
  /// setting (callable without opening the interface; returns
  /// (IOReturn, alt)).
  (int, int) getAlternateSetting() {
    final out = calloc<Uint8>();
    try {
      final kr = traceVtable(
        _iface,
        18,
        'GetAlternateSetting',
        _voidSelf,
        () => _getAlternateSetting(_voidSelf, out),
      );
      return (kr, kr == kIOReturnSuccess ? out.value : 0);
    } finally {
      calloc.free(out);
    }
  }

  /// SetAlternateInterface (slot 22) — switches the alt setting (the
  /// interface **must be open**, i.e. after claim; internally the
  /// SET_INTERFACE control request).
  int setAlternateInterface(int alternateSetting) => traceVtable(
    _iface,
    22,
    'SetAlternateInterface',
    _voidSelf,
    () => _setAlternateInterface(_voidSelf, alternateSetting),
  );

  // ----- Pipe family -----

  late final int Function(Pointer<Void>, Pointer<Pointer<Void>>)
  _createInterfaceAsyncEventSource = _self
      .value
      .ref
      .CreateInterfaceAsyncEventSource
      .asFunction();
  late final int Function(Pointer<Void>, Pointer<Uint8>) _getNumEndpoints =
      _self.value.ref.GetNumEndpoints.asFunction();
  late final int Function(
    Pointer<Void>,
    int,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Pointer<Uint16>,
    Pointer<Uint8>,
  )
  _getPipeProperties = _self.value.ref.GetPipeProperties.asFunction();
  late final int Function(Pointer<Void>, int) _abortPipe = _self
      .value
      .ref
      .AbortPipe
      .asFunction();
  late final int Function(Pointer<Void>, int) _clearPipeStallBothEnds = _self
      .value
      .ref
      .ClearPipeStallBothEnds
      .asFunction();
  late final int Function(
    Pointer<Void>,
    int,
    Pointer<Uint8>,
    int,
    Pointer<NativeFunction<IoAsyncCallback1Native>>,
    Pointer<Void>,
  )
  _readPipeAsync = _self.value.ref.ReadPipeAsync.asFunction();
  late final int Function(
    Pointer<Void>,
    int,
    Pointer<Uint8>,
    int,
    Pointer<NativeFunction<IoAsyncCallback1Native>>,
    Pointer<Void>,
  )
  _writePipeAsync = _self.value.ref.WritePipeAsync.asFunction();
  late final int Function(
    Pointer<Void>,
    int,
    Pointer<Uint8>,
    int,
    int,
    int,
    Pointer<NativeFunction<IoAsyncCallback1Native>>,
    Pointer<Void>,
  )
  _readPipeAsyncTO = _self.value.ref.ReadPipeAsyncTO.asFunction();
  late final int Function(
    Pointer<Void>,
    int,
    Pointer<Uint8>,
    int,
    int,
    int,
    Pointer<NativeFunction<IoAsyncCallback1Native>>,
    Pointer<Void>,
  )
  _writePipeAsyncTO = _self.value.ref.WritePipeAsyncTO.asFunction();

  /// CreateInterfaceAsyncEventSource (slot 4) — the interface's async
  /// completion CFRunLoopSource (+1 to the caller). IO completion mach
  /// messages arrive at the source's port, and **the run loop thread
  /// running the source** (= the pump isolate) invokes the callbacks
  /// passed to the Read/WritePipeAsync family.
  int createInterfaceAsyncEventSource(Pointer<Pointer<Void>> sourceOut) =>
      traceVtable(
        _iface,
        4,
        'CreateInterfaceAsyncEventSource',
        _voidSelf,
        () => _createInterfaceAsyncEventSource(_voidSelf, sourceOut),
      );

  /// GetNumEndpoints (slot 19) — the current alt setting's pipe count
  /// (pipeRef 1..n; an alt switch renegotiates the pipe set — reread).
  (int, int) getNumEndpoints() {
    final out = calloc<Uint8>();
    try {
      final kr = traceVtable(
        _iface,
        19,
        'GetNumEndpoints',
        _voidSelf,
        () => _getNumEndpoints(_voidSelf, out),
      );
      return (kr, kr == kIOReturnSuccess ? out.value : 0);
    } finally {
      calloc.free(out);
    }
  }

  /// GetPipeProperties (slot 26) — pipe properties (the data source
  /// for endpoint mapping and TO-variant routing). Returns (kr,
  /// properties); the properties are all zero when kr != Success.
  (int, MacPipeProperties) getPipeProperties(int pipeRef) {
    final direction = calloc<Uint8>();
    final number = calloc<Uint8>();
    final type = calloc<Uint8>();
    final maxPacketSize = calloc<Uint16>();
    final interval = calloc<Uint8>();
    try {
      final kr = traceVtable(
        _iface,
        26,
        'GetPipeProperties',
        _voidSelf,
        () => _getPipeProperties(
          _voidSelf,
          pipeRef,
          direction,
          number,
          type,
          maxPacketSize,
          interval,
        ),
      );
      return (
        kr,
        MacPipeProperties(
          direction: direction.value,
          number: number.value,
          transferType: type.value,
          maxPacketSize: maxPacketSize.value,
          interval: interval.value,
        ),
      );
    } finally {
      calloc.free(direction);
      calloc.free(number);
      calloc.free(type);
      calloc.free(maxPacketSize);
      calloc.free(interval);
    }
  }

  /// AbortPipe (slot 28) — whole-pipe cancel (the `cancelAll` carrier:
  /// exactly whole-endpoint semantics; in-flight transfers each call
  /// back with `kIOReturnAborted`).
  int abortPipe(int pipeRef) => traceVtable(
    _iface,
    28,
    'AbortPipe',
    _voidSelf,
    () => _abortPipe(_voidSelf, pipeRef),
  );

  /// ClearPipeStallBothEnds (slot 45) — the `clearHalt` carrier: clears
  /// the pipe halt on both host and device ends and resets the data
  /// toggle (a dedicated platform primitive, not a bare
  /// CLEAR_FEATURE control request).
  int clearPipeStallBothEnds(int pipeRef) => traceVtable(
    _iface,
    45,
    'ClearPipeStallBothEnds',
    _voidSelf,
    () => _clearPipeStallBothEnds(_voidSelf, pipeRef),
  );

  /// ReadPipeAsync (slot 33) — bulk/interrupt IN async read (no
  /// timeout; kernel DMA writes [buffer] directly, completion via
  /// [callback], [refcon] = the registry key).
  int readPipeAsync(
    int pipeRef,
    Pointer<Uint8> buffer,
    int length,
    Pointer<NativeFunction<IoAsyncCallback1Native>> callback,
    Pointer<Void> refcon,
  ) => traceVtable(
    _iface,
    33,
    'ReadPipeAsync',
    _voidSelf,
    () => _readPipeAsync(_voidSelf, pipeRef, buffer, length, callback, refcon),
  );

  /// WritePipeAsync (slot 34) — async write; length = 0 is a ZLP
  /// (**must** be submitted async — a synchronous zero-length write
  /// never reaches the bus).
  int writePipeAsync(
    int pipeRef,
    Pointer<Uint8> buffer,
    int length,
    Pointer<NativeFunction<IoAsyncCallback1Native>> callback,
    Pointer<Void> refcon,
  ) => traceVtable(
    _iface,
    34,
    'WritePipeAsync',
    _voidSelf,
    () => _writePipeAsync(_voidSelf, pipeRef, buffer, length, callback, refcon),
  );

  /// ReadPipeAsyncTO (slot 41) — the bulk-only kernel-timeout variant
  /// (**ineffective for interrupt**). The noData/completion pair
  /// carries one value.
  int readPipeAsyncTO(
    int pipeRef,
    Pointer<Uint8> buffer,
    int length,
    int noDataTimeoutMs,
    int completionTimeoutMs,
    Pointer<NativeFunction<IoAsyncCallback1Native>> callback,
    Pointer<Void> refcon,
  ) => traceVtable(
    _iface,
    41,
    'ReadPipeAsyncTO',
    _voidSelf,
    () => _readPipeAsyncTO(
      _voidSelf,
      pipeRef,
      buffer,
      length,
      noDataTimeoutMs,
      completionTimeoutMs,
      callback,
      refcon,
    ),
  );

  /// WritePipeAsyncTO (slot 42) — the OUT TO variant (bulk-only, same
  /// as [readPipeAsyncTO]).
  int writePipeAsyncTO(
    int pipeRef,
    Pointer<Uint8> buffer,
    int length,
    int noDataTimeoutMs,
    int completionTimeoutMs,
    Pointer<NativeFunction<IoAsyncCallback1Native>> callback,
    Pointer<Void> refcon,
  ) => traceVtable(
    _iface,
    42,
    'WritePipeAsyncTO',
    _voidSelf,
    () => _writePipeAsyncTO(
      _voidSelf,
      pipeRef,
      buffer,
      length,
      noDataTimeoutMs,
      completionTimeoutMs,
      callback,
      refcon,
    ),
  );
}

/// A GetPipeProperties snapshot (IOUSBLib.h values: direction
/// [kUSBOut]/[kUSBIn], transferType [kUSBBulk]/[kUSBInterrupt]).
final class MacPipeProperties {
  const MacPipeProperties({
    required this.direction,
    required this.number,
    required this.transferType,
    required this.maxPacketSize,
    required this.interval,
  });

  final int direction;
  final int number;
  final int transferType;
  final int maxPacketSize;
  final int interval;

  /// Endpoint address (number | direction << 7) — isomorphic to the
  /// public descriptor's endpointAddress (the pipeRef table key).
  int get endpointAddress => number | (direction << 7);
}
