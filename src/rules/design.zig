//! What the standard asks of a library, beyond correct code.

const std = @import("std");
const Token = std.zig.Ast.TokenIndex;
const Check = @import("../Check.zig");

/// Reports locks everywhere, and what only an app may do in libraries.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        const token: Token = @intCast(i);
        if (tag != .identifier or source.isTest(token)) continue;
        const is_member = token > 0 and source.tree.tokenTag(token - 1) == .period;
        if (!is_member) continue;
        const name = source.name(token);
        for ([_][]const u8{ "Mutex", "RwLock" }) |lock| if (std.mem.eql(u8, name, lock))
            try c.report(.mutex, token, "no locks: share state through atomics, or let one thread own it", .{});
        if (source.kind != .library) continue;
        for ([_][]const u8{ "page_allocator", "c_allocator", "smp_allocator" }) |global| if (std.mem.eql(u8, name, global))
            try c.report(.global_allocator, token, "take a `std.mem.Allocator` as a parameter: the caller picks which", .{});
        if (std.mem.eql(u8, name, "print") and token >= 2 and std.mem.eql(u8, source.tree.tokenSlice(token - 2), "debug"))
            try c.report(.debug_print, token, "use `std.log.scoped`, which the app can filter and redirect", .{});
    }
    for (source.functions) |function| {
        if (!std.mem.eql(u8, function.name, "deinit")) continue;
        var parameters = function.proto.iterate(&source.tree);
        const self = parameters.next() orelse continue;
        const type_node = self.type_expr orelse continue;
        if (source.tree.fullPtrType(type_node) == null)
            try c.report(.deinit_pointer, source.tree.firstToken(type_node), "`deinit` takes a pointer, so that no copy stays in use", .{});
    }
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
        \\}
    ;
    try Check.expect(check, "src/a.zig", text, &.{
        .{ 1, .global_allocator }, .{ 2, .mutex }, .{ 3, .deinit_pointer }, .{ 4, .debug_print },
    });
    try Check.expect(check, "examples/a.zig", text, &.{ .{ 2, .mutex }, .{ 3, .deinit_pointer } });
}
