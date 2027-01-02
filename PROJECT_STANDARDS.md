# Project Standards

How Zig code is written in every repository of Aura3D-Team: zvkpu, zender, zui, zound, aura3d and zlinter itself. The conventions follow the Zig standard library, so the code reads like idiomatic Zig.

`zig build lint` checks what a program can check, and `zig build test-leaks` what happens when memory runs out. Names like `missing_errdefer` below are its rules, and [section 13](#13-exceptions) says how to make an exception. Rules without a name are up to you and the reviewer.

## 1. Naming

### Files

A Zig file is a struct. The name tells the reader what kind.

| File contains | Name | Example |
|---|---|---|
| Top-level fields (the file *is* a type) | `PascalCase.zig` | `Window.zig`, `Renderer.zig`, `Gpu.zig` |
| Only functions/constants (the file is a namespace) | `snake_case.zig` | `surface.zig`, `math.zig`, `c.zig` |

### Identifiers

Zig uses three cases. The case tells the reader what the thing *is* before they read its declaration.

| Kind | Style | Example |
|---|---|---|
| Types: structs, enums, unions, opaque types | `PascalCase` | `Renderer`, `RenderPass`, `Color` |
| Error sets | `PascalCase` | `pub const Error = error{...}` |
| Error values | `PascalCase` | `error.OutOfMemory`, `error.WgpuPipeline` |
| Functions that return a `type` | `PascalCase` | `fn List(comptime T: type) type` |
| Variables and constants of type `type` | `PascalCase` | `const Window = @import("Window.zig");` |
| Functions | `camelCase` | `createPipeline`, `beginFrame` |
| Variables, parameters, struct fields | `snake_case` | `frame_count`, `clear_color` |
| Constants (non-type values) | `snake_case` | `max_frames`, `default_width` |
| Enum values | `snake_case` | `.triangle_list`, `.clear` |
| Namespace files and namespace structs (no fields) | `snake_case` | `surface.zig`, `std.mem` |

#### How to choose, in short

- **`PascalCase`: "is it a type?"** If the name refers to a type, or a function that returns one, or an error, use `PascalCase`. If you can write `x: Name`, it is `PascalCase`.
- **`camelCase`: "is it a function you call?"** Any normal function or method, including `init`, `deinit`, and `getTime`.
- **`snake_case`: everything else.** Plain values, fields, parameters, constants, enum values, and namespaces.

#### Details that trip people up

- **Constants are not `SCREAMING_CASE`.** Zig does not use it. Write `max_frames`, not `MAX_FRAMES`.
- **Acronyms are treated as words.** Write `HttpClient`, `GpuDevice`, `parseUrl`, `Uri`. Do not write `HTTPClient` or `parseURL`.
- **Enum values and error values differ.** Enum values are `snake_case` (`.out_of_memory`), error values are `PascalCase` (`error.OutOfMemory`).
- **A function that returns a type is `PascalCase`, not `camelCase`**, because the result is used as a type: `const Items = List(u32);`.
- **A function returning a struct instance is still `camelCase`.** Only functions returning `type` use `PascalCase`.
- **Files follow the same split:** a file with fields is a type (`Window.zig`), a file without fields is a namespace (`surface.zig`). See the Files table above.
- **Do not repeat the type in the name.** Inside `Window.zig`, write `Window.init`, not `Window.initWindow`, and `window.title`, not `window.window_title`.
- **Names from C keep their C spelling.** `c.wgpuDeviceCreateRenderPipeline` and `c.WGPUColor` stay as the header declares them. Wrap them in your own Zig-named functions and types, so C style stays inside `c.zig` and the wrapper layer.
- **Single-letter names** are acceptable only for tiny scopes (`i`, `x`, `y`) or for `comptime T: type`.
- **Unused or private names** are not prefixed with an underscore. To discard a value, assign it to `_`.

Checked by `naming` and `file_name`. Where the code does not show whether something is a type, both cases pass. A field or parameter that holds a function may be named like one: it is called like one.

#### Quick example

```zig
const Renderer = @import("Renderer.zig");   // type            -> PascalCase

const max_frames = 3;                       // constant value  -> snake_case

pub const Error = error{ OutOfMemory, DeviceLost }; // error set and values -> PascalCase

const Mode = enum { windowed, fullscreen }; // type PascalCase, values snake_case

pub fn Pool(comptime T: type) type {        // returns a type  -> PascalCase
    return struct { items: []T, count: usize }; // fields -> snake_case
}

pub fn beginFrame(frame_index: usize) !void {} // function camelCase, parameter snake_case
```

## 2. File Layout

### Struct file

Order the contents of a file like this:

```zig
const Window = @This();              // 1. self-alias

const std = @import("std");          // 2. imports: std, third-party, local
const wgpu = @import("wgpu");
const Renderer = @import("Renderer.zig");

handle: *c.GLFWwindow,               // 3. fields
allocator: std.mem.Allocator,

pub const Error = error{ CreateFailed }; // 4. nested types and constants

pub fn init(allocator: std.mem.Allocator) Error!Window {} // 5. init/deinit first,
pub fn deinit(self: *Window) void {}                      //    then the public API

fn helper() void {}                  // 6. private helpers last

test "Window init" {}                // 7. tests at the bottom
```

### Namespace file

No fields. Start with imports, then constants, then public functions, then private helpers, then tests.

### Rules

- One major type per file. Small helper types may be nested inside the owning struct.
- Import the type, not the module, when the file is a struct: `const Window = @import("Window.zig");`.
- Keep imports at the top of the file, never inside functions (`late_import`). `build.zig` may import a package where it needs it.
- Nothing public comes after the first test (`code_after_tests`). Helpers of the tests may.

## 3. Project Structure

```
build.zig
build.zig.zon
src/
  main.zig            # thin entry point: set up, run, tear down
  Window.zig
  Renderer.zig
  gpu/
    Gpu.zig           # struct: owns instance/adapter/device
    surface.zig       # namespace: surface helpers
  shaders/
    triangle.wgsl
tests/                # integration tests (when added)
```

- `main.zig` stays thin. Logic lives in the other files so it can be tested and reused.
- A directory groups a subsystem. When a subsystem needs a single public face, add a sibling `name.zig` that re-exports the files in `name/`:
  ```zig
  // gpu.zig
  pub const Gpu = @import("gpu/Gpu.zig");
  pub const surface = @import("gpu/surface.zig");
  ```
  Zig has no `mod.zig` magic, so this explicit re-export file is the idiom.
- Keep nesting shallow. Two levels is usually enough.
- A file can only `@import` files inside its own module root. Set the module root at `src/`, and use `addImport` in `build.zig` to reach anything outside it.

## 4. Dependencies Between Files

- Dependencies point one way, from low-level to high-level: `gpu` → `Renderer` → `main`. Do not create import cycles, even though Zig tolerates them (`import_cycle`). When two files need the same thing, move it into a third. Two types that point to each other are an exception to write down.
- Lower layers know nothing about higher layers. `Gpu` must not import `Renderer`.
- Wrap C libraries once. Translate the header in `build.zig` with `addTranslateC`, or declare the few functions in one file, and put Zig-friendly structs over it. No other file sees C.

## 5. Memory and Resource Management

- Take a `std.mem.Allocator` as a parameter. A library never uses a global allocator (`global_allocator`).
- Every `init` has a matching `deinit`. `init` returns the value, and `deinit` takes `*T` (`deinit_pointer`).
- Store an allocator in a struct only if the struct needs it after `init`.
- Use `errdefer` right after each acquisition so a failed `init` cleans up what it already created (`missing_errdefer`). Do not acquire two things in one `.{ ... }`: nothing can release the first when the second fails. Examples and tools may leave this to the end of the program.
- Never return a pointer to a local variable, a slice of a local array, or what a `defer` frees (`dangling_return`).
- Do not keep a pointer to a local variable in something that outlives the function (`dangling_store`). `init` returns a copy, so nothing in it may point to itself: with `self.allocator = self.arena.allocator()` it points to where `self` was. Make the allocator when it is needed.
- The `interface` of a reader or writer finds its file by its own address. Take `&file_writer.interface`, never a copy (`copied_interface`).
- `deinit` releases every field that owns something (`unreleased_field`). If an arena has it, say so in the field's documentation.
- Do not use what was freed, nor free it twice (`use_after_free`). An `errdefer` still runs after the code freed the same thing by hand.
- A list or a map that grows may move its elements. Do not keep a pointer into it meanwhile, nor grow it in a loop over its items (`stale_pointer`): keep the index, or get the pointer again. In `list.items[i] = try self.grow()` the place is found first, so put the value in a constant.
- Fill an `undefined` variable in the next statement (`undefined_use`). Arrays that a loop fills are fine. A field that defaults to `undefined` needs a comment that says who sets it (`undefined_field`).
- `@constCast`, `@volatileCast`, `@ptrFromInt` and `@setRuntimeSafety` turn off a check of the compiler. Say in a comment why it holds without it (`unsafe_builtin`).
- Use an arena allocator for data that shares a single lifetime (per-frame or per-load).
- `deinit` releases resources in the reverse order of acquisition.
- Never use a mutex (`mutex`). Share state through atomics and lock-free structures. What must run one call at a time takes turns through zvkpu's `Serial`.

## 6. Errors

- Define small, named error sets per module (`pub const Error = error{...}`) for public APIs.
- Inferred error sets (`!T`) are fine for private helpers.
- Propagate with `try`. Handle with `catch` only where the program can act on the error.
- `catch {}` hides a failure. Outside of `deinit`, `defer` and `errdefer` it needs a comment that says why nothing can be done (`ignored_error`).
- Do not use `unreachable` or `@panic` for conditions that depend on external input. Anywhere else, say in a comment why it cannot happen (`undocumented_panic`). `comptime unreachable` needs none: the compiler proves it.

### Data from outside

A file, a network message or a user's text may be broken on purpose. Release builds without safety checks do not stop at a wrong cast or an overflow: they go on and corrupt memory. In a library file that reads such data:

- `@intCast`, `@intFromFloat`, `@fromBackingInt` and `@enumFromInt` need a check or a comment that says what bounds the value (`unchecked_cast`). Prefer `std.math.cast`, which gives null, or `std.math.lossyCast`, which clamps.
- The size of an allocation must not overflow, or what is allocated is smaller than what is written (`unchecked_size`). Use `std.math.mul`, `std.math.add` and `std.math.sub`.
- Check an index before using it, and give counts a limit, so that a small file cannot ask for gigabytes.

## 7. Comptime and Generics

- Generic types are functions returning `type`, written in their own file when non-trivial.
- Prefer plain runtime code. Use `comptime` when it removes duplication or catches errors at compile time, not for cleverness.

## 8. Tests

- Put unit tests at the bottom of the file they cover.
- Name tests by behavior: `test "init fails on zero size"`.
- Run every test in the module from the root file:
  ```zig
  test {
      std.testing.refAllDecls(@This());
  }
  ```
- Tests that need several modules, a GPU, or the filesystem go in `tests/`.
- Use `std.testing.allocator` so leaks fail the test. Pass it on, rather than an arena, or nothing can be found.
- `zig build test-leaks` runs every test again for each allocation it makes, and lets that one fail. Nothing may leak or crash then, and the error has to be `error.OutOfMemory`: `catch return error.InvalidFile` around something that allocates tells the user that a good file is broken. So a test frees what it made with `defer` or `errdefer` right away too, and uses `try` rather than `.?` on what an allocation gave.

## 9. Formatting and Documentation

- `zig build lint -- --fix` formats as `zig fmt` does (`format`), and code that does not parse is reported (`syntax`). Formatting is not negotiable or discussed in review.
- Use `///` doc comments on every `pub` declaration of a library (`undocumented_pub`). Describe what it does and who owns the returned resources. One comment may cover a block of constants. `init`, `deinit`, other names for something documented, one-line enums and error sets need none.
- Use `//` comments to explain *why*, not *what*.
- Mark open work with `TODO(name):` and a reason (`todo_owner`).
- A library logs through `std.log.scoped`, never `std.debug.print` (`debug_print`).

## 10. Build

- `build.zig` defines the modules, the executable, and the test and run steps.
- Declare dependencies in `build.zig.zon` with a pinned version/hash.
- Split code into a separate module only when it has its own dependencies, needs reuse, or needs a compiler-enforced boundary. Otherwise keep one module with a clean folder structure.

## 11. Shaders and Assets

- Shaders live in `src/shaders/`, one file per shader, named after what they draw (`triangle.wgsl`).
- Embed them with `@embedFile` so the binary has no runtime path dependency.
- Zig and WGSL share data through an `extern struct`. Name every byte of it: where the shader has a gap, add a field such as `padding: u32 = 0` (`hidden_padding`). A gap without a name is never set, and the two sides may not agree where it is.

## 12. Commits

- Use short, imperative commit subjects with a type prefix, matching the existing history: `Added:`, `Updated:`, `Fixed:`, `Removed:`.
- One logical change per commit.

## 13. Exceptions

A rule serves the code, so sometimes the code is right. Say why, next to it:

```zig
// lint: allow(import_cycle) a widget points to the interface that owns it
const Ui = @import("Ui.zig");
```

- It counts for its own line, or for the next line of code when it stands alone. Written as `//! lint: allow(...)` at the top of a file, it counts for the whole file.
- The reason is part of it. A comment without one is reported, and so is one that nothing needs any more (`allow`).
- Rules that ask for a comment, such as `ignored_error`, take a plain one: `save() catch {}; // the next frame tries again`.
