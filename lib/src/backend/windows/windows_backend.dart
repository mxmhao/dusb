/// Windows backend — cfgmgr32 enumeration + parent-hub ioctl descriptor
/// reads. watch ≡ list: both enumerate the same dual-GUID interface key
/// set (device + hub classes, root hubs filtered by the root predicate).
library;

import 'dart:isolate';
import 'dart:typed_data';

import '../../backend.dart';
import '../../exceptions.dart';
import 'windows_device_handle.dart';
import 'windows_hotplug.dart';
import 'windows_hub.dart';
import 'windows_probe.dart';

/// Windows hookup for backend.dart's `_createPlatformBackend`.
UsbBackend createWindowsBackend() => WindowsBackend();

final class WindowsBackend implements UsbBackend {
  /// Active watch registrations (dispose tears them all down; stop is idempotent).
  final List<WindowsHotplugWatch> _watches = [];

  @override
  Future<List<BackendDeviceInfo>> listDevices() async {
    // Dual-GUID key set: external hubs register only HUB-class interfaces,
    // so a device-only list would miss them; root hubs are filtered by the
    // root predicate inside probe. The enumeration body runs in
    // Isolate.run (pure queries, sendable result graph).
    return Isolate.run(() {
      final out = <BackendDeviceInfo>[];
      for (final path in usbInterfacePaths()) {
        final info = probeUsbDevice(path);
        if (info != null) out.add(info);
      }
      return out;
    });
  }

  @override
  List<BackendBusInfo> listBuses() {
    // HUB interface list (root hubs register only HUB-class interfaces) →
    // root predicate filters out external hubs → [probeBus] assembles
    // (controller facts derive from the parent devnode). Pure CM queries,
    // no kernel-freeze surface — synchronous like listDevices.
    final out = <BackendBusInfo>[];
    for (final path in hubInterfacePaths()) {
      final bus = probeBus(path);
      if (bus != null) out.add(bus);
    }
    return out;
  }

  @override
  Future<Uint8List> getDescriptorFor(
    BackendDeviceId id, {
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout, // ignored (hub ioctl has no kernel timeout carrier)
  }) async {
    // nativeKey is the DevInst. A vanished devnode maps to
    // UsbDisconnectedException inside openParentHubConnection; the 0x0409
    // language fallback is shared with the handle side via
    // descriptorFromHub (single source of truth).
    return descriptorFromHub(
      id.nativeKey,
      descriptorType: descriptorType,
      descriptorIndex: descriptorIndex,
      language: language,
    );
  }

  @override
  Future<int> getActiveConfigurationValue(
    BackendDeviceId id, {
    Duration? timeout, // ignored (hub ioctl has no kernel timeout carrier)
  }) async {
    // Read connection info fresh from the parent hub — the snapshot value
    // captured at enumeration time can go stale, a live read is always
    // authoritative. Failures map to Disconnected as usual.
    final conn = openParentHubConnection(id.nativeKey);
    try {
      final info = conn.queryConnectionInfo();
      if (info == null) {
        throw UsbDisconnectedException(
          'dusb: parent hub connection info read failed — device unplugged, or the hub stack is abnormal',
        );
      }
      return info.currentConfigurationValue;
    } finally {
      conn.close();
    }
  }

  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) {
    // CM registration is synchronous and fails synchronously; the baseline
    // is established in the same synchronous section as the registration.
    final watch = WindowsHotplugWatch.register(
      onEvent: onEvent,
      onStopped: _watches.remove,
    );
    _watches.add(watch);
    return watch;
  }

  @override
  Future<BackendDeviceHandle> openDevice(BackendDeviceId id) async {
    // Devnode existence check; open does not CreateFileW — the device
    // interface path is opened on the claim path (the enforcement point).
    // The seam is async-signatured; the implementation stays sync FFI.
    final instanceId = deviceInstanceIdOf(id.nativeKey);
    if (instanceId == null) {
      throw UsbDisconnectedException(
        'dusb: device devnode ${id.nativeKey} is gone '
        '(unplugged or re-enumerated)',
      );
    }
    // Presence triple (parent hub open + _EX connection info + alive
    // check, with one transient-failure retry): any failure →
    // Disconnected, detected at open rather than later on claim.
    if (!probeDevicePresence(id.nativeKey)) {
      throw UsbDisconnectedException(
        'dusb: device devnode ${id.nativeKey} failed the liveness triple '
        '(parent hub connection unopenable / connection info unreadable / '
        'port not alive) — unplugged',
      );
    }
    return WindowsDeviceHandle.create(id.nativeKey, instanceId);
  }

  /// fd adoption: Windows has no usbfs fd form — rejected.
  @override
  Future<BackendFdAdoption> openDeviceFromFd(int fd) async {
    throw UnsupportedError(
      'dusb: openFromFd is Linux / Android only (Windows has no usbfs fd form)',
    );
  }

  @override
  void dispose() {
    // Tear down all watches (stop is idempotent).
    for (final w in List.of(_watches)) {
      w.stop();
    }
  }
}
