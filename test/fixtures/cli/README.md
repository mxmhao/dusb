# CLI goldens (frozen `--demo` output + error and auxiliary surfaces)

This directory holds the frozen CLI output fixtures compared by
[test/cli_golden_test.dart](../../cli_golden_test.dart). The five action
goldens (list / `-v` tree / control in / control out / watch) were frozen
line-by-line against real `lsusb -v` output (usbutils 017): nested
indentation, attribute-note parenthesization, real string indexes, and
wMaxPacketSize multiplier bits all follow that baseline.

**Rule: any change to the CLI output format (fields, layout, wording)
requires a tracked change** — editing the print layer in `bin/dusb.dart`
so that the goldens go red violates the freeze. The watch goldens'
`[HH:MM:SS]` is the timestamp-normalization placeholder (real output
carries clock values); `version.txt` pins the `dusb <VERSION> (<STATUS>)`
line structure with the version token and the parenthesized prose as
placeholders.

## Error and auxiliary surfaces

| Golden | Invoking action | Pinned surface |
|---|---|---|
| `help-usage.txt` | `--help` (exit 0) | The usage body (`_printUsage` hand-written three lines + blank line + `parser.usage`); every usage-error path (exit 2) reuses this body **verbatim on stdout** (the error branch's prose line goes to stderr) |
| `version.txt` | `--version` (exit 0) | The version line's **normalized structure** `dusb <VERSION> (<STATUS>)` — version token and prose paragraph become placeholders; prefix/parenthesis drift still goes red |
| `demo-filter-vid.txt` | `--demo -d` with a bare VID | `-d` VID-form hit (one line) |
| `demo-filter-vidpid.txt` | `--demo -d` with a VID:PID pair | `-d` VID:PID-form hit (one line) |
| `demo-watch-filter.txt` | `watch --demo -d 16c0:05e1` | Watch filter hit (three events, timestamps normalized); a miss falls back to the primary sample and reuses `demo-watch.txt` |

Exit-code surfaces (asserted directly, not via goldens): the fourteen
usage-error paths → 2 (stdout = the usage body); control with no matching
device on the real path → 1 (stdout is exactly the one-line request echo
— evidence that runtime errors print no usage; the stderr prose line is
not pinned verbatim, since stderr is not zone-capturable); `-d` with no
match on the list path → 0 with zero lines of output (an empty set is
not an error). Two deliberately untested faces: the `_SilentUsageError`
branch in runCli's catch has zero throw sites (a dead branch), and the
`-v` deep view's per-device open failure setting exit code 1 cannot be
constructed deterministically (it needs a real device whose open fails;
the CLI calls the public API with no fake injection seam).

The messages were re-frozen once when the CLI output was localized to
English (usage prose, demo/control/watch banner lines); the freeze
discipline above applies unchanged to the new wording.
