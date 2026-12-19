/// Observation surface for real-backend smoke tests.
///
/// Shared `dusb-smoke[os]` log output for the three-platform smoke tests —
/// printed to CI logs, so grepping `dusb-smoke` shows each runner's
/// enumeration shape. Observation only, no assertions: sane lower-bound
/// checks live in each platform's smoke test itself.
library;

import 'package:dusb/dusb.dart';

/// Prints a listDevices observation: a count line (marking the empty list
/// as the floor shape) plus one summary line per device. [withDriver]
/// (Windows only) appends the driver service name, non-null only there.
void printSmokeDevices(
  String os,
  List<UsbDevice> devices, {
  bool withDriver = false,
}) {
  print(
    'dusb-smoke[$os]: listDevices → ${devices.length} device(s)'
    '${devices.isEmpty ? ' (empty list — the no-peripherals floor shape)' : ''}',
  );
  for (final d in devices) {
    final driver = withDriver ? ' driver=${d.driver ?? '-'}' : '';
    print(
      'dusb-smoke[$os]: ${d.id} '
      'vid=0x${_hex4(d.vendorId)} pid=0x${_hex4(d.productId)} '
      'addr=${d.deviceAddress} class=0x${_hex2(d.deviceClass)}$driver',
    );
  }
}

String _hex2(int v) => v.toRadixString(16).padLeft(2, '0');

String _hex4(int v) => v.toRadixString(16).padLeft(4, '0');
