//! Errors that vanish, and panics nobody justified.

const std = @import("std");
const Check = @import("../Check.zig");

/// Reports dropped errors and panics that no comment explains.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        const token: std.zig.Ast.TokenIndex = @intCast(i);
        switch (tag) {
            .keyword_catch, .keyword_else => {
                const has_payload = source.isAt(token + 1, &.{ .pipe, .identifier, .pipe });
                // `else {}` belongs to an `if`. Only `else |_| {}` drops an error.
                if (tag == .keyword_else and !has_payload) continue;
                const body = if (has_payload) token + 4 else token + 1;
                if (!source.isAt(body, &.{ .l_brace, .r_brace })) continue;
                if (source.isTest(token) or source.isCleanup(token)) continue;
                if (source.isExplained(token) or source.isExplained(body + 1)) continue;
                try c.report(.ignored_error, token, "this error is dropped: handle it, or say in a comment why nothing can be done", .{});
            },
            .keyword_unreachable, .builtin, .identifier => {
                if (tag == .builtin and !source.isBuiltin(token, "@panic")) continue;
                // `std.debug.panic`, called.
                if (tag == .identifier and !(source.isAt(token -| 2, &.{ .identifier, .period, .identifier, .l_paren }) and
                    std.mem.eql(u8, source.name(token), "panic") and std.mem.eql(u8, source.name(token -| 2), "debug"))) continue;
                // The compiler proves that one.
                if (token > 0 and source.tree.tokenTag(token - 1) == .keyword_comptime) continue;
                if (source.kind == .build or source.isTest(token) or source.isExplained(token)) continue;
                try c.report(.undocumented_panic, token, "say in a comment why this cannot happen, or return an error", .{});
            },
            else => {},
        }
    }
}

test "dropped errors need a reason, except in cleanup" {
    try Check.expect(check, "src/a.zig",
        \\fn a() void {
        \\    save() catch {};
        \\    save() catch {}; // the next frame tries again
        \\    save() catch {
        \\        // the next frame tries again
        \\    };
        \\    if (load()) |_| {} else |_| {}
        \\    if (is_ready) {} else {}
        \\    defer save() catch {};
        \\    save() catch |err| {};
        \\}
        \\fn deinit() void {
        \\    save() catch {};
        \\}
    , &.{ .{ 2, .ignored_error }, .{ 7, .ignored_error }, .{ 10, .ignored_error } });
}

test "panics need a reason" {
    try Check.expect(check, "src/a.zig",
        \\fn a(x: u32) u32 {
        \\    return switch (x) {
        \\        0 => unreachable,
        \\        1 => unreachable, // `init` refuses it
        \\        2 => comptime unreachable,
        \\        // `init` refuses it
        \\        3 => @panic("three"),
        \\        4 => std.debug.panic("{d}", .{x}),
        \\        else => @panic("more"),
        \\    };
        \\}
        \\test {
        \\    unreachable;
        \\}
    , &.{ .{ 3, .undocumented_panic }, .{ 8, .undocumented_panic }, .{ 9, .undocumented_panic } });
}
