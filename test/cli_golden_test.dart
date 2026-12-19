// Golden freeze of the `--demo` output format.
//
// The format baseline was fixed line-by-line against real `lsusb -v`
// output (usbutils 017): nested indentation, attribute-note
// parenthesization, real string indexes, wMaxPacketSize multiplier
// bits. Changing the output format requires a ticket; the goldens live
// in test/fixtures/cli/.
//
// Harness: call runCli() from bin/dusb.dart directly (the testable
// body — main carries the explicit exit semantics of the real CLI
// entry and must not be assumed in-process), with print captured
// through a zone — no process boundary. Watch event-line timestamps
// are clock-coupled, so they are normalized to [HH:MM:SS] before
// comparison (the line structure is what is pinned).
//
// Error and help surfaces: usage body / exit codes 2, 1, 0 per path /
// --version / control argument errors / -d filtering (hit / miss / bad
// format). --version is pinned by line-structure normalization (the
// version token and the parenthesized prose paragraph become
// placeholders — prose evolution stays green while prefix/parenthesis
// drift goes red; same idea as the watch timestamp normalization).
// stderr is not zone-capturable (the print spec covers stdout only),
// so human-readable error lines are verified via exit code plus
// stdout-side evidence, not pinned verbatim.
// Two deliberately untested faces: the `_SilentUsageError` branch at
// the end of runCli's catch has zero throw sites (an untestable dead
// branch), and the `-v` deep-view per-device open failure setting exit
// code 1 cannot be constructed deterministically (it needs a real
// device whose open fails; the CLI calls the public API with no fake
// injection seam).
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import '../bin/dusb.dart' as cli;

/// Common harness: captures the (stdout, exit code) pair (stderr is not
/// zone-capturable, see the header — error prose lines are not pinned
/// verbatim). Zero-line output normalizes to '' (print carries a
/// newline per line; empty output leaves no trailing newline).
Future<(String, int)> _runCli(List<String> args) async {
  exitCode = 0;
  final lines = <String>[];
  await runZoned(
    () => cli.runCli(args),
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => lines.add(line),
    ),
  );
  return (lines.isEmpty ? '' : '${lines.join('\n')}\n', exitCode);
}

/// Demo success paths must not set a non-zero exit code (frozen
/// together with the goldens).
Future<String> _runDemo(List<String> args) async {
  final (out, code) = await _runCli(args);
  expect(code, 0, reason: 'demo actions must not take the failure path');
  return out;
}

/// --version line-structure normalization: the version token and the
/// parenthesized prose paragraph (rewritten per milestone) become
/// placeholders; drift in the `dusb ` prefix or the parenthesis shape
/// still goes red.
String _normalizeVersion(String out) => out.replaceAllMapped(
  RegExp(r'^dusb \S+ \(.*\)$', multiLine: true),
  (m) => 'dusb <VERSION> (<STATUS>)',
);

/// Watch event-line timestamp normalization: clock values become
/// [HH:MM:SS] placeholders.
String _normalizeWatchStamps(String out) => out.replaceAllMapped(
  RegExp(r'^\[\d{2}:\d{2}:\d{2}\]', multiLine: true),
  (m) => '[HH:MM:SS]',
);

String _golden(String name) => File(
  'test/fixtures/cli/$name',
).readAsStringSync(); // package-root relative (dart test working directory)

void main() {
  test(
    '--demo list: P1 list-line shape (lsusb field parity, no Bus column)',
    () async {
      expect(await _runDemo(['--demo']), _golden('demo-list.txt'));
    },
  );

  test(
    '--demo -v: full descriptor-tree shape (nested indentation / attribute notes / (driver) lines / string indexes)',
    () async {
      expect(await _runDemo(['-v', '--demo']), _golden('demo-verbose.txt'));
    },
  );

  test('--demo control in: request echo + result line', () async {
    expect(
      await _runDemo([
        'control',
        '-d',
        '0951:1666',
        'in',
        '--request',
        '0',
        '--length',
        '2',
        '--demo',
      ]),
      _golden('demo-control-in.txt'),
    );
  });

  test('--demo control out: SET_REPORT shape echo + ACK line', () async {
    expect(
      await _runDemo([
        'control',
        '-d',
        '16c0:05e1',
        'out',
        '--type',
        'class',
        '--recipient',
        'interface',
        '--request',
        '0x09',
        '--value',
        '0x0201',
        '--index',
        '0',
        '--data',
        '0003ff05',
        '--demo',
      ]),
      _golden('demo-control-out.txt'),
    );
  });

  test(
    '--demo watch: P5 event-line shape (timestamps normalized; disconnect backfill + (port) anchor)',
    () async {
      final out = await _runDemo(['watch', '--demo']);
      expect(_normalizeWatchStamps(out), _golden('demo-watch.txt'));
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );

  group('auxiliary surfaces:', () {
    test('--help: usage body + exit code 0', () async {
      final (out, code) = await _runCli(['--help']);
      expect(code, 0);
      expect(out, _golden('help-usage.txt'));
    });

    test(
      '--version: line-structure normalization (version token + parenthesized prose paragraph as placeholders) + exit code 0',
      () async {
        final (out, code) = await _runCli(['--version']);
        expect(code, 0);
        expect(_normalizeVersion(out), _golden('version.txt'));
      },
    );
  });

  group(
    'usage-error surface (exit code 2 + stdout = usage body; stderr prose lines not pinned verbatim):',
    () {
      // All these paths share the same stdout: the error branch's prose
      // goes to stderr while the usage body goes to stdout, byte-identical
      // to --help's stdout (the error branches in bin/dusb.dart share
      // _printUsage) — reusing the help-usage.txt golden also pins the
      // usage body itself.
      void expectUsageError(String description, List<String> args) {
        test(description, () async {
          final (out, code) = await _runCli(args);
          expect(code, 2, reason: 'usage errors must set exit code 2');
          expect(
            out,
            _golden('help-usage.txt'),
            reason: 'stdout must be the usage body',
          );
        });
      }

      expectUsageError('unknown option (parser.parse FormatException path)', [
        '-x',
      ]);
      // args 2.7's mandatory validation is lazy (throws only on
      // ArgResults.option access) — the CLI validates -d up front
      // instead (see the comment in bin/dusb.dart _runControl), so a
      // missing -d routes down the usage path like other argument
      // errors.
      expectUsageError(
        'control complete args missing -d (explicit up-front validation, argument errors route to the usage path)',
        ['control', 'in', '--request', '0', '--length', '2'],
      );
      expectUsageError(
        'control missing -d combined with --demo (argument error takes precedence over demo)',
        ['control', 'in', '--request', '0', '--length', '2', '--demo'],
      );
      expectUsageError(
        'control missing the positional direction argument (FormatException path)',
        [
          'control',
          '-d',
          '0951:1666',
          '--request',
          '0',
          '--length',
          '2',
          '--demo',
        ],
      );
      expectUsageError(
        'control in missing --length (argument error takes precedence over the --demo combination)',
        ['control', '-d', '0951:1666', 'in', '--request', '0', '--demo'],
      );
      expectUsageError(
        'control --request non-integer (_parseNum parse failure)',
        [
          'control',
          '-d',
          '0951:1666',
          'in',
          '--request',
          'zz',
          '--length',
          '2',
        ],
      );
      expectUsageError('control --request out of range (range check > 0xff)', [
        'control',
        '-d',
        '0951:1666',
        'in',
        '--request',
        '256',
        '--length',
        '2',
      ]);
      expectUsageError(
        'control out --data odd length (hex up-front validation)',
        [
          'control',
          '-d',
          '0951:1666',
          'out',
          '--request',
          '0',
          '--data',
          'abc',
        ],
      );
      expectUsageError(
        'list -d bad hexadecimal (--demo combination, zero hardware)',
        ['--demo', '-d', 'zz'],
      );
      expectUsageError(
        'list -d PID segment bad hexadecimal (--demo combination)',
        ['--demo', '-d', '0951:zz'],
      );
      expectUsageError(
        'watch -d bad hexadecimal (real-path synchronous pre-parsing, before subscribing so it cannot hang)',
        ['watch', '-d', 'zz'],
      );
      expectUsageError(
        'watch -d PID segment bad hexadecimal (pre-parse checks both segments — the former VID-only form leaked into the event callback)',
        ['watch', '-d', '0951:zz'],
      );
      expectUsageError(
        'control out --data bad hex value (byte-level parsing up front — the former form parsed inline after the echo)',
        [
          'control',
          '-d',
          '0951:1666',
          'out',
          '--request',
          '0',
          '--data',
          '00zz',
        ],
      );
      expectUsageError(
        'control out --data bad hex value combined with --demo (argument error takes precedence over demo)',
        [
          'control',
          '-d',
          '0951:1666',
          'out',
          '--request',
          '0',
          '--data',
          '00zz',
          '--demo',
        ],
      );
    },
  );

  test(
    'control no matching device: exit code 1 (real path; stderr prose evidenced by the stdout echo line)',
    () async {
      // 0951:1666 is the primary demo anchor id; the match set is always
      // empty on machines without that hardware. The runtime-error branch
      // prints no usage body — stdout holding exactly one echo line is
      // the stdout-side evidence for "prose to stderr, no usage".
      final (out, code) = await _runCli([
        'control',
        '-d',
        '0951:1666',
        'in',
        '--request',
        '0',
        '--length',
        '2',
      ]);
      expect(code, 1, reason: 'runtime errors must set exit code 1');
      expect(
        out,
        '→ control in standard/device request 0x00 value 0x0000 index 0x0000 '
        'length 2\n',
      );
    },
  );

  group('-d VID[:PID] filter surface:', () {
    test('VID form hit (--demo -d with a bare VID → one primary-anchor line)', () async {
      expect(
        await _runDemo(['--demo', '-d', '0951']),
        _golden('demo-filter-vid.txt'),
      );
    });

    test('VID:PID form hit (--demo -d 16c0:05e1 → one gamepad line)', () async {
      expect(
        await _runDemo(['--demo', '-d', '16c0:05e1']),
        _golden('demo-filter-vidpid.txt'),
      );
    });

    test(
      'no hit: zero-line output + exit code 0 (an empty set on the list path is not an error)',
      () async {
        final (out, code) = await _runCli(['--demo', '-d', '0951:9999']);
        expect(code, 0);
        expect(out, '');
      },
    );

    test('watch VID:PID hit (--demo; timestamps normalized)', () async {
      final (out, code) = await _runCli(['watch', '--demo', '-d', '16c0:05e1']);
      expect(code, 0);
      expect(_normalizeWatchStamps(out), _golden('demo-watch-filter.txt'));
    }, timeout: const Timeout(Duration(seconds: 10)));

    test(
      'watch no hit: falls back to the primary-anchor demo (output = demo-watch golden, timestamps normalized)',
      () async {
        final (out, code) = await _runCli([
          'watch',
          '--demo',
          '-d',
          '0951:9999',
        ]);
        expect(code, 0);
        expect(_normalizeWatchStamps(out), _golden('demo-watch.txt'));
      },
      timeout: const Timeout(Duration(seconds: 10)),
    );
  });
}
