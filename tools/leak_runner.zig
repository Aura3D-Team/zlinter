//! A test runner that finds what leaks when memory runs out. It counts the allocations of each test, then runs the test
//! once per allocation, and that one fails. The tests stay as they are. In `build.zig`:
//!
//! ```zig
//! if (b.isRoot()) if (b.lazyImport(@This(), "zlinter")) |zlinter| zlinter.addSteps(b, &.{module});
//! ```
//!
//! What it reports, for each run:
//! - something from `std.testing.allocator` was not freed: an `errdefer` is missing
//! - a crash: a test that uses `.?` or `catch unreachable` on what may now be missing, or code that does
//! - an error other than `OutOfMemory`: the caller is told that its file is broken when only the memory ran out
//!
//! It only sees `std.testing.allocator`: not the malloc of C code, nor objects of the GPU. And a function that hides the
//! failure, as `catch return false` does, passes: nobody can tell that it gave up.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Alignment = std.mem.Alignment;

/// Of one test, in full. One missing `errdefer` can fail the run of every later allocation.
const max_reported = 3;

/// The test that runs, for messages from anywhere.
var test_name: []const u8 = "";
var test_allocations: usize = 0;
/// Whether something was printed about this run.
var is_reported = false;
/// Findings of this test.
var found: usize = 0;

/// What the tests print and log is about failures they did not expect: not interesting here.
var is_quiet: std.atomic.Value(bool) = .init(false);

pub fn main(init: std.process.Init.Minimal) void {
    var tests_found: usize = 0;
    var tests_skipped: usize = 0;
    var failures: usize = 0;
    for (builtin.test_functions) |test_fn| {
        test_name = test_fn.name;
        found = 0;
        const normal = run(init, test_fn, null);
        test_allocations = normal.allocations;
        if (normal.err) |err| {
            if (err == error.SkipZigTest) {
                tests_skipped += 1;
                continue;
            }
            std.debug.print("error: \"{s}\" fails with all the memory it wants: {t}. See `zig build test`\n", .{ test_name, err });
            found += 1;
        } else for (0..normal.allocations) |index| {
            const outcome = run(init, test_fn, index);
            // With threads, not every run allocates as often.
            if (!Failing.has_failed.load(.monotonic)) continue;
            failures += 1;
            if (outcome.err) |err| if (!isExpected(err)) report("gives error.{t} instead of error.OutOfMemory", .{err});
        }
        if (found > max_reported) std.debug.print("{d} more like this in \"{s}\"\n\n", .{ found - max_reported, test_name });
        tests_found += @intFromBool(found != 0);
    }
    if (tests_found != 0) {
        std.debug.print("{d} of {d} tests have problems when memory runs out\n", .{ tests_found, builtin.test_functions.len });
        std.process.exit(1);
    }
    const tests_run = builtin.test_functions.len - tests_skipped;
    std.debug.print("{d} tests: nothing leaks with any of {d} allocations failing\n", .{ tests_run, failures });
    if (tests_skipped != 0) std.debug.print("{d} tests were skipped, so nothing is known about what they test\n", .{tests_skipped});
}

/// For `std.testing.fuzz`, which looks for it here: what the test is given, and nothing at all.
pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    for (options.corpus) |input| {
        var given: testing.Smith = .{ .in = input };
        try testOne(context, &given);
    }
    var empty: testing.Smith = .{ .in = "" };
    try testOne(context, &empty);
}

const Outcome = struct { err: ?anyerror, allocations: usize };

/// Runs the test with a new allocator, and reports what leaks. `fail_at` counts from 0, null fails nothing.
fn run(init: std.process.Init.Minimal, test_fn: std.lang.TestFn, fail_at: ?usize) Outcome {
    Failing.reset(fail_at);
    is_reported = false;
    testing.allocator_instance = .init(Failing.allocator, .{ .canary = 0xc3a701ba, .check_write_after_free = true });
    // Otherwise it takes small ones out of a bigger one, which does not fail. Now each is one of `Failing`.
    testing.allocator_instance.large_alloc_threshold = 0;
    testing.io_instance = .init(std.heap.page_allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
    testing.environ = init.environ;

    is_quiet.store(true, .monotonic);
    const err: ?anyerror = if (test_fn.func()) |_| null else |err| err;
    testing.io_instance.deinit();
    is_quiet.store(false, .monotonic);
    const allocations = Failing.count.load(.monotonic);
    // Logs each leak: see `log`.
    _ = testing.allocator_instance.deinit();
    return .{ .err = err, .allocations = allocations };
}

/// `std.testing.expect...` finds a result it did not expect, which is right. And `std.Io.Writer.Allocating` can only say
/// `WriteFailed`.
fn isExpected(err: anyerror) bool {
    return err == error.OutOfMemory or err == error.WriteFailed or std.mem.startsWith(u8, @errorName(err), "Test");
}

/// Once per run, with the allocation that failed.
fn report(comptime problem: []const u8, args: anytype) void {
    if (is_reported) return;
    is_reported = true;
    found += 1;
    if (found > max_reported) return;
    std.debug.print("error: \"{s}\" " ++ problem, .{test_name} ++ args);
    const index = Failing.index orelse return std.debug.print(", with no allocation failing\n", .{});
    std.debug.print(" when allocation {d} of {d} fails:\n{f}\n", .{ index + 1, test_allocations, Failing.trace() });
}

/// Pages, so that a use after free stops the test, except for the one allocation that fails.
const Failing = struct {
    var index: ?usize = null;
    var count: std.atomic.Value(usize) = .init(0);
    var has_failed: std.atomic.Value(bool) = .init(false);
    var trace_buffer: [16]usize = @splat(0);
    var trace_len: usize = 0;

    const pages = std.heap.page_allocator;
    const allocator: std.mem.Allocator = .{
        .ptr = pages.ptr,
        .vtable = &.{
            .alloc = alloc,
            // Never in place, so that each growth is an allocation that can fail.
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = pages.vtable.free,
        },
    };

    fn reset(fail_at: ?usize) void {
        index = fail_at;
        count.store(0, .monotonic);
        has_failed.store(false, .monotonic);
        trace_len = 0;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        if (count.fetchAdd(1, .monotonic) != index) return pages.vtable.alloc(context, len, alignment, return_address);
        const captured = std.debug.captureCurrentStackTrace(.{ .first_address = return_address }, &trace_buffer);
        trace_len = @min(captured.return_addresses.len, trace_buffer.len);
        has_failed.store(true, .monotonic);
        return null;
    }

    fn trace() std.debug.FormatStackTrace {
        return .{ .stack_trace = .{ .return_addresses = trace_buffer[0..trace_len], .skipped = .none } };
    }
};

// What Zig looks for in the root file

pub const std_options: std.Options = .{ .logFn = log };

/// Leaks reach the log. The rest is what the tests log.
fn log(comptime _: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (scope != .SafeAllocator) return;
    report("leaks", .{});
    if (found <= max_reported) std.debug.print(format ++ "\n", args);
}

/// `std.debug.print` writes here.
pub const std_options_debug_io: std.Io = .{ .userdata = stderr_io.userdata, .vtable = &stderr_vtable };
const stderr_io = std.Io.Threaded.global_single_threaded.io();
const stderr_vtable = vtable: {
    var vtable = stderr_io.vtable.*;
    vtable.lockStderr = lockStderr;
    break :vtable vtable;
};

fn lockStderr(userdata: ?*anyopaque, mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
    const locked = try stderr_io.vtable.lockStderr(userdata, mode);
    if (!is_quiet.load(.monotonic)) return locked;
    nowhere = .{ .io = stderr_io, .file = .stderr(), .interface = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
    return .{ .file_writer = &nowhere, .terminal_mode = .no_color };
}

/// Only for who has the lock.
var nowhere: std.Io.File.Writer = undefined; // `lockStderr` sets it

fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    writer.end = 0;
    var len = data[data.len - 1].len * splat;
    for (data[0 .. data.len - 1]) |bytes| len += bytes.len;
    return len;
}

pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(message: []const u8, first_address: ?usize) noreturn {
    onCrash();
    std.debug.defaultPanic(message, first_address);
}

pub const debug = struct {
    pub fn handleSegfault(address: ?usize, name: []const u8, context: ?std.debug.CpuContextPtr) noreturn {
        onCrash();
        std.debug.defaultHandleSegfault(address, name, context);
    }
};

/// The process ends here, and with it the tests that come after this one.
fn onCrash() void {
    is_quiet.store(false, .monotonic);
    found = 0;
    report("crashes", .{});
}
