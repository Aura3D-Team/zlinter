# zlinter

The code standard of Aura3D-Team's Zig repositories, and the program that checks it.

- [PROJECT_STANDARDS.md](PROJECT_STANDARDS.md) is the one copy of the standard, for every repository.
- `zig build lint` checks it: bugs and vulnerabilities first, then design, names, comments and formatting.
- `zig build test-leaks` finds what the code does wrong when memory runs out, with the tests a repository already has.

The linter uses the parser of the Zig compiler (`std.zig.Ast`) and nothing else, and checks a repository in well under a second.

```
src/Clip.zig:66:51: error: @intFromFloat is illegal if the value does not fit: use `std.math.cast` or `lossyCast`, or say in a comment what bounds it [unchecked_cast]
src/Clip.zig:67:58: error: this size can overflow, and what is allocated is then too small: use `std.math.mul` or `add`, or say in a comment what bounds it [unchecked_size]
2 problems in 11 files
```

## Rules

| Bugs and vulnerabilities | |
|---|---|
| `missing_errdefer` | something acquired that leaks when a later step fails |
| `dangling_return` | a pointer to a local variable, returned |
| `unchecked_cast`, `unchecked_size` | numbers from a file that could make a cast illegal or an allocation too small |
| `ignored_error` | `catch {}` without a reason |
| `undocumented_panic` | `unreachable` or `@panic` without a reason |
| `undefined_use`, `undefined_field` | `undefined` that may be read before it is set |
| `hidden_padding` | bytes of an `extern struct` that no field names: a shader or a file gets what was in memory |
| `unsafe_builtin` | `@constCast`, `@ptrFromInt`, `@setRuntimeSafety` and the like without a reason |

| Design | |
|---|---|
| `import_cycle` | files that import each other |
| `global_allocator`, `debug_print` | a library that decides for its app |
| `mutex` | a lock |
| `deinit_pointer` | a `deinit` that takes a copy |

| Reading | |
|---|---|
| `naming`, `file_name` | the wrong case |
| `late_import`, `code_after_tests` | things out of place |
| `undocumented_pub`, `todo_owner` | missing comments |
| `format` | what `zig fmt` would change |

`zig build run -- --rules` prints them all. [PROJECT_STANDARDS.md](PROJECT_STANDARDS.md) says why each exists and what to do instead.

## Use it

In `build.zig.zon`, lazy, so that only the developers of the package download it:

```zig
.zlinter = .{ .path = "../zlinter", .lazy = true },
```

At the end of `build` in `build.zig`:

```zig
if (b.isRoot()) if (b.lazyDependency("zlinter", .{ .optimize = .ReleaseSafe })) |zlinter| {
    const lint = b.addRunArtifact(zlinter.artifact("zlinter"));
    lint.addPassthruArgs();
    b.step("lint", "Check the code against PROJECT_STANDARDS.md (-- --fix formats it)").dependOn(&lint.step);

    const leaks = b.addTest(.{ .root_module = module, .test_runner = .{ .path = zlinter.namedLazyPath("leak_runner"), .mode = .simple } });
    b.step("test-leaks", "Run the tests with each allocation failing in turn").dependOn(&b.addRunArtifact(leaks).step);
};
```

`lazyDependency` rather than `lazyImport`: that one stops the build of everybody who does not have zlinter.

| Command | |
|---|---|
| `zig build lint` | check the package. Fails when something is wrong |
| `zig build lint -- --fix` | format the files first |
| `zig build lint -- --only naming` | one rule |
| `zig build test-leaks` | the tests, with each allocation failing in turn |

A finding that is right the way it is gets a comment with the reason:

```zig
// lint: allow(import_cycle) a widget points to the interface that owns it
const Ui = @import("Ui.zig");
```

## Leaks

`std.testing.allocator` reports what leaks when a test goes well. Most leaks are elsewhere: something fails halfway, and what was made before stays. `zig build test-leaks` counts the allocations of a test, then runs it once for each, and lets that one fail. The tests stay as they are.

```
error: "a text field types, selects and undoes" leaks when allocation 7 of 32 fails:
src/text/Edit.zig:132:32: in replace
src/widgets/TextField.zig:56:22: in init
```

It reports what leaks, what crashes, and errors other than `OutOfMemory`: those tell the user that a good file is broken. It stops at a crash, so the tests after it come once that is fixed. It sees what the tests reach and what comes from `std.testing.allocator`: not the malloc of C code, nor objects of the GPU.

## What the linter cannot see

The parser knows how code is written, not what its types are. So `missing_errdefer` goes by names such as `alloc`, `create` and `init`, and `unchecked_cast` cannot tell that a value is small. A clean run does not prove that nothing leaks or overflows: `test-leaks` and the validation layers still have to.

## Build

Needs Zig 0.17.1.

| Command | |
|---|---|
| `zig build` | the program, in `zig-out/bin` |
| `zig build run -- ../zui` | check a folder |
| `zig build test` | unit tests: each rule on code that breaks it and code that does not |
| `zig build test-leaks` | the same, with each allocation failing in turn |
| `zig build lint` | check this repository with itself |

To add a rule: a field and a line in `src/rule.zig`, the check in `src/rules/` with a test, and its name in PROJECT_STANDARDS.md. A test fails if the standard does not mention it.

```
src/
  main.zig            # the command line: finds the files, prints the findings
  Linter.zig          # runs every check over every file
  Source.zig          # one parsed file: comments, functions, tests, what encloses a token
  Check.zig           # what a check gets, and how it reports
  Allow.zig           # `lint: allow` comments
  rule.zig            # the names of the rules
  import_cycles.zig   # the one check that needs all files
  rules/              # the others, by topic
tools/
  leak_runner.zig     # the test runner of `test-leaks`
```

Licensed under [Apache-2.0](LICENSE).
