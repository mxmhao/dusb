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
  expect(code, 0, reason: 'demo 动作不该走失败路径');
  return out;
}

/// --version line-structure normalization: the version token and the
/// parenthesized prose paragraph (rewritten per milestone) become
/// placeholders; drift in the `dusb ` prefix or the parenthesis shape
/// still goes red.
String _normalizeVersion(String out) => out.replaceAllMapped(
  RegExp(r'^dusb \S+（.*）$', multiLine: true),
  (m) => 'dusb <VERSION>（<STATUS>）',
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
  test('--demo 列表：P1 列表行形态（lsusb 字段同形、无 Bus 列 §3.1.3）', () async {
    expect(await _runDemo(['--demo']), _golden('demo-list.txt'));
  });

  test('--demo -v：描述符树全形态（嵌套缩进 / 附注 / (driver) 行 / 字符串索引）', () async {
    expect(await _runDemo(['-v', '--demo']), _golden('demo-verbose.txt'));
  });

  test('--demo control in：请求回显 + 结果行（§3.4.1）', () async {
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

  test('--demo control out：SET_REPORT 形态回显 + ACK 行', () async {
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

  test('--demo watch：P5 事件行形态（时间戳归一；§3.3 断线补显 + (port) 锚点）', () async {
    final out = await _runDemo(['watch', '--demo']);
    expect(_normalizeWatchStamps(out), _golden('demo-watch.txt'));
  }, timeout: const Timeout(Duration(seconds: 10)));

  group('0158 辅助面：', () {
    test('--help：usage 体 + 退出码 0', () async {
      final (out, code) = await _runCli(['--help']);
      expect(code, 0);
      expect(out, _golden('help-usage.txt'));
    });

    test('--version：行结构归一（版本号 + 括号散文段占位）+ 退出码 0', () async {
      final (out, code) = await _runCli(['--version']);
      expect(code, 0);
      expect(_normalizeVersion(out), _golden('version.txt'));
    });
  });

  group('0158 用法错误面（退出码 2 + stdout = usage 体；stderr 人话行不逐字钉）：', () {
    // All these paths share the same stdout: the error branch's prose
    // goes to stderr while the usage body goes to stdout, byte-identical
    // to --help's stdout (the error branches in bin/dusb.dart share
    // _printUsage) — reusing the help-usage.txt golden also pins the
    // usage body itself.
    void expectUsageError(String description, List<String> args) {
      test(description, () async {
        final (out, code) = await _runCli(args);
        expect(code, 2, reason: '用法错误须置退出码 2（§4）');
        expect(out, _golden('help-usage.txt'), reason: 'stdout 须为 usage 体');
      });
    }

    expectUsageError('未知选项（parser.parse FormatException 路径）', ['-x']);
    // args 2.7's mandatory validation is lazy (throws only on
    // ArgResults.option access) — the CLI validates -d up front
    // instead (see the comment in bin/dusb.dart _runControl), so a
    // missing -d routes down the usage path like other argument
    // errors.
    expectUsageError('control 完参缺 -d（显式前置校验，参数错归一 usage 路径）', [
      'control',
      'in',
      '--request',
      '0',
      '--length',
      '2',
    ]);
    expectUsageError('control 缺 -d + --demo 组合（参数错优先于 demo）', [
      'control',
      'in',
      '--request',
      '0',
      '--length',
      '2',
      '--demo',
    ]);
    expectUsageError('control 缺位置参数方向（FormatException 路径）', [
      'control',
      '-d',
      '0951:1666',
      '--request',
      '0',
      '--length',
      '2',
      '--demo',
    ]);
    expectUsageError('control in 缺 --length（参数错优先于 --demo 组合）', [
      'control',
      '-d',
      '0951:1666',
      'in',
      '--request',
      '0',
      '--demo',
    ]);
    expectUsageError('control --request 非整数（_parseNum 解析失败）', [
      'control',
      '-d',
      '0951:1666',
      'in',
      '--request',
      'zz',
      '--length',
      '2',
    ]);
    expectUsageError('control --request 超域（域校验 > 0xff）', [
      'control',
      '-d',
      '0951:1666',
      'in',
      '--request',
      '256',
      '--length',
      '2',
    ]);
    expectUsageError('control out --data 奇数长度（hex 前置校验）', [
      'control',
      '-d',
      '0951:1666',
      'out',
      '--request',
      '0',
      '--data',
      'abc',
    ]);
    expectUsageError('list -d 坏十六进制（--demo 组合，零硬件）', ['--demo', '-d', 'zz']);
    expectUsageError('list -d PID 段坏十六进制（--demo 组合）', [
      '--demo',
      '-d',
      '0951:zz',
    ]);
    expectUsageError('watch -d 坏十六进制（真路径同步段预解析，先于订阅不挂死）', [
      'watch',
      '-d',
      'zz',
    ]);
    expectUsageError(
      'watch -d PID 段坏十六进制（预解析两段全查——0158 修复原 VID-only 漏入事件回调形态）',
      ['watch', '-d', '0951:zz'],
    );
    expectUsageError('control out --data 坏 hex 值（字节级解析前置——0158 修复原回显后内联解析形态）', [
      'control',
      '-d',
      '0951:1666',
      'out',
      '--request',
      '0',
      '--data',
      '00zz',
    ]);
    expectUsageError('control out --data 坏 hex 值 + --demo 组合（参数错优先于 demo）', [
      'control',
      '-d',
      '0951:1666',
      'out',
      '--request',
      '0',
      '--data',
      '00zz',
      '--demo',
    ]);
  });

  test('0158 control 无匹配设备：退出码 1（真路径；stderr 人话行以 stdout 回显行旁证）', () async {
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
    expect(code, 1, reason: '运行错误须置退出码 1（§4）');
    expect(
      out,
      '→ control in standard/device request 00 value 0000 index 0000 '
      'length 2\n',
    );
  });

  group('0158 -d VID[:PID] 过滤面：', () {
    test('命中 VID 形态（--demo -d 0951 → 主锚一行）', () async {
      expect(
        await _runDemo(['--demo', '-d', '0951']),
        _golden('demo-filter-vid.txt'),
      );
    });

    test('命中 VID:PID 形态（--demo -d 16c0:05e1 → 手柄一行）', () async {
      expect(
        await _runDemo(['--demo', '-d', '16c0:05e1']),
        _golden('demo-filter-vidpid.txt'),
      );
    });

    test('不命中：零行输出 + 退出码 0（list 路径空集非错误）', () async {
      final (out, code) = await _runCli(['--demo', '-d', '0951:9999']);
      expect(code, 0);
      expect(out, '');
    });

    test('watch 命中 VID:PID（--demo；时间戳归一）', () async {
      final (out, code) = await _runCli(['watch', '--demo', '-d', '16c0:05e1']);
      expect(code, 0);
      expect(_normalizeWatchStamps(out), _golden('demo-watch-filter.txt'));
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('watch 不命中：回退主锚演示（输出 = demo-watch 金样，时间戳归一）', () async {
      final (out, code) = await _runCli(['watch', '--demo', '-d', '0951:9999']);
      expect(code, 0);
      expect(_normalizeWatchStamps(out), _golden('demo-watch.txt'));
    }, timeout: const Timeout(Duration(seconds: 10)));
  });
}
