/// Library core: enumeration and queries on unopened devices.
///
/// The public [UsbDevice] is wired here: enumeration views come from
/// backend snapshots ([BackendDeviceInfo], pure data); the descriptor
/// tree is read as raw bytes through the backend's `getDescriptor`
/// during open and built by the platform-independent parser
/// (descriptors.dart) — the tree never appears on the backend
/// contract. The post-open handle chain (claim / two-level teardown /
/// endpoints) lives in handle.dart.
library;

import 'dart:async';

import 'backend.dart';
import 'bus.dart';
import 'descriptors.dart';
import 'device.dart';
import 'exceptions.dart';
import 'handle.dart';
import 'selector.dart';

/// Implementation of the public `listDevices()` (delegated from
/// dusb.dart).
///
/// Backend enumeration is a synchronous primitive (insufficient
/// permissions throw [UsbPermissionDeniedException]) — delivered here
/// as a Future error. Android refuses this face (device discovery
/// belongs to the app layer; [requestDeviceImpl] is covered via this
/// entry).
Future<List<UsbDevice>> listDevicesImpl() async {
  guardAndroidUnsupportedFace('listDevices()');
  final backend = ensureBackend();
  // Async backend-seam signature: the Windows enumeration body is
  // offloaded via Isolate.run.
  final infos = await backend.listDevices();
  return [for (final info in infos) deviceViewFor(backend, info)];
}

/// Library-internal: backend enumeration view → public device view
/// (also used to build hotplug events — `UsbDeviceConnected.device`
/// is shape-identical to the listDevices view).
///
/// The sealed switch dispatches the public platform views: the
/// runtime type of `listDevices()` elements / hotplug
/// `Connected.device` / `UsbLinuxBusInfo.rootHub` is the platform
/// subclass, so callers narrow with `is` to reach platform handle
/// faces.
UsbDevice deviceViewFor(UsbBackend backend, BackendDeviceInfo info) =>
    switch (info) {
      LinuxBackendDeviceInfo() => _LinuxDevice(backend, info),
      WindowsBackendDeviceInfo() => _WindowsDevice(backend, info),
      MacOSBackendDeviceInfo() => _MacosDevice(backend, info),
    };

/// Library-internal: backend identity → public id view (for building
/// `UsbDeviceDisconnected` — the event carries only the id; cached
/// lookups on old views keep working).
UsbDeviceId deviceIdView(BackendDeviceId id) => _DeviceId(id);

/// [UsbDeviceId] implementation: wraps the backend identity; equality
/// = same attach session (via [BackendDeviceId.nativeKey], the
/// publicly promised semantics).
final class _DeviceId extends UsbDeviceId {
  _DeviceId(this._id);

  final BackendDeviceId _id;

  @override
  List<int> get portChain => _id.portChain;

  @override
  bool operator ==(Object other) => other is _DeviceId && other._id == _id;

  @override
  int get hashCode => _id.hashCode;

  @override
  String toString() => 'UsbDeviceId(${portChain.join('.')})';
}

/// Enumeration device view: a read-only mapping of the backend
/// snapshot plus first-access direct reads from the lazy source.
/// Base class of the platform view implementations — the type
/// parameter is the platform snapshot subclass (platform fields
/// without casts).
class _Device<T extends BackendDeviceInfo> implements UsbDevice {
  _Device(this._backend, this._info);

  final UsbBackend _backend;
  final T _info;

  @override
  UsbDeviceId get id => _deviceId;
  late final _DeviceId _deviceId = _DeviceId(_info.id);

  @override
  int get deviceAddress => _info.deviceAddress;

  @override
  int get vendorId => _info.vendorId;

  @override
  int get productId => _info.productId;

  @override
  int get deviceClass => _info.deviceClass;

  @override
  int get deviceSubclass => _info.deviceSubclass;

  @override
  int get deviceProtocol => _info.deviceProtocol;

  @override
  int get usbVersion => _info.usbVersion;

  @override
  int get deviceVersion => _info.deviceVersion;

  @override
  UsbSpeed get speed => _info.speed;

  @override
  String? get busId => _info.busId;

  @override
  String? get driver => _info.driver;

  // Three fields, two data sources: a non-null snapshot value wins
  // (macOS / Linux OS caches and the Windows serial eager read — the
  // snapshot is authoritative); a null snapshot with a lazy source
  // available triggers one direct read, memoized including null (a
  // null fallback is never retried; confirmatory reads go through
  // query*String; the memoized value survives detach unchanged).

  @override
  String? get serialNumber => _info.serialNumber ?? _serialMemo.read();

  @override
  String? get manufacturer => _info.manufacturer ?? _manufacturerMemo.read();

  @override
  String? get product => _info.product;

  @override
  List<UsbInterfaceSummary> get interfaces => _info.interfaces.isNotEmpty
      ? _info.interfaces
      : _interfacesMemo.read() ?? const [];

  late final _LazyMemo<String> _serialMemo = _LazyMemo(
    () => _info.lazySource?.readSerialNumber(),
  );
  late final _LazyMemo<String> _manufacturerMemo = _LazyMemo(
    () => _info.lazySource?.readManufacturer(),
  );
  late final _LazyMemo<List<UsbInterfaceSummary>> _interfacesMemo = _LazyMemo(
    () => _info.lazySource?.readInterfaces(),
  );

  @override
  Future<String?> queryManufacturerString({Duration? timeout}) =>
      _queryIndexedString(
        (descriptor) => descriptor.manufacturerStringIndex,
        timeout: timeout,
      );

  @override
  Future<String?> queryProductString({Duration? timeout}) =>
      _queryIndexedString(
        (descriptor) => descriptor.productStringIndex,
        timeout: timeout,
      );

  @override
  Future<String?> querySerialNumberString({Duration? timeout}) =>
      _queryIndexedString(
        (descriptor) => descriptor.serialNumberStringIndex,
        timeout: timeout,
      );

  @override
  Future<String?> queryInterfaceString(
    int interfaceNumber, {
    Duration? timeout,
  }) => _queryInterfaceString(interfaceNumber, timeout: timeout);

  /// queryInterfaceString's typing funnel: NotFound family for
  /// absent states, the Unknown data bucket for malformed device
  /// data, null short-circuit for iInterface = 0:
  /// - active config 0 = unconfigured → NotFound (its own message,
  ///   distinct from "interface absent" — the state is decidable, so
  ///   split it);
  /// - mismatch (the read configuration descriptor's
  ///   bConfigurationValue ≠ the current value) → Unknown
  ///   (inconsistent device state);
  /// - interface number absent → NotFound; iInterface = 0 → null
  ///   with no IO (the short-circuit precedes any query IO);
  /// - a valid iInterface → the string-descriptor read (langid 0x0409
  ///   default);
  /// - malformed configuration / string descriptors → Unknown
  ///   (convenience-family wrapping, same bucket as open-chain
  ///   malformations). Read failures (STALL and the like) and
  ///   detach pass through, not into this bucket.
  ///
  /// Carriers: the backend seam's `getActiveConfigurationValue` +
  /// `getDescriptorFor` for both legs (config and string). [timeout]
  /// covers all three IO legs with the same value.
  Future<String?> _queryInterfaceString(
    int interfaceNumber, {
    Duration? timeout,
  }) async {
    final configValue = await _backend.getActiveConfigurationValue(
      _info.id,
      timeout: timeout,
    );
    if (configValue == 0) {
      throw UsbNotFoundException(
        'dusb: device unconfigured (active configuration 0) — no interface $interfaceNumber',
      );
    }
    late final UsbConfigurationDescriptor config;
    try {
      config = parseConfigurationDescriptor(
        await _backend.getDescriptorFor(
          _info.id,
          descriptorType: usbDescriptorTypeConfiguration,
          descriptorIndex: configValue - 1,
          timeout: timeout,
        ),
      );
    } on FormatException catch (e) {
      // Catch the whole leg (read + parse): the Linux backend's
      // two-stage config read also surfaces segment failures as
      // FormatException — device-side malformation either way. The
      // UsbException family (transfer outcomes) never lands here.
      throw UsbUnknownException(
        'dusb: malformed configuration descriptor; interface string query failed — $e',
      );
    }
    if (config.configurationValue != configValue) {
      throw UsbUnknownException(
        'dusb: active config value $configValue mismatches the '
        'configuration descriptor bConfigurationValue '
        '${config.configurationValue} (inconsistent device state)',
      );
    }
    for (final iface in config.interfaces) {
      if (iface.interfaceNumber != interfaceNumber) continue;
      if (iface.stringIndex == 0) return null; // no interface string: no IO
      try {
        return parseStringDescriptor(
          await _backend.getDescriptorFor(
            _info.id,
            descriptorType: usbDescriptorTypeString,
            descriptorIndex: iface.stringIndex,
            language: 0x0409, // default LANGID (same as getStringDescriptor)
            timeout: timeout,
          ),
        );
      } on FormatException catch (e) {
        throw UsbUnknownException(
          'dusb: malformed string descriptor; interface string query failed — $e',
        );
      }
    }
    throw UsbNotFoundException(
      'dusb: active config (value $configValue) has no interface $interfaceNumber',
    );
  }

  /// The query*String triple-state funnel for unopened devices:
  /// - no string index (iXxx = 0) → null, **no query** (a cached
  ///   getter miss is not "device provides none" — the triple-state
  ///   decision order);
  /// - a valid index → read via the backend's `getDescriptorFor`
  ///   (macOS / Linux via a temporarily opened device-level ep0;
  ///   Windows via a parent-hub ioctl);
  /// - read failures (STALL and the like) pass through; detach during
  ///   the query → [UsbDisconnectedException] fallback;
  /// - malformed device / string descriptors → Unknown
  ///   (convenience-family wrapping, same bucket as the open chain).
  ///
  /// String indices are not on the enumeration snapshot — one device
  /// descriptor is read first (same carrier, no separate IO channel;
  /// [timeout] covers that prefix read), and a zero index
  /// short-circuits everything after it.
  Future<String?> _queryIndexedString(
    int Function(UsbDeviceDescriptor) indexPicker, {
    Duration? timeout,
  }) async {
    late final UsbDeviceDescriptor descriptor;
    try {
      descriptor = parseDeviceDescriptor(
        await _backend.getDescriptorFor(
          _info.id,
          descriptorType: usbDescriptorTypeDevice,
          descriptorIndex: 0,
          timeout: timeout,
        ),
      );
    } on FormatException catch (e) {
      throw UsbUnknownException(
        'dusb: malformed device descriptor; string query failed — $e',
      );
    }
    final stringIndex = indexPicker(descriptor);
    if (stringIndex == 0) return null; // no string index: no query
    try {
      return parseStringDescriptor(
        await _backend.getDescriptorFor(
          _info.id,
          descriptorType: usbDescriptorTypeString,
          descriptorIndex: stringIndex,
          language: 0x0409, // default LANGID (same as getStringDescriptor)
          timeout: timeout,
        ),
      );
    } on FormatException catch (e) {
      throw UsbUnknownException(
        'dusb: malformed string descriptor; string query failed — $e',
      );
    }
  }

  @override
  bool matches(UsbDeviceSelector selector) {
    // Non-null fields AND; strings use the best-effort getter
    // semantics (synchronous, null fallback not retried — null never
    // matches a non-null condition, no IO); the class triple hits
    // when the device level or any single interface level matches in
    // full.
    if (selector.vendorId != null && vendorId != selector.vendorId) {
      return false;
    }
    if (selector.productId != null && productId != selector.productId) {
      return false;
    }
    if (selector.serialNumber != null &&
        serialNumber != selector.serialNumber) {
      return false;
    }
    if (selector.klass != null ||
        selector.subclass != null ||
        selector.protocol != null) {
      // The triple activates as a whole (any non-null field
      // participates; klass being null is not a precondition); each
      // layer requires all non-null fields to hit — no cross-layer
      // mixing.
      var matched = _matchesClassTripleAt(
        selector,
        klass: deviceClass,
        subclass: deviceSubclass,
        protocol: deviceProtocol,
      );
      if (!matched) {
        // Device level missed → any interface level (composite
        // devices usually declare their class on an interface).
        for (final i in interfaces) {
          if (_matchesClassTripleAt(
            selector,
            klass: i.interfaceClass,
            subclass: i.interfaceSubclass,
            protocol: i.interfaceProtocol,
          )) {
            matched = true;
            break;
          }
        }
      }
      if (!matched) return false;
    }
    return true;
  }

  @override
  Future<UsbDeviceHandle> open() =>
      openBackendDevice(_backend, _info.id, speed: _info.speed);
}

/// Class-triple match at one layer: the selector's non-null
/// class/subclass/protocol fields must **all** hit on that layer's
/// values (absent fields unconstrain) — called once per layer
/// (device level / interface level).
bool _matchesClassTripleAt(
  UsbDeviceSelector selector, {
  required int klass,
  required int subclass,
  required int protocol,
}) {
  final k = selector.klass;
  final s = selector.subclass;
  final p = selector.protocol;
  return (k == null || k == klass) &&
      (s == null || s == subclass) &&
      (p == null || p == protocol);
}

/// Implementation of the public `requestDevice` (delegated from
/// dusb.dart): `listDevices` + first match (a pure convenience layer;
/// multiple selectors = OR, no match = null).
Future<UsbDevice?> requestDeviceImpl(List<UsbDeviceSelector> selectors) async {
  for (final device in await listDevicesImpl()) {
    for (final selector in selectors) {
      if (device.matches(selector)) return device;
    }
  }
  return null;
}

/// Implementation of the public `listBuses()` (delegated from
/// dusb.dart): backend sealed platform subclasses → public platform
/// subclasses (the Linux rootHub snapshot becomes a [UsbDevice] view
/// here — root hubs never enter `listDevices`, so this entry is their
/// only public window).
Future<List<UsbBusInfo>> listBusesImpl() async {
  guardAndroidUnsupportedFace('listBuses()');
  final backend = ensureBackend();
  return [
    for (final bus in backend.listBuses())
      switch (bus) {
        LinuxBackendBusInfo() => UsbLinuxBusInfo(
          busId: bus.busId,
          controllerType: bus.controllerType,
          driver: bus.driver,
          systemName: bus.systemName,
          sysfsPath: bus.sysfsPath,
          busnum: bus.busnum,
          rootHub: deviceViewFor(backend, bus.rootHub),
        ),
        WindowsBackendBusInfo() => UsbWindowsBusInfo(
          busId: bus.busId,
          controllerType: bus.controllerType,
          driver: bus.driver,
          systemName: bus.systemName,
          instanceId: bus.instanceId,
          parentInstanceId: bus.parentInstanceId,
          locationPaths: bus.locationPaths,
          devinst: bus.devinst,
        ),
        MacOSBackendBusInfo() => UsbMacosBusInfo(
          busId: bus.busId,
          controllerType: bus.controllerType,
          driver: bus.driver,
          systemName: bus.systemName,
          locationId: bus.locationId,
          registryEntryId: bus.registryEntryId,
          className: bus.className,
          providerClassName: bus.providerClassName,
          name: bus.name,
        ),
      },
  ];
}

/// First-access memo for lazy sources: a **single evaluation
/// including null** — the first result (null fallback included) is
/// remembered and never reread. The no-null-retry trade keeps the
/// snapshot-view getters' IO profile deterministic (at most one
/// direct read per field per view); confirmatory reads and error
/// typing go through `query*String` (a fresh query every time).
final class _LazyMemo<T extends Object> {
  _LazyMemo(this._read);

  final T? Function() _read;
  bool _done = false;
  T? _value;

  T? read() {
    if (!_done) {
      _done = true;
      _value = _read();
    }
    return _value;
  }
}

/// Linux platform device view: the runtime element type of
/// `listDevices()` / hotplug `Connected` events /
/// `UsbLinuxBusInfo.rootHub` on Linux hosts. The common face is
/// unchanged ([UsbDevice]); this type only adds the platform handle
/// surface (a reuse of enumeration-time data, zero extra IO).
abstract final class UsbLinuxDevice extends UsbDevice {
  /// Real sysfs path of the device directory (e.g.
  /// `/sys/devices/.../usb1/1-4.1`).
  String get sysfsPath;

  /// Numeric bus number (sysfs `busnum`, 1–255) — the numeric twin
  /// of the [UsbDevice.busId] zero-padded string.
  int get busnum;
}

/// [UsbLinuxDevice]'s view implementation (constructed at
/// [deviceViewFor]'s sealed switch; platform fields pass the backend
/// subclass snapshot straight through).
final class _LinuxDevice extends _Device<LinuxBackendDeviceInfo>
    implements UsbLinuxDevice {
  _LinuxDevice(super.backend, super.info);

  @override
  String get sysfsPath => _info.sysfsPath;

  @override
  int get busnum => _info.busnum;
}

/// Windows platform device view: the runtime element type of
/// `listDevices()` / hotplug `Connected` events on Windows hosts.
/// The common face is unchanged ([UsbDevice]); this type only adds
/// the platform handle surface (one µs-scale registry property read
/// for parentInstanceId; the rest reused from enumeration).
abstract final class UsbWindowsDevice extends UsbDevice {
  /// Device instance id (registry canonical form, e.g.
  /// `USB\VID_0951&PID_1666\...` — same value and casing as
  /// CM_Get_Device_IDW; same form and source as
  /// `UsbWindowsBusInfo.instanceId`).
  String get instanceId;

  /// Parent (hub) instance id (`DEVPKEY_Device_Parent`). null when
  /// the registry occasionally cannot provide it — never fabricated
  /// (the same don't-fabricate policy as [UsbDevice.busId]).
  String? get parentInstanceId;

  /// The device's raw `DEVPKEY_Device_LocationPaths` values (an
  /// empty list when the property is unavailable — the same property
  /// set [UsbDevice.busId] / portChain derive from).
  List<String> get locationPaths;
}

/// [UsbWindowsDevice]'s view implementation (same construction
/// point; snapshot fields passed through).
final class _WindowsDevice extends _Device<WindowsBackendDeviceInfo>
    implements UsbWindowsDevice {
  _WindowsDevice(super.backend, super.info);

  @override
  String get instanceId => _info.instanceId;

  @override
  String? get parentInstanceId => _info.parentInstanceId;

  @override
  List<String> get locationPaths => _info.locationPaths;
}

/// macOS platform device view: the runtime element type of
/// `listDevices()` / hotplug `Connected` events on macOS hosts. The
/// common face is unchanged ([UsbDevice]); this type only adds the
/// platform handle surface (enumeration reuse, zero extra IO).
abstract final class UsbMacosDevice extends UsbDevice {
  /// IOKit locationID (the portChain derivation source; busId = its
  /// top two hex digits).
  int get locationId;

  /// Registry entry ID (monotonic within a boot, never reused — the
  /// same value as the macOS lineage's [UsbDeviceId] nativeKey).
  int get registryEntryId;
}

/// [UsbMacosDevice]'s view implementation (same construction point;
/// snapshot fields passed through).
final class _MacosDevice extends _Device<MacOSBackendDeviceInfo>
    implements UsbMacosDevice {
  _MacosDevice(super.backend, super.info);

  @override
  int get locationId => _info.locationId;

  @override
  int get registryEntryId => _info.registryEntryId;
}
