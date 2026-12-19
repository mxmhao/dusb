import 'dart:io';

import 'package:test/test.dart';

import 'helpers/package_root.dart';

void main() {
  // Anchor the probe path at the package root: a subprocess resolves
  // relative paths against its cwd, which only holds when cwd is the
  // package root; helpers/package_root.dart resolves independent of cwd
  // (walks up from the script path to package_config.json).
  final probe = packageRoot().uri
      .resolve('test/helpers/windows_raw_io_flag_probe.dart')
      .toFilePath();

  for (final entry in <String?, bool>{
    null: true,
    '0': false,
    '1': true,
    'false': false,
    'true': true,
    'invalid': true,
    // Case-sensitivity pin: the switch is an explicit string predicate,
    // so only the exact '0'/'false' disable it and 'True' falls to the
    // default-on (a defaultValue route would silently break '=0').
    'True': true,
  }.entries) {
    test(
      'RAW_IO compile-time switch ${entry.key ?? "default"} → ${entry.value}',
      () async {
        final result = await Process.run(Platform.resolvedExecutable, [
          if (entry.key != null) '-DDUSB_RAW_IO=${entry.key}',
          probe,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect('${result.stdout}'.trim(), '${entry.value}');
      },
    );
  }
}
