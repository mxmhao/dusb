// Full-chain demo of the dusb Android fromFd seam — the "bridge lives
// in the application layer" example:
//
// - Kotlin side (MainActivity): UsbManager device discovery + the
//   permission dialog + `UsbDeviceConnection.getFileDescriptor()`
//   handing the fd over;
// - Dart side (this file + probe.dart): `UsbDeviceHandle.openFromFd(fd)`
//   takes it over → the handle chain (descriptors / control transfers /
//   bulk) is identical to the three desktop platforms; enumeration /
//   hotplug / listBuses throw UnsupportedError on Android — device
//   discovery belongs to this shell's application-layer bridge.
//
// The hardware-run driver is the "run probe (incl. unplug)" button
// (log lines go to both the flutter run console and the in-app log).
import 'package:dusb/dusb.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'probe.dart';

void main() {
  runApp(const FromFdDemoApp());
}

class FromFdDemoApp extends StatelessWidget {
  const FromFdDemoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(title: 'dusb fromFd demo', home: _DemoPage());
  }
}

class _DemoPage extends StatefulWidget {
  const _DemoPage();

  @override
  State<_DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<_DemoPage> {
  static const _channel = MethodChannel('dusb.example/android_fromfd');
  final _log = <String>[];
  final _vidCtrl = TextEditingController(text: 'CAFE');
  final _pidCtrl = TextEditingController(text: '4002');
  bool _busy = false;

  /// Log-area capacity cap (entries): newest on top (insert(0)), tail
  /// trimmed past the cap — the streaming firmware's cyclic reads stay
  /// bounded even with probe-side throttling (uncapped, scrolling back
  /// to old logs takes forever).
  static const _logCap = 400;

  void _say(String line) {
    debugPrint(line);
    setState(() {
      _log.insert(0, line.length > 200 ? '${line.substring(0, 200)}…' : line);
      if (_log.length > _logCap) {
        _log.removeRange(_logCap, _log.length);
      }
    });
  }

  (int, int) get _vidPid => (
    int.tryParse(_vidCtrl.text, radix: 16) ?? -1,
    int.tryParse(_pidCtrl.text, radix: 16) ?? -1,
  );

  Future<void> _guarded(Future<void> Function() fn) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await fn();
    } catch (e) {
      _say('demo: FAIL — \$e');
    } finally {
      setState(() => _busy = false);
    }
  }

  Future<void> _listDevices() => _guarded(() async {
    final list = await _channel.invokeMethod<List<Object?>>('listDevices');
    _say('demo: ${list?.length ?? 0} USB device(s) on the UsbManager side');
    for (final d in list?.cast<Map>() ?? const <Map>[]) {
      final vid = (d['vid'] as num).toInt();
      final pid = (d['pid'] as num).toInt();
      _say(
        'demo:   ${vid.toRadixString(16)}:${pid.toRadixString(16)} ${d['name']}',
      );
    }
  });

  /// Minimal permission-flow + openFromFd chain (the README example's
  /// in-shell counterpart).
  Future<void> _quickOpen() => _guarded(() async {
    final (vid, pid) = _vidPid;
    final fd = (await _channel.invokeMethod<int>('openDevice', {
      'vid': vid,
      'pid': pid,
    }))!;
    final handle = await UsbDeviceHandle.openFromFd(fd);
    _say(
      'demo: openFromFd OK — '
      'vid=0x${handle.deviceDescriptor.vendorId.toRadixString(16)} '
      'configs=${handle.configurations.length} '
      'speed=${handle.speed}',
    );
    await handle.close();
    _say('demo: close teardown done (fd closed)');
  });

  /// Hardware-run driver: the four red-line items + a full-surface lite
  /// pass (manual unplug step included).
  Future<void> _runProbe() => _guarded(() async {
    final (vid, pid) = _vidPid;
    _say(
      'demo: permission flow → openDevice vid=\$vid pid=\$pid (dialog is user-confirmed when unauthorized)',
    );
    final fd = (await _channel.invokeMethod<int>('openDevice', {
      'vid': vid,
      'pid': pid,
    }))!;
    _say('demo: fd=\$fd handed over → openFromFd');
    // Unsupported-surface demo (Android subset):
    try {
      await listDevices();
      _say('demo: unexpected — listDevices not rejected on Android?');
    } on UnsupportedError {
      _say('demo: unsupported-face OK (listDevices → UnsupportedError)');
    }
    final allPass = await runAndroidFromFdProbe(fd, log: _say);
    _say('demo: probe finished ${allPass ? 'ALL PASS' : 'HAS FAIL'}');
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('dusb · openFromFd full chain')),
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _vidCtrl,
                    decoration: const InputDecoration(labelText: 'VID (hex)'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _pidCtrl,
                    decoration: const InputDecoration(labelText: 'PID (hex)'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: _listDevices,
                  child: const Text('List devices (UsbManager)'),
                ),
                OutlinedButton(
                  onPressed: _quickOpen,
                  child: const Text('Permission flow + openFromFd'),
                ),
                FilledButton(
                  onPressed: _busy ? null : _runProbe,
                  child: const Text('Run probe (incl. unplug)'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                itemCount: _log.length,
                itemBuilder: (_, i) =>
                    Text(_log[i], style: const TextStyle(fontSize: 12)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
