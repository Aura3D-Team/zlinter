//! Numbers from outside: in files, a wrong length or index is an attack, not a mistake. A release build without safety
//! checks turns an illegal cast or an overflowed size into memory corruption.
//!
//! These look only at files of libraries that read data: the ones that call a function of `readers`, or C code that
//! decodes for them.

const std = @import("std");
const Ast = std.zig.Ast;
const Token = Ast.TokenIndex;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

const readers = [_][]const u8{
    "readInt",        "readVarInt",           "takeInt",    "takeStruct", "bytesToValue",
    "parseFromSlice", "parseFromSliceLeaky",  "parseFloat", "parseInt",   "parseUnsigned",
    "readFileAlloc",  "readFileAllocOptions", "peekStruct",
};
const casts = [_][]const u8{ "@intCast", "@intFromFloat", "@fromBackingInt" };
const allocations = [_][]const u8{ "alloc", "alignedAlloc", "allocSentinel", "realloc", "resize", "ensureTotalCapacity" };

/// Reports casts and sizes that data from outside could break.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    if (source.kind != .library or !readsData(source)) return;
    for (0..source.tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        const token = source.tree.nodeMainToken(node);
        if (source.isTest(token) or source.isExplained(token)) continue;
        var two: [2]Ast.Node.Index = undefined;
        var one: [1]Ast.Node.Index = undefined;
        if (source.tree.builtinCallParams(&two, node)) |arguments| {
            const builtin = source.tree.tokenSlice(token);
            if (!isOneOf(builtin, &casts) or arguments.len == 0 or isBounded(source, arguments[0])) continue;
            try c.report(.unchecked_cast, token, "{s} is illegal if the value does not fit: use `std.math.cast` or `lossyCast`, or say in a comment what bounds it", .{builtin});
        } else if (source.tree.fullCall(&one, node)) |call| {
            const callee = source.tree.lastToken(call.ast.fn_expr);
            if (source.tree.tokenTag(callee) != .identifier or !isOneOf(source.name(callee), &allocations)) continue;
            if (call.ast.params.len == 0 or source.isExplained(callee)) continue;
            const size = source.span(call.ast.params[call.ast.params.len - 1]);
            if (overflowIn(source, size)) |operator|
                try c.report(.unchecked_size, operator, "this size can overflow, and what is allocated is then too small: use `std.math.mul` or `add`, or say in a comment what bounds it", .{});
        }
    }
}

fn readsData(source: *const Source) bool {
    for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        const token: Token = @intCast(i);
        switch (tag) {
            .identifier => if (isOneOf(source.name(token), &readers) and !source.isTest(token)) return true,
            .keyword_extern => if (source.isAt(token + 1, &.{.keyword_fn})) return true,
            else => {},
        }
    }
    return false;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |each| if (std.mem.eql(u8, name, each)) return true;
    return false;
}

/// `@min(x, limit)` and `clamp(x, low, high)` are the check.
fn isBounded(source: *const Source, value: Ast.Node.Index) bool {
    const first = source.tree.firstToken(value);
    if (source.isBuiltin(first, "@min") or source.isBuiltin(first, "@mod") or source.isBuiltin(first, "@rem")) return true;
    var one: [1]Ast.Node.Index = undefined;
    const call = source.tree.fullCall(&one, value) orelse return false;
    return std.mem.eql(u8, source.tree.tokenSlice(source.tree.lastToken(call.ast.fn_expr)), "clamp");
}

fn overflowIn(source: *const Source, where: Source.Span) ?Token {
    for (0..source.tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        switch (source.tree.nodeTag(node)) {
            .mul, .add, .shl, .mul_wrap, .add_wrap => if (where.contains(source.tree.nodeMainToken(node))) return source.tree.nodeMainToken(node),
            else => {},
        }
    }
    return null;
}

test "files that read data check what they cast and allocate" {
    const text =
        \\fn read(gpa: Allocator, bytes: []const u8) !void {
        \\    const width = std.mem.readInt(u32, bytes[0..4], .little);
        \\    const small: u8 = @intCast(width);
        \\    const smaller: u8 = @intCast(@min(width, 255));
        \\    const first: u8 = @intCast(width); // `init` refuses more than 255
        \\    const pixels = try gpa.alloc(u8, width * 4);
        \\    const checked = try gpa.alloc(u8, try std.math.mul(usize, width, 4));
        \\}
    ;
    try Check.expect(check, "src/a.zig", text, &.{ .{ 3, .unchecked_cast }, .{ 6, .unchecked_size } });
    try Check.expect(check, "examples/a.zig", text, &.{});
}

test "files that read nothing cast as they like" {
    try Check.expect(check, "src/a.zig", "fn a(x: u32) u8 { return @intCast(x); }", &.{});
}
