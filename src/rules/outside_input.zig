//! Numbers from outside: in files, a wrong length or index is an attack, not a mistake. A release build without safety
//! checks turns an illegal cast or an overflowed size into memory corruption.
//!
//! These look only at files of libraries that read data: the ones that call a function of `readers`, or C code that
//! decodes for them.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Token = Ast.TokenIndex;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

const readers = [_][]const u8{
    "readInt",        "readVarInt",           "takeInt",    "takeStruct", "bytesToValue",
    "parseFromSlice", "parseFromSliceLeaky",  "parseFloat", "parseInt",   "parseUnsigned",
    "readFileAlloc",  "readFileAllocOptions", "peekStruct",
};
const casts = [_][]const u8{ "@intCast", "@intFromFloat", "@fromBackingInt", "@enumFromInt" };
/// The size is their last argument, but for `allocSentinel`.
const allocations = [_][]const u8{
    "alloc",        "alignedAlloc",         "allocSentinel",              "ensureTotalCapacity",
    "initCapacity", "ensureUnusedCapacity", "ensureTotalCapacityPrecise", "realloc",
    "resize",
};

/// Reports casts and sizes that data from outside could break.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    if (source.kind != .library or !readsData(source)) return;
    for (0..source.tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        const token = source.tree.nodeMainToken(node);
        if (source.isTest(token) or source.isExplained(token)) continue;
        var two: [2]Node.Index = undefined;
        var one: [1]Node.Index = undefined;
        if (source.tree.builtinCallParams(&two, node)) |arguments| {
            const builtin = source.tree.tokenSlice(token);
            if (!Source.isOneOf(builtin, &casts) or arguments.len == 0 or isBounded(source, arguments[0])) continue;
            try c.report(.unchecked_cast, token, "{s} is illegal if the value does not fit: use `std.math.cast` or `lossyCast`, or say in a comment what bounds it", .{builtin});
        } else if (source.tree.fullCall(&one, node)) |call| {
            const callee = source.tree.lastToken(call.ast.fn_expr);
            if (source.tree.tokenTag(callee) != .identifier or !Source.isOneOf(source.name(callee), &allocations)) continue;
            if (call.ast.params.len == 0 or source.isExplained(callee)) continue;
            const from_end: usize = if (std.mem.eql(u8, source.name(callee), "allocSentinel")) 2 else 1;
            if (call.ast.params.len < from_end) continue;
            if (overflowIn(source, call.ast.params[call.ast.params.len - from_end])) |operator|
                try c.report(.unchecked_size, operator, "this size can overflow, and what is allocated is then too small or far too large: use `std.math.mul`, `add` or `sub`, or say in a comment what bounds it", .{});
        }
    }
}

fn readsData(source: *const Source) bool {
    for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        const token: Token = @intCast(i);
        switch (tag) {
            .identifier => if (Source.isOneOf(source.name(token), &readers) and !source.isTest(token)) return true,
            .keyword_extern => if (source.isAt(token + 1, &.{.keyword_fn})) return true,
            else => {},
        }
    }
    return false;
}

/// `@min(x, limit)` and `clamp(x, low, high)` are the check, and so are `x % 256` and `x & 0xff`.
fn isBounded(source: *const Source, value: Node.Index) bool {
    const tree = &source.tree;
    const first = tree.firstToken(value);
    if (source.isBuiltin(first, "@min") or source.isBuiltin(first, "@mod") or source.isBuiltin(first, "@rem")) return true;
    switch (tree.nodeTag(value)) {
        .mod => return isFixed(source, tree.nodeData(value).node_and_node[1], max_depth),
        .bit_and => {
            const a, const b = tree.nodeData(value).node_and_node;
            return isFixed(source, a, max_depth) or isFixed(source, b, max_depth);
        },
        .grouped_expression => return isBounded(source, tree.nodeData(value).node_and_token[0]),
        else => {},
    }
    var one: [1]Node.Index = undefined;
    const call = tree.fullCall(&one, value) orelse return false;
    return std.mem.eql(u8, tree.tokenSlice(tree.lastToken(call.ast.fn_expr)), "clamp");
}

/// Constants made of constants.
const max_depth = 4;

/// Whether the code itself says which number it is: the compiler stops when such a one does not fit.
fn isFixed(source: *const Source, node: Node.Index, depth: usize) bool {
    const tree = &source.tree;
    if (depth == 0) return false;
    return switch (tree.nodeTag(node)) {
        .number_literal, .char_literal => true,
        .grouped_expression => isFixed(source, tree.nodeData(node).node_and_token[0], depth),
        .add, .sub, .mul, .div, .mod, .shl, .shr => {
            const a, const b = tree.nodeData(node).node_and_node;
            return isFixed(source, a, depth) and isFixed(source, b, depth);
        },
        .identifier => isFixed(source, source.declared(source.name(tree.nodeMainToken(node)), tree.nodeMainToken(node)) orelse return false, depth - 1),
        else => source.isBuiltin(tree.firstToken(node), "@sizeOf") and tree.nodeTag(node) != .field_access,
    };
}

/// The operator that could, in `size` or in the constant it names.
fn overflowIn(source: *const Source, size: Node.Index) ?Token {
    const tree = &source.tree;
    if (tree.nodeTag(size) == .identifier) {
        const token = tree.nodeMainToken(size);
        const value = source.declared(source.name(token), token) orelse return null;
        if (source.isExplained(tree.firstToken(value))) return null;
        return if (tree.nodeTag(value) == .identifier) null else overflowIn(source, value);
    }
    const where = source.span(size);
    for (0..tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        switch (tree.nodeTag(node)) {
            .mul, .add, .sub, .shl, .mul_wrap, .add_wrap, .sub_wrap => {},
            else => continue,
        }
        if (where.contains(tree.nodeMainToken(node)) and !isFixed(source, node, max_depth)) return tree.nodeMainToken(node);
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

test "sizes are found wherever they are, and fixed numbers are fine" {
    try Check.expect(check, "src/a.zig",
        \\fn read(gpa: Allocator, bytes: []const u8) !void {
        \\    const n = std.mem.readInt(u32, bytes[0..4], .little);
        \\    _ = try gpa.allocSentinel(u8, n * 4, 0);
        \\    _ = try gpa.alloc(u8, n - 4);
        \\    const size = n * 4;
        \\    _ = try gpa.alloc(u8, size);
        \\    const checked = n * 4; // `init` refuses more than a thousand
        \\    _ = try gpa.alloc(u8, checked);
        \\    _ = try list.initCapacity(gpa, n + 1);
        \\    _ = try gpa.alloc(u8, 4 * 4);
        \\    _ = try gpa.alloc(u8, max * @sizeOf(u32));
        \\    const a: u8 = @intCast(n % 256);
        \\    const b: u8 = @intCast(n & 0xff);
        \\    const c: u8 = @intCast(n % n);
        \\    const d: Kind = @enumFromInt(n);
        \\}
        \\const max = 4 * 1024;
    , &.{
        .{ 3, .unchecked_size }, .{ 4, .unchecked_size },  .{ 5, .unchecked_size },
        .{ 9, .unchecked_size }, .{ 14, .unchecked_cast }, .{ 15, .unchecked_cast },
    });
}

test "files that read nothing cast as they like" {
    try Check.expect(check, "src/a.zig", "fn a(x: u32) u8 { return @intCast(x); }", &.{});
}
