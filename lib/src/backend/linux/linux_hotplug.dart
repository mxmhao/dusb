/// Linux hotplug: pure functions parsing raw kernel uevents from netlink
/// group 1, plus watch registration.
///
/// `NETLINK_KOBJECT_UEVENT` group 1 delivers raw kernel text: an
/// `action@devpath\0` header plus NUL-separated `KEY=VALUE` pairs (no udev
/// dependency; BUSNUM/DEVNUM arrive zero-padded to three digits). Parsing
/// filters to SUBSYSTEM=usb, DEVTYPE=usb_device, ACTION in {add, remove};
/// other actions are dropped before the normalization state machine. Peer
/// validation accepts only kernel multicast sources (`nl_pid=0` and
/// `nl_groups` = the group-1 bit). ENOBUFS maps to BackendWatchInvalidated
/// (detected on the pump, routed on the owner — not in this file).
///
/// Pure logic, no FFI: consumed by the pump isolate and by golden-vector
/// tests. Socket creation / I/O lives in [linux_usbfs.dart].
library;

import 'dart:typed_data';

import '../../backend.dart';
import 'linux_sysfs.dart';
import 'linux_usbfs.dart';

/// Filtered device-level uevent (pump → owner message payload).
final class KobjectUevent {
  const KobjectUevent({
    required this.action,
    required this.busnum,
    required this.devnum,
    required this.devpath,
  });

  /// `'add'` | `'remove'` (other actions dropped during parsing).
  final String action;

  /// BUSNUM (decimal; kernel sends zero-padded text, parsed to int).
  final int busnum;

  /// DEVNUM.
  final int devnum;

  /// Kernel DEVPATH (starts with `/`; sysfs path = `/sys` + devpath).
  final String devpath;

  @override
  String toString() =>
      'KobjectUevent($action bus $busnum addr $devnum '
      '$devpath)';
}

/// Parses a group-1 text message into a structured uevent; returns null to
/// drop (non-usb subsystem, interface-level event, action outside
/// add/remove, missing identity keys, malformed).
///
/// The leading `"action@devpath"` segment is skipped: ACTION and DEVPATH
/// always appear among the env pairs. SEQNUM is not consumed — delivery can
/// arrive out of order, and loss handling is carried by the ENOBUFS reset.
KobjectUevent? parseKobjectUeventBytes(Uint8List bytes) {
  String? subsystem, devtype, action, devpath;
  int? busnum, devnum;
  // Split NUL-separated KEY=VALUE segments (order-independent; segments
  // without '=' are skipped). Latin-1 decoding is safe: kernel env is ASCII.
  var start = 0;
  for (var i = 0; i <= bytes.length; i++) {
    if (i != bytes.length && bytes[i] != 0) continue;
    final entry = String.fromCharCodes(bytes.sublist(start, i));
    start = i + 1;
    final eq = entry.indexOf('=');
    if (eq <= 0) continue;
    final key = entry.substring(0, eq);
    final value = entry.substring(eq + 1);
    switch (key) {
      case 'SUBSYSTEM':
        subsystem = value;
      case 'DEVTYPE':
        devtype = value;
      case 'ACTION':
        action = value;
      case 'DEVPATH':
        devpath = value;
      case 'BUSNUM':
        busnum = int.tryParse(value);
      case 'DEVNUM':
        devnum = int.tryParse(value);
    }
  }
  // Keys must be explicitly present: SUBSYSTEM=usb always carries DEVTYPE,
  // so a missing key means a non-target stream. change/bind/unbind (the
  // reset sequence) are dropped.
  if (subsystem != 'usb') return null;
  if (devtype != 'usb_device') return null;
  final act = action;
  if (act == null || (act != 'add' && act != 'remove')) return null;
  final path = devpath;
  if (path == null || path.isEmpty) return null;
  // BUSNUM/DEVNUM are fixed keys on usb_device uevents; required on both
  // sides (remove rebuilds identity from them) as malformed-stream defense.
  if (busnum == null || devnum == null) return null;
  return KobjectUevent(
    action: act,
    busnum: busnum,
    devnum: devnum,
    devpath: path,
  );
}

/// Peer validation: accepts only kernel multicast group 1 (`nl_pid=0` and
/// `nl_groups` exactly the group-1 bit); user-space unicast is rejected.
bool isKernelUeventSource(int nlPid, int nlGroups) =>
    nlPid == 0 && nlGroups == kobjectUeventGroupKernel;

/// uevent DEVPATH → portChain (rebuilds [BackendDeviceId] for remove).
///
/// The last segment is the sysfs entry name (`N-P[.P...]`); root hubs and
/// interface entries are excluded via [isUsbDeviceEntry] (watch and list
/// share that predicate). The chain after the first `-` matches
/// [parseDevpath], so both sides build the same id.
List<int>? ueventPortChain(String devpath) {
  final segs = devpath.split('/');
  final name = segs.isEmpty ? '' : segs.last;
  if (!isUsbDeviceEntry(name)) return null;
  final dash = name.indexOf('-');
  final chainText = name.substring(dash + 1);
  final out = <int>[];
  for (final seg in chainText.split('.')) {
    final n = int.tryParse(seg);
    if (n == null) return null;
    out.add(n);
  }
  return out;
}

/// uevent → backend event identity (remove payload; add builds its full
/// view via a separate sysfs probe). nativeKey = `bus << 8 | devnum`,
/// matching the list side; null portChain means drop the event.
BackendDeviceId? idForUevent(KobjectUevent uevent) {
  final chain = ueventPortChain(uevent.devpath);
  if (chain == null) return null;
  return BackendDeviceId(
    portChain: chain,
    nativeKey: (uevent.busnum << 8) | uevent.devnum,
  );
}
