//! What the standard asks of a library, beyond correct code.

const std = @import("std");
const Token = std.zig.Ast.TokenIndex;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

/// Reports locks everywhere, and what only an app may do in libraries.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        const token: Token = @intCast(i);
        if (tag != .identifier or source.isTest(token)) continue;
        const is_member = token > 0 and source.tree.tokenTag(token - 1) == .period;
        if (!is_member) continue;
        const name = source.name(token);
        if (Source.isOneOf(name, &.{ "Mutex", "RwLock" }))
            try c.report(.mutex, token, "no locks: share state through atomics, or let one thread own it", .{});
        if (source.kind != .library) continue;
        if (Source.isOneOf(name, &.{ "brk_allocator", "c_allocator", "page_allocator", "raw_c_allocator", "smp_allocator", "wasm_allocator" }))
            try c.report(.global_allocator, token, "take a `std.mem.Allocator` as a parameter: the caller picks which", .{});
        if (std.mem.eql(u8, name, "print") and token >= 2 and isDebug(source, token - 2))
            try c.report(.debug_print, token, "use `std.log.scoped`, which the app can filter and redirect", .{});
    }
    for (source.functions) |function| {
        if (!std.mem.eql(u8, function.name, "deinit")) continue;
        var parameters = function.proto.iterate(&source.tree);
        const self = parameters.next() orelse continue;
        const type_node = self.type_expr orelse continue;
        // `deinit(gpa)` of a namespace has no copy to take.
        const is_allocator = std.mem.endsWith(u8, source.tree.tokenSlice(source.tree.lastToken(type_node)), "Allocator");
        if (source.tree.fullPtrType(type_node) == null and !is_allocator)
            try c.report(.deinit_pointer, source.tree.firstToken(type_node), "`deinit` takes a pointer, so that no copy stays in use", .{});
    }
}

/// `std.debug`, also as `const debug = std.debug;` by any name.
fn isDebug(source: *const Source, token: Token) bool {
    if (source.tree.tokenTag(token) != .identifier) return false;
    if (std.mem.eql(u8, source.name(token), "debug")) return true;
    const value = source.declared(source.name(token), token) orelse return false;
    return source.tree.nodeTag(value) == .field_access and
        std.mem.eql(u8, source.name(source.tree.lastToken(value)), "debug");
}

test "libraries take allocators, log, and share without locks" {
    const text =
        \\const gpa = std.heap.page_allocator;
        \\lock: std.Io.Mutex,
        \\pub fn deinit(self: A) void {
        \\    std.debug.print("bye", .{});
        \\}
        \\pub fn print(self: *A) void {
        \\    writer.print("fine", .{});
        \\    d.print("no", .{});
        \\}
        \\const d = std.debug;
        \\const other = std.heap.wasm_allocator;
        \\const pool = struct { fn deinit(gpa: Allocator) void {} };
    ;
    try Check.expect(check, "src/a.zig", text, &.{
        .{ 1, .global_allocator }, .{ 2, .mutex },             .{ 3, .deinit_pointer }, .{ 4, .debug_print },
        .{ 8, .debug_print },      .{ 11, .global_allocator },
    });
    try Check.expect(check, "examples/a.zig", text, &.{ .{ 2, .mutex }, .{ 3, .deinit_pointer } });
}
