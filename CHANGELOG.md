# Changelog

## [1.0.0] - 2027-01-01

Breaking: one call in `build.zig` gives the steps `lint` and `test-leaks`, instead of ten lines: `zlinter.addSteps(b, &.{module})`.

- Exit codes say what happened: 0 clean, 1 problems, 2 it could not run. Also `--help` and `--version`.
- `--fix` never leaves half a file behind.
- Every syntax error of a file is shown, and findings always come in the same order.
- Rules know which name a line means: variables, captures and parameters that only look alike no longer count.
- The leak runner takes `std.testing.fuzz`, and says how many tests it skipped.

## [0.1.0] - 2026-12-26

The first version.

- PROJECT_STANDARDS.md, moved here from the other repositories.
- `zig build lint`: rules for bugs, design, names, comments and formatting.
- `zig build test-leaks`: a test runner that lets each allocation of each test fail once.
- `lint: allow` comments, which need a reason and are reported once nothing needs them.
