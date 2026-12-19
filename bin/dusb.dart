/// dusb — lsusb-style smoke tool built on the public API.
///
/// Real hardware paths on all three platforms for list / `-v` / watch /
/// control; `--demo` replays built-in sample data (shaped after the
/// reference hardware, see the demo section below) for
/// hardware-free review, with output formatting identical to the real
/// paths.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:dusb/dusb.dart';

const String version = '0.0.1';

/// Exit codes.
const int _exitUsage = 2;

/// Internal error for usage/stub notices: the message is already printed,
/// only a non-zero exit is needed.
class _SilentUsageError implements Exception {
  const _SilentUsageError();
}

// ---------------------------------------------------------------------------
// View models: the tool's own presentation layer. In real mode they are
// mapped from `UsbDevice` / `UsbDeviceHandle`; in demo mode they are
// constructed directly from the built-in samples.
// ---------------------------------------------------------------------------

final class _EndpointView {
  const _EndpointView(
    this.address,
    this.direction,
    this.type,
    this.maxPacket,
    this.bInterval,
  );

  final int address; // bEndpointAddress, e.g. 0x81
  final String direction; // 'IN' / 'OUT'
  final String type; // 'Bulk' / 'Interrupt' / ...
  final int maxPacket;
  final int bInterval;
}

final class _InterfaceView {
  const _InterfaceView(
    this.number,
    this.altSetting,
    this.cls,
    this.subclass,
    this.protocol,
    this.endpoints, {
    required this.stringIndex,
    required this.interfaceString,
  });

  final int number;
  final int altSetting;
  final int cls; // bInterfaceClass
  final int subclass;
  final int protocol;

  /// iInterface index (UsbInterfaceDescriptor.stringIndex).
  final int stringIndex;

  /// Queried iInterface string (same device-level query path); demo sets
  /// 0/null.
  final String? interfaceString;
  final List<_EndpointView> endpoints;
}

final class _ConfigView {
  const _ConfigView(
    this.value,
    this.maxPowerMa,
    this.selfPowered,
    this.remoteWakeup,
    this.interfaces,
  );

  final int value;
  final int maxPowerMa;
  final bool selfPowered;
  final bool remoteWakeup;
  final List<_InterfaceView> interfaces;
}

final class _DeviceView {
  const _DeviceView({
    required this.address,
    required this.portChain,
    required this.vendorId,
    required this.productId,
    required this.usbVersion,
    required this.deviceVersion,
    required this.deviceClass,
    required this.deviceSubClass,
    required this.deviceProtocol,
    required this.maxPacketSize0,
    required this.numConfigurations,
    required this.manufacturerStringIndex,
    required this.productStringIndex,
    required this.serialNumberStringIndex,
    required this.strings,
    required this.productLabel,
    required this.configs,
    this.driver,
  });

  final int address; // device address (assigned by the host controller)
  final List<int> portChain; // physical port path, e.g. [20, 1]
  final int vendorId;
  final int productId;
  final int usbVersion; // bcdUSB
  final int deviceVersion; // bcdDevice
  final int deviceClass; // 0 = declared at interface level
  final int deviceSubClass;
  final int deviceProtocol;
  final int maxPacketSize0;
  final int numConfigurations;

  /// iManufacturer / iProduct / iSerial indexes — printing must use the
  /// descriptor values (index order is not always 1/2/3: ASM105x uses
  /// 2/3/1, Synaptics fingerprint readers 0/0/1).
  final int manufacturerStringIndex;
  final int productStringIndex;
  final int serialNumberStringIndex;

  /// String query results, keyed by the real USB string index (the
  /// iMfg/iProd/iSer descriptor value; index 0 or failed queries are
  /// absent — the print side emits an empty string). Never index by
  /// position 1/2/3: the order is not stable across devices.
  final Map<int, String> strings;

  /// Product name for list/event lines (shallow view: from the
  /// enumeration value — the real index is unavailable before open;
  /// deep view: strings[iProduct]).
  final String? productLabel;

  final List<_ConfigView> configs;

  /// Bound driver name (e.g. `WinUSB`, verbatim from the registry) —
  /// `UsbDevice.driver` is non-null on Windows only; null elsewhere, and
  /// `-v` omits the `(driver)` line.
  final String? driver;
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------

ArgParser _buildParser() => ArgParser()
  ..addFlag(
    'help',
    abbr: 'h',
    negatable: false,
    help: 'Show this usage message.',
  )
  ..addFlag(
    'verbose',
    abbr: 'v',
    negatable: false,
    help:
        'Verbose mode: open the device and print the full descriptor tree and strings.',
  )
  ..addOption(
    'device',
    abbr: 'd',
    help: 'Filter by VID[:PID], hexadecimal, e.g. -d 8087 or -d 8087:8087.',
  )
  ..addFlag(
    'demo',
    negatable: false,
    help: 'Use built-in sample data (review mode before hardware wiring).',
  )
  ..addFlag('version', negatable: false, help: 'Print the tool version.')
  ..addCommand(
    'watch',
    ArgParser()
      ..addOption('device', abbr: 'd', help: 'Same as the global -d.')
      ..addFlag('demo', negatable: false, help: 'Use built-in sample data.'),
  )
  ..addCommand(
    'control',
    ArgParser()
      ..addOption(
        'device',
        abbr: 'd',
        mandatory: true,
        help:
            'Target device VID[:PID] (hexadecimal; on multiple matches, the first is used with a warning).',
      )
      ..addOption(
        'type',
        defaultsTo: 'standard',
        allowed: ['standard', 'class', 'vendor'],
        help: 'Request type (the API\'s UsbRequestType.klass).',
      )
      ..addOption(
        'recipient',
        defaultsTo: 'device',
        allowed: ['device', 'interface', 'endpoint'],
        help: 'Recipient.',
      )
      ..addOption(
        'request',
        mandatory: true,
        help: 'bRequest; a 0x prefix means hexadecimal, otherwise decimal.',
      )
      ..addOption('value', defaultsTo: '0', help: 'wValue; parsed as above.')
      ..addOption('index', defaultsTo: '0', help: 'wIndex; parsed as above.')
      ..addOption('length', help: 'in: data-stage length in bytes.')
      ..addOption(
        'data',
        help: 'out: data-stage payload as contiguous hex (e.g. 0003ff05).',
      )
      ..addOption(
        'timeout',
        defaultsTo: '5000',
        help:
            'Timeout in milliseconds; 0 = untimed (not \'immediate timeout\' — that is the API\'s Duration.zero).',
      )
      ..addFlag('demo', negatable: false, help: 'Use built-in sample data.'),
  );

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

Future<void> main(List<String> arguments) async {
  await runCli(arguments);
  // String queries also spawn a resident pump isolate, which keeps the
  // process alive (dart-lang/sdk#26738), so the real CLI entry always
  // exits explicitly (the real watch path already exit(0)s on Ctrl-C;
  // --demo / help / version never touch the pump, making this exit a
  // no-op for them). The testable body is [runCli], which golden tests
  // call in-process without the process-exit semantics.
  exit(exitCode);
}

/// CLI body (the testable form of [main]; process-exit semantics belong
/// to the real entry point).
Future<void> runCli(List<String> arguments) async {
  final parser = _buildParser();
  ArgResults results;
  try {
    results = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    _printUsage(parser);
    exitCode = _exitUsage;
    return;
  }

  if (results.flag('help')) {
    _printUsage(parser);
    return;
  }
  if (results.flag('version')) {
    print(
      'dusb $version (macOS full chain / Windows enumeration·drivers·transfers·hotplug / Linux enumeration·handle chain·transfers·hotplug implemented; the remaining surfaces advance with the implementation map)',
    );
    return;
  }

  try {
    switch (results.command?.name) {
      case null:
        await _runList(results);
      case 'watch':
        await _runWatch(results.command!);
      case 'control':
        await _runControl(results.command!);
    }
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    _printUsage(parser);
    exitCode = _exitUsage;
  } on ArgumentError catch (e) {
    stderr.writeln(e.message);
    _printUsage(parser);
    exitCode = _exitUsage;
  } on UsbException catch (e) {
    // Runtime errors (open / transfer failure / permission denied —
    // exit code 1): human-readable message to stderr (permission-denied
    // wording lives inside the exception message, provided per platform
    // backend: macOS security model / Linux udev).
    stderr.writeln('$e');
    exitCode = 1;
  } on _SilentUsageError {
    exitCode = _exitUsage;
  }
}

Future<List<_DeviceView>> _loadDevices(ArgResults results) async {
  if (results.flag('demo')) {
    return _demoDevices;
  }
  // Real path: listDevices() → _DeviceView. With `-v`, each device gets
  // open() → full configuration descriptor tree → string queries. A
  // per-device open failure is not silent: log to stderr, keep going
  // with the remaining devices, exit code 1 (prefer maximal output).
  final devices = await listDevices();
  final verbose = results.flag('verbose');
  final views = <_DeviceView>[];
  var failed = false;
  for (final d in devices) {
    if (!verbose) {
      views.add(await _shallowView(d));
      continue;
    }
    try {
      views.add(await _deepView(d));
    } on UsbException catch (e) {
      stderr.writeln(
        '（${_hex4(d.vendorId)}:${_hex4(d.productId)} @ port '
        '${d.id.portChain.join('.')}）$e',
      );
      failed = true;
    }
  }
  if (failed) exitCode = 1;
  return views;
}

/// Shallow list-line view: the product name comes from the OS cache,
/// falling back to `queryProductString()` (a temporary open + ep0
/// channel for an unopened device); if still unavailable it stays empty
/// (no placeholder). Other string and tree fields are caches /
/// placeholders that list lines never consume.
Future<_DeviceView> _shallowView(UsbDevice d) async => _DeviceView(
  address: d.deviceAddress,
  portChain: d.id.portChain,
  vendorId: d.vendorId,
  productId: d.productId,
  usbVersion: d.usbVersion,
  deviceVersion: d.deviceVersion,
  deviceClass: d.deviceClass,
  deviceSubClass: d.deviceSubclass,
  deviceProtocol: d.deviceProtocol,
  driver: d.driver, // non-null on Windows only (list lines don't consume it)
  maxPacketSize0: 0,
  numConfigurations: 0,
  // List lines don't consume tree fields (shallow placeholders; real
  // indexes belong to _deepView).
  manufacturerStringIndex: 0,
  productStringIndex: 0,
  serialNumberStringIndex: 0,
  strings: const {},
  productLabel: d.product ?? await _queryUnopened(d.queryProductString),
  configs: const [],
);

/// Wrapper for queries against unopened devices: read failures (STALL /
/// disconnect / malformed descriptor) stay empty instead of aborting —
/// read failure and cache miss are consumed the same way.
Future<String?> _queryUnopened(Future<String?> Function() query) async {
  try {
    return await query();
  } on UsbException {
    return null;
  } on FormatException {
    return null;
  }
}

/// `-v` deep view: open → descriptor tree → strings (iMfg / iProduct /
/// iSerial / iInterface — index 0 is never queried). A single failed
/// string query (STALL / timeout) does not fail the whole device: leave
/// it empty and continue.
Future<_DeviceView> _deepView(UsbDevice d) async {
  const timeout = Duration(milliseconds: 5000); // CLI default
  final handle = await d.open();
  try {
    final dev = handle.deviceDescriptor;
    // Keys are real string indexes (0 / failed queries never enter the
    // map — _queryString filters 0).
    final strings = <int, String>{
      for (final i in [
        dev.manufacturerStringIndex,
        dev.productStringIndex,
        dev.serialNumberStringIndex,
      ])
        i: ?await _queryString(handle, i, timeout),
    };
    final configs = <_ConfigView>[
      for (final c in handle.configurations)
        _ConfigView(
          c.configurationValue,
          c.maxPowerInMilliamps,
          c.isSelfPowered,
          c.supportsRemoteWakeup,
          [
            for (final i in c.interfaces)
              _InterfaceView(
                i.interfaceNumber,
                i.alternateSetting,
                i.interfaceClass,
                i.interfaceSubclass,
                i.interfaceProtocol,
                [
                  for (final e in i.endpoints)
                    _EndpointView(
                      e.endpointAddress,
                      e.direction == UsbDirection.input ? 'IN' : 'OUT',
                      switch (e.type) {
                        UsbEndpointType.control => 'Control',
                        UsbEndpointType.isochronous => 'Isochronous',
                        UsbEndpointType.bulk => 'Bulk',
                        UsbEndpointType.interrupt => 'Interrupt',
                      },
                      e.maxPacketSize,
                      e.bInterval,
                    ),
                ],
                stringIndex: i.stringIndex,
                interfaceString: await _queryString(
                  handle,
                  i.stringIndex,
                  timeout,
                ),
              ),
          ],
        ),
    ];
    return _DeviceView(
      address: d.deviceAddress,
      portChain: d.id.portChain,
      vendorId: d.vendorId,
      productId: d.productId,
      usbVersion: dev.usbVersion,
      deviceVersion: dev.deviceVersion,
      deviceClass: dev.deviceClass,
      deviceSubClass: dev.deviceSubclass,
      deviceProtocol: dev.deviceProtocol,
      driver: d.driver, // (driver) line prints on Windows only (gated here)
      maxPacketSize0: dev.maxPacketSize0,
      numConfigurations: dev.numConfigurations,
      manufacturerStringIndex: dev.manufacturerStringIndex,
      productStringIndex: dev.productStringIndex,
      serialNumberStringIndex: dev.serialNumberStringIndex,
      strings: strings,
      productLabel: strings[dev.productStringIndex],
      configs: configs,
    );
  } finally {
    await handle.close();
  }
}

Future<String?> _queryString(
  UsbDeviceHandle handle,
  int index,
  Duration timeout,
) async {
  if (index == 0) return null; // index 0 = no string; never queried
  try {
    return await handle.getStringDescriptor(index, timeout: timeout);
  } on UsbException {
    return null; // read failure: leave empty, don't abort
  } on FormatException {
    // Malformed string descriptor (truncated / wrong type): treat as a
    // read failure and leave empty — it must not leak into main's usage
    // error branch (exit code 2 would be a semantic mismatch).
    return null;
  }
}

// ---------------------------------------------------------------------------
// list / -v
// ---------------------------------------------------------------------------

Future<void> _runList(ArgResults results) async {
  final devices = _filter(
    await _loadDevices(results),
    results.option('device'),
  );
  if (!results.flag('verbose')) {
    for (final d in devices) {
      print(_listLine(d));
    }
    return;
  }
  var first = true;
  for (final d in devices) {
    if (!first) print('');
    first = false;
    _printDescriptorTree(d);
  }
}

String _listLine(_DeviceView d) {
  final product = d.productLabel;
  return 'Device ${d.address.toString().padLeft(3, '0')}: '
      'ID ${_hex4(d.vendorId)}:${_hex4(d.productId)}'
      '${product == null ? '' : ' $product'}';
}

/// `-v` tree layout, frozen line-by-line against real `lsusb -v` output
/// (usbutils 017): nested indentation — config block header 2 / fields 4,
/// interface block header 4 / fields 6, endpoint block header 6 / fields
/// 8, Transfer Type continuation 10; **no** blank lines between blocks
/// (lsusb prints them consecutively); attribute-note forms —
/// `(Bus Powered)` parenthesized, `Self Powered` / `Remote Wakeup` not;
/// wMaxPacketSize count = additional-transaction bits + 1 (HS isoc
/// `2x 640 bytes` shape — camera endpoints at alt 8+ carry multiplier
/// bits).
void _printDescriptorTree(_DeviceView d) {
  print('${_listLine(d)}  (port ${d.portChain.join('.')})');
  // The (driver) line prints on Windows only (UsbDevice.driver is
  // non-null only there).
  if (d.driver != null) print('  (driver) ${d.driver}');
  print('Device Descriptor:');
  _field('bLength', '18');
  _field('bDescriptorType', '1');
  _field('bcdUSB', _bcd(d.usbVersion));
  final deviceClassName = _className(d.deviceClass);
  _field(
    'bDeviceClass',
    d.deviceClass == 0
        ? '0 (Defined at Interface level)'
        : (deviceClassName.isEmpty
              ? '${d.deviceClass}'
              : '${d.deviceClass} $deviceClassName'),
  );
  _field('bDeviceSubClass', '${d.deviceSubClass}');
  _field('bDeviceProtocol', '${d.deviceProtocol}');
  _field('bMaxPacketSize0', '${d.maxPacketSize0}');
  _field('idVendor', '0x${_hex4(d.vendorId)}');
  _field('idProduct', '0x${_hex4(d.productId)}');
  _field('bcdDevice', _bcd(d.deviceVersion));
  // The three index lines carry descriptor values plus query results
  // (empty string when unavailable, same shape as lsusb).
  _field(
    'iManufacturer',
    '${d.manufacturerStringIndex} ${d.strings[d.manufacturerStringIndex] ?? ''}',
  );
  _field(
    'iProduct',
    '${d.productStringIndex} ${d.strings[d.productStringIndex] ?? ''}',
  );
  _field(
    'iSerial',
    '${d.serialNumberStringIndex} ${d.strings[d.serialNumberStringIndex] ?? ''}',
  );
  _field('bNumConfigurations', '${d.numConfigurations}');

  for (final c in d.configs) {
    print('  Configuration Descriptor:');
    _field('bLength', '9', indent: 4);
    _field('bDescriptorType', '2', indent: 4);
    _field('bConfigurationValue', '${c.value}', indent: 4);
    _field(
      'bmAttributes',
      '0x${_hex2(0x80 | (c.selfPowered ? 0x40 : 0) | (c.remoteWakeup ? 0x20 : 0))}',
      indent: 4,
    );
    // Attribute notes get their own indented lines; the parenthesized
    // form matches lsusb (Bus Powered only).
    print('      ${c.selfPowered ? 'Self Powered' : '(Bus Powered)'}');
    if (c.remoteWakeup) print('      Remote Wakeup');
    _field('MaxPower', '${c.maxPowerMa}mA', indent: 4);
    for (final i in c.interfaces) {
      print('    Interface Descriptor:');
      _field('bLength', '9', indent: 6);
      _field('bDescriptorType', '4', indent: 6);
      _field('bInterfaceNumber', '${i.number}', indent: 6);
      _field('bAlternateSetting', '${i.altSetting}', indent: 6);
      // Unknown class codes print the bare decimal value (lsusb is
      // decimal throughout); avoid trailing spaces.
      final className = _className(i.cls);
      _field(
        'bInterfaceClass',
        className.isEmpty ? '${i.cls}' : '${i.cls} $className',
        indent: 6,
      );
      _field('bInterfaceSubClass', '${i.subclass}', indent: 6);
      _field('bInterfaceProtocol', '${i.protocol}', indent: 6);
      // iInterface: real index + string via the device-level query path
      // (empty string when unavailable, same shape as the device-level
      // string lines and as lsusb).
      _field(
        'iInterface',
        '${i.stringIndex} ${i.interfaceString ?? ''}',
        indent: 6,
      );
      for (final e in i.endpoints) {
        print('      Endpoint Descriptor:');
        _field('bLength', '7', indent: 8);
        _field('bDescriptorType', '5', indent: 8);
        _field(
          'bEndpointAddress',
          '0x${_hex2(e.address)}  EP ${e.address & 0x0f} ${e.direction}',
          indent: 8,
        );
        _field('bmAttributes', '${_attrByte(e.type)}', indent: 8);
        // Transfer Type continuation line follows lsusb layout;
        // Synch/Usage Type are not exposed by the API and are not
        // printed.
        print('          Transfer Type            ${e.type}');
        // Count = wMaxPacketSize bits 12-11 (additional transactions)
        // + 1; single size = bits 10-0. Non-isoc endpoints always have
        // multiplier 0 (degenerates to `1x N`).
        _field(
          'wMaxPacketSize',
          '0x${_hex4(e.maxPacket)}  ${(e.maxPacket >> 11) + 1}x '
              '${e.maxPacket & 0x7ff} bytes',
          indent: 8,
        );
        _field('bInterval', '${e.bInterval}', indent: 8);
      }
    }
  }
}

// ---------------------------------------------------------------------------
// watch
// ---------------------------------------------------------------------------

Future<void> _runWatch(ArgResults results) async {
  if (!results.flag('demo')) {
    await _runWatchReal(results);
    return;
  }
  final filtered = _filter(_demoDevices, results.option('device'));
  // Without -d, demo the primary flash-drive sample.
  final d = results.option('device') == null || filtered.isEmpty
      ? _demoDevices[0]
      : filtered.first;
  print(
    'watching ... (demo samples, ends after 3 events; real mode exits with Ctrl-C)',
  );
  await _emitWatch(true, d);
  await Future<void>.delayed(const Duration(seconds: 1));
  await _emitWatch(false, d);
  await Future<void>.delayed(const Duration(seconds: 1));
  await _emitWatch(true, d);
}

/// Real watch path: subscribe → snapshot warm-up of the cache (exactly
/// the watch-then-list two-leg order) → event-line printing; Ctrl-C
/// cancels and exits cleanly. The resident pump isolate keeps the
/// process alive (dart-lang/sdk#26738), so exit() is mandatory.
Future<void> _runWatchReal(ArgResults results) async {
  final pattern = results.option('device');
  // Parse -d eagerly in the synchronous section (FormatException → the
  // usage exit code); parsing per event inside the handler would let bad
  // input pierce the event stream as unhandled errors. Both segments are
  // validated — parsing only the VID half would defer the PID half's bad
  // format to exactly the piercing shape this avoids.
  if (pattern != null) {
    final parts = pattern.split(':');
    _parseHex(parts[0], 'VID');
    if (parts.length > 1) _parseHex(parts[1], 'PID');
  }
  print('watching ... (Ctrl-C to exit)');
  // Session cache: the backfill source for VID:PID and product name on
  // disconnect lines (UsbDeviceId does not carry them). Connected
  // writes, Disconnected removes — replacement writes are naturally
  // idempotent (same-state Connected events may repeat, each with a
  // fresh view).
  final cache = <UsbDeviceId, (int, int, String?)>{};
  final sub = watchDevices().listen((event) {
    switch (event) {
      case UsbDeviceConnected(:final device):
        if (!_watchMatches(device.vendorId, device.productId, pattern)) return;
        cache[device.id] = (device.vendorId, device.productId, device.product);
        print(
          '[${_now()}] + Device ${device.deviceAddress.toString().padLeft(3, '0')}: '
          '${_watchIdSegment(device.vendorId, device.productId, device.product)}'
          '  (port ${device.id.portChain.join('.')})',
        );
      case UsbDeviceDisconnected(:final id):
        final entry = cache.remove(id);
        // Cache miss: leave VID:PID and product empty — the startup
        // snapshot already warmed the cache, so only orphan Detached
        // interleavings can get here; portChain always prints (stable
        // across plug cycles). The address column stays `---`; the old
        // address is never backfilled (not stable across plug cycles).
        print(
          '[${_now()}] - Device ---:'
          '${entry == null ? '' : ' ${_watchIdSegment(entry.$1, entry.$2, entry.$3)}'}'
          '  (port ${id.portChain.join('.')})',
        );
    }
  });
  // Warm the cache from an immediate snapshot (raises the backfill hit
  // rate on disconnect lines; subscribe first, then snapshot = the
  // two-leg order). putIfAbsent: event views that arrived after
  // subscribing are not overwritten by the snapshot's staler views.
  for (final d in await listDevices()) {
    cache.putIfAbsent(d.id, () => (d.vendorId, d.productId, d.product));
  }
  await ProcessSignal.sigint.watch().first;
  await sub.cancel();
  print('(exited)');
  exit(0); // the resident pump isolate blocks natural exit — exit explicitly
}

/// The `ID vvvv:pppp Product` segment of an event line (same shape as
/// [_listLine]; a null / empty product is omitted — taken verbatim from
/// the enumeration view with no fallback string query: event-line
/// freshness wins).
String _watchIdSegment(int vid, int pid, String? product) =>
    'ID ${_hex4(vid)}:${_hex4(pid)}'
    '${product == null || product.isEmpty ? '' : ' $product'}';

String _now() => DateTime.now().toString().substring(11, 19);

/// -d filter for watch (vid[:pid], always hexadecimal — same as
/// [_filter]).
bool _watchMatches(int vid, int pid, String? pattern) {
  if (pattern == null) return true;
  final parts = pattern.split(':');
  final pvid = _parseHex(parts[0], 'VID');
  final ppid = parts.length > 1 ? _parseHex(parts[1], 'PID') : null;
  return vid == pvid && (ppid == null || pid == ppid);
}

Future<void> _emitWatch(bool connected, _DeviceView d) async {
  final stamp = DateTime.now().toString().substring(11, 19);
  final product = d.productLabel;
  final line = connected
      ? '${_listLine(d)}  (port ${d.portChain.join('.')})'
      // Disconnect events only carry UsbDeviceId: VID:PID and product
      // name are backfilled from the tool's session cache; demo
      // simulates a cache hit.
      : 'Device ---: ID ${_hex4(d.vendorId)}:${_hex4(d.productId)}'
            '${product == null ? '' : ' $product'}'
            '  (port ${d.portChain.join('.')})';
  print('[$stamp] ${connected ? '+' : '-'} $line');
}

// ---------------------------------------------------------------------------
// control
// ---------------------------------------------------------------------------

/// Tool-side implementation of the cross-platform control-transfer
/// recipe: reuse self-held interfaces first, claim through a
/// putIfAbsent placeholder cache, and guard the edge cases.
///
/// - macOS / Linux: always the device-level ep0, no claim (a kernel
///   driver holding an interface makes claim Busy anyway, and ep0
///   control transfers require no claim);
/// - Windows: all control transfers go through an interface handle
///   (recipient-derived claim target, first-interface fallback).
class _ControlPipe {
  _ControlPipe(this._handle);

  final UsbDeviceHandle _handle;

  /// Claim Futures cached by interface number (putIfAbsent synchronous
  /// placeholder, see [_interfaceFor]).
  final Map<int, Future<UsbInterface>> _claimed = {};

  Future<Uint8List> controlIn(
    UsbControlRequest req,
    int length, {
    Duration? timeout,
  }) {
    if (!Platform.isWindows) {
      // macOS/Linux: device-level ep0, no claim needed.
      return _handle.controlTransferIn(req, length, timeout: timeout);
    }
    return _interfaceFor(
      _claimTarget(req),
    ).then((i) => i.controlTransferIn(req, length, timeout: timeout));
  }

  Future<int> controlOut(
    UsbControlRequest req, {
    Uint8List? data,
    Duration? timeout,
  }) {
    if (!Platform.isWindows) {
      return _handle.controlTransferOut(req, data: data, timeout: timeout);
    }
    return _interfaceFor(
      _claimTarget(req),
    ).then((i) => i.controlTransferOut(req, data: data, timeout: timeout));
  }

  /// Windows claim target: recipient=interface → the interface named by
  /// the low byte of wIndex (claiming the wrong interface silently
  /// no-ops the request rather than erroring); other recipients → null,
  /// resolved by [_firstInterface] (with unconfigured / empty-list
  /// guards inside).
  int? _claimTarget(UsbControlRequest req) =>
      req.recipient == UsbRecipient.interface ? req.index & 0xff : null;

  /// Number → interface object: self-held interfaces are reused directly
  /// (never re-claimed through _claimed — claiming an interface we
  /// already hold reports Busy; the anti-leak guard does not distinguish
  /// "held by others" from "held by us"); otherwise claim through the
  /// cached placeholder. null = the entry point for other recipients
  /// ([_firstInterface]).
  Future<UsbInterface> _interfaceFor(int? n) async {
    if (n == null) return _firstInterface();
    for (final i in _handle.claimedInterfaces) {
      if (i.interfaceNumber == n) return i;
    }
    // Synchronous placeholder: concurrent first arrivals for the same
    // interface share one claim Future; never claim twice.
    return _claimed.putIfAbsent(n, () => _handle.claimInterface(n));
  }

  /// The "try interfaces in order" rule must go through the same
  /// _claimed placeholder cache: claiming each directly would hit our
  /// own first success on the second call.
  Future<UsbInterface> _firstInterface() async {
    // Reuse self-held interfaces first (lowest number) — no new claims,
    // no Busy risk.
    final held = _handle.claimedInterfaces;
    if (held.isNotEmpty) {
      final n = held
          .map((i) => i.interfaceNumber)
          .reduce((a, b) => a < b ? a : b);
      for (final i in held) {
        if (i.interfaceNumber == n) return i;
      }
    }
    UsbException? last;
    for (final n in _interfaceNumbers()) {
      try {
        return await _claimed.putIfAbsent(n, () => _handle.claimInterface(n));
      } on UsbBusyException catch (e) {
        last = e;
      } on UsbIncompatibleDriverException catch (e) {
        last = e;
      }
    }
    // All failed: rethrow the last error seen (keeps driverName /
    // hints semantics); an empty interface list (malformed config)
    // gets a meaningful error.
    throw last ??
        UsbNotFoundException('active configuration exposes no interfaces');
  }

  List<int> _interfaceNumbers() {
    // Edge guards: when unconfigured (activeConfigurationNumber == 0)
    // or when no configuration descriptor matches the active value,
    // firstWhere would throw a StateError (no USB meaning) — translate
    // those into meaningful failures instead.
    final active = _handle.activeConfigurationNumber;
    if (active == 0) {
      throw UsbNotFoundException(
        'device is not configured — no interface to claim',
      );
    }
    final config = _handle.configurations.firstWhere(
      (c) => c.configurationValue == active,
      orElse: () =>
          throw UsbNotFoundException('no configuration value $active'),
    );
    return config.interfaces
        .map((i) => i.interfaceNumber)
        .toSet() // descriptors expand per alt setting — try each number once
        .toList()
      ..sort();
  }

  /// Releasing is the caller's job (concurrency boundary: wait for
  /// in-flight control transfers to settle first and issue no new calls
  /// afterwards; concurrent unfinished transfers end with
  /// UsbTransferCancelledException during release). The single-shot CLI
  /// never calls it — the "hold for the process lifetime" shape
  /// (close() has no preconditions; closing the handle releases claims
  /// in the kernel).
  Future<void> release() async {
    final releases = [
      for (final f in _claimed.values) f.then((i) => i.release()),
    ];
    _claimed
        .clear(); // released objects must not be reused; drop the cache first
    await Future.wait(releases);
  }
}

Future<void> _runControl(ArgResults results) async {
  // The direction is control's first positional argument:
  // … control -d 0951:1666 in --request 0 …
  if (results.rest.isEmpty || !{'in', 'out'}.contains(results.rest.first)) {
    throw const FormatException(
      'control requires the positional argument in or out for direction',
    );
  }
  // Validate -d up front: args 2.7's mandatory check is lazy (it throws
  // ArgumentError only when ArgResults.option is accessed) — without
  // this, a missing -d would print the echo line first with the wrapped
  // message arriving late, and --demo would silently succeed; the
  // explicit check routes missing -d down the same usage path as other
  // argument errors (argument errors take priority over --demo).
  if (results.option('device') == null) {
    throw const FormatException('control requires -d VID[:PID]');
  }
  final dir = results.rest.first;
  final type = results.option('type')!;
  final recipient = results.option('recipient')!;
  final request = _parseNum(results.option('request'), 'request');
  final value = _parseNum(results.option('value'), 'value');
  final index = _parseNum(results.option('index'), 'index');
  final lengthOption = results.option('length');
  final dataHex = results.option('data');
  final timeoutMs = _parseNum(results.option('timeout'), 'timeout');

  // Range validation (usage error, exit 2): the 8-byte SETUP bitfields
  // (double-checked at the API layer).
  if (request > 0xff) {
    throw const FormatException('request out of range: 0-255');
  }
  if (value > 0xffff || index > 0xffff) {
    throw const FormatException('value / index out of range: 0-65535');
  }
  if (timeoutMs < 0) {
    throw const FormatException(
      'timeout must be non-negative milliseconds (0 = untimed)',
    );
  }

  final int? length = lengthOption == null
      ? null
      : _parseNum(lengthOption, 'length');
  late final int inLength;
  late final String outData;
  late final Uint8List outBytes;
  if (dir == 'in') {
    if (length == null) {
      throw const FormatException('the in direction requires --length');
    }
    if (length > 0xffff) {
      throw const FormatException('length out of range: 0-65535');
    }
    inLength = length;
  } else {
    if (dataHex == null) {
      throw const FormatException('the out direction requires --data');
    }
    if (dataHex.length.isOdd) {
      throw const FormatException(
        '--data must be an even number of hex characters',
      );
    }
    if (dataHex.length ~/ 2 > 0xffff) {
      throw const FormatException('--data out of range: 0-65535 bytes');
    }
    // Parse bytes up front: parsing inline after the echo line would
    // mix a bad hex value into "echo + usage" output and let --demo
    // silently succeed (same family as the lazy -d check) — up front it
    // goes down the same usage path as other argument errors.
    outData = dataHex;
    outBytes = _parseHexBytes(dataHex);
  }

  print(
    '→ control $dir $type/$recipient '
    'request 0x${_hex2(request)} value 0x${_hex4(value)} '
    'index 0x${_hex4(index)}'
    '${dir == 'in' ? ' length $inLength' : ' data $outData'}',
  );

  if (results.flag('demo')) {
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (dir == 'in') {
      // Demo IN reply: zero bytes.
      print(
        '← $inLength bytes: ${List.filled(inLength, 0).map((_) => '00').join(' ')}',
      );
    } else {
      print('← ACK (${outData.length ~/ 2} bytes accepted)');
    }
    return;
  }

  // Real path: locate the device → open → ControlPipe (macOS/Linux skip
  // claim and use the device-level ep0) → transfer. CLI 0 ms maps to
  // API timeout: null (two-layer distinction — at the API layer only
  // Duration.zero is an immediate timeout).
  final timeout = timeoutMs == 0 ? null : Duration(milliseconds: timeoutMs);
  final vidPid = results.option('device')!;
  final devices = _filterDevices(await listDevices(), vidPid);
  if (devices.isEmpty) {
    throw UsbNotFoundException('dusb: no device matches $vidPid');
  }
  if (devices.length > 1) {
    stderr.writeln(
      'warning: ${devices.length} devices match $vidPid; using the first one.',
    );
  }
  final handle = await devices.first.open();
  try {
    final pipe = _ControlPipe(handle);
    final req = UsbControlRequest(
      type: switch (type) {
        'standard' => UsbRequestType.standard,
        'class' => UsbRequestType.klass,
        _ => UsbRequestType.vendor,
      },
      recipient: switch (recipient) {
        'device' => UsbRecipient.device,
        'interface' => UsbRecipient.interface,
        _ => UsbRecipient.endpoint,
      },
      request: request,
      value: value,
      index: index,
    );
    if (dir == 'in') {
      final data = await pipe.controlIn(req, inLength, timeout: timeout);
      print(
        '← ${data.length} bytes: '
        '${data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}',
      );
    } else {
      final acked = await pipe.controlOut(
        req,
        data: outBytes,
        timeout: timeout,
      );
      print('← ACK ($acked bytes accepted)');
    }
  } finally {
    await handle.close();
  }
}

/// Filters public-API views by `-d VID[:PID]` (always hexadecimal, like
/// lsusb).
List<UsbDevice> _filterDevices(List<UsbDevice> devices, String pattern) {
  final parts = pattern.split(':');
  final vid = _parseHex(parts[0], 'VID');
  final pid = parts.length > 1 ? _parseHex(parts[1], 'PID') : null;
  return devices
      .where((d) => d.vendorId == vid && (pid == null || d.productId == pid))
      .toList();
}

// ---------------------------------------------------------------------------
// Demo samples: shaped after real reference devices (primary
// flash drive + secondary HID gamepad + a Windows-anchor placeholder).
// Root hubs are not sampled: all three platform backends exclude them.
// ---------------------------------------------------------------------------

final List<_DeviceView> _demoDevices = [
  _DeviceView(
    address: 2,
    portChain: [20, 1],
    vendorId: 0x0951,
    productId: 0x1666,
    usbVersion: 0x0210,
    deviceVersion: 0x0100,
    deviceClass: 0,
    deviceSubClass: 0,
    deviceProtocol: 0,
    maxPacketSize0: 64,
    numConfigurations: 1,
    manufacturerStringIndex: 1,
    productStringIndex: 2,
    serialNumberStringIndex: 3,
    strings: {1: 'Kingston', 2: 'DataTraveler 3.0', 3: 'E0D55EA57B7B5B16'},
    productLabel: 'DataTraveler 3.0',
    configs: [
      _ConfigView(1, 50, false, false, [
        _InterfaceView(
          0,
          0,
          8,
          6,
          80,
          [
            _EndpointView(0x81, 'IN', 'Bulk', 512, 0),
            _EndpointView(0x02, 'OUT', 'Bulk', 512, 0),
          ],
          stringIndex: 0,
          interfaceString: null,
        ),
      ]),
    ],
  ),
  _DeviceView(
    address: 3,
    portChain: [20, 2],
    vendorId: 0x16c0,
    productId: 0x05e1,
    usbVersion: 0x0200,
    deviceVersion: 0x0100,
    deviceClass: 0,
    deviceSubClass: 0,
    deviceProtocol: 0,
    maxPacketSize0: 64,
    numConfigurations: 1,
    manufacturerStringIndex: 1,
    productStringIndex: 2,
    serialNumberStringIndex: 3,
    strings: {1: 'demo.example', 2: 'HID Gamepad', 3: 'DEMO-0001'},
    productLabel: 'HID Gamepad',
    configs: [
      _ConfigView(1, 100, false, false, [
        _InterfaceView(
          0,
          0,
          3,
          0,
          0,
          [
            _EndpointView(0x81, 'IN', 'Interrupt', 64, 10),
            _EndpointView(0x02, 'OUT', 'Interrupt', 64, 10),
          ],
          stringIndex: 0,
          interfaceString: null,
        ),
      ]),
    ],
  ),
  // Windows-anchor placeholder: a vendor-specific 0xff interface plus
  // driver=WinUSB, so the golden output covers the `(driver)` line and
  // the Windows `-v` field shape; the real device model is still to be
  // filled in.
  _DeviceView(
    address: 4,
    portChain: [20, 3],
    vendorId: 0x1234,
    productId: 0x5678,
    usbVersion: 0x0200,
    deviceVersion: 0x0100,
    deviceClass: 0,
    deviceSubClass: 0,
    deviceProtocol: 0,
    maxPacketSize0: 64,
    numConfigurations: 1,
    manufacturerStringIndex: 1,
    productStringIndex: 2,
    serialNumberStringIndex: 3,
    strings: {1: 'demo.example', 2: 'WinUSB Demo Device', 3: 'DEMO-0003'},
    productLabel: 'WinUSB Demo Device',
    driver: 'WinUSB',
    configs: [
      _ConfigView(1, 100, false, false, [
        // Demo sets iInterface to 0 (string display goes through the
        // device-level query path).
        _InterfaceView(
          0,
          0,
          0xff,
          0xff,
          0xff,
          [
            _EndpointView(0x81, 'IN', 'Bulk', 512, 0),
            _EndpointView(0x02, 'OUT', 'Bulk', 512, 0),
          ],
          stringIndex: 0,
          interfaceString: null,
        ),
      ]),
    ],
  ),
];

// ---------------------------------------------------------------------------
// Output helpers
// ---------------------------------------------------------------------------

void _printUsage(ArgParser parser) {
  print('usage: dart run dusb [-v] [-d VID[:PID]] [--demo]     # list devices');
  print(
    '      dart run dusb watch [-d VID[:PID]] [--demo]    # hotplug events',
  );
  print(
    '      dart run dusb control -d VID:PID (in|out) '
    '--request N [options]    # control transfer',
  );
  print('');
  print(parser.usage);
}

void _field(String name, String value, {int indent = 2}) {
  print('${' ' * indent}${name.padRight(21)} $value');
}

String _hex2(int v) => v.toRadixString(16).padLeft(2, '0');
String _hex4(int v) => v.toRadixString(16).padLeft(4, '0');

String _bcd(int v) => '${(v >> 8).toRadixString(16)}.${_hex2(v & 0xff)}';

int _attrByte(String type) => switch (type) {
  'Control' => 0,
  'Interrupt' => 3,
  'Bulk' => 2,
  _ => 1, // Isochronous
};

/// Tiny class-name table shared by the device and interface levels;
/// empty when unknown.
String _className(int cls) => switch (cls) {
  3 => 'Human Interface Device',
  8 => 'Mass Storage',
  9 => 'Hub',
  0xff => 'Vendor Specific',
  _ => '',
};

List<_DeviceView> _filter(List<_DeviceView> devices, String? pattern) {
  if (pattern == null) return devices;
  final parts = pattern.split(':');
  // -d is always hexadecimal, matching lsusb.
  final vid = _parseHex(parts[0], 'VID');
  final pid = parts.length > 1 ? _parseHex(parts[1], 'PID') : null;
  return devices
      .where((d) => d.vendorId == vid && (pid == null || d.productId == pid))
      .toList();
}

int _parseHex(String s, String what) {
  final v = int.tryParse(s, radix: 16);
  if (v == null) throw FormatException('$what is not valid hexadecimal: $s');
  return v;
}

int _parseNum(String? s, String what) {
  final v = s == null ? null : int.tryParse(s);
  if (v == null) {
    throw FormatException(
      '$what is not a valid integer (0x prefix = hexadecimal): $s',
    );
  }
  return v;
}

/// --data hex string → bytes (length/range validation lives at the call
/// site).
Uint8List _parseHexBytes(String hex) {
  final bytes = <int>[];
  for (var i = 0; i < hex.length; i += 2) {
    final b = int.tryParse(hex.substring(i, i + 2), radix: 16);
    if (b == null) {
      throw FormatException('--data is not a valid hex string: $hex');
    }
    bytes.add(b);
  }
  return Uint8List.fromList(bytes);
}
