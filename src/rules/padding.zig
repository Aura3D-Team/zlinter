//! Structs shared with shaders and files. Where a field has to start at a multiple of its alignment, the compiler leaves
//! bytes out before it. Nothing sets them, so whoever gets the struct reads what was in memory before, and a shader
//! that does not leave the same bytes out reads the wrong fields.
//!
//! Sizes come from the code alone: built-in types and what the same file declares. A struct with any other type in it
//! is checked up to there.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

/// Reports bytes of an `extern struct` that no field names.
pub fn check(c: Check) Check.Error!void {
    const tree = &c.source.tree;
    for (0..tree.nodes.len) |i| {
        var buffer: [2]Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, c.source.nodeAt(i)) orelse continue;
        if (!isExtern(tree, container, .keyword_struct) or c.source.isTest(container.ast.main_token)) continue;
        var layout: Layout = .{ .size = 0, .alignment = 1 };
        for (container.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            const next = fieldLayout(c.source, field, 0) orelse break;
            const token = field.ast.main_token;
            if (layout.paddingFor(next.alignment)) |bytes|
                try c.report(.hidden_padding, token, "{d} bytes before `{s}` belong to no field, so nothing sets them: add one, such as `padding: [{d}]u8 = @splat(0)`", .{ bytes, tree.tokenSlice(token), bytes });
            layout.append(next);
        } else if (layout.paddingFor(layout.alignment)) |bytes|
            try c.report(.hidden_padding, container.ast.main_token, "the last {d} bytes belong to no field, so nothing sets them: add one, such as `padding: [{d}]u8 = @splat(0)`", .{ bytes, bytes });
    }
}

/// In bytes.
const Layout = struct {
    size: u64,
    alignment: u64,

    const pointer: Layout = .ofNumber(8);

    fn ofNumber(size: u64) Layout {
        return .{ .size = size, .alignment = size };
    }

    fn paddingFor(self: Layout, alignment: u64) ?u64 {
        const bytes = std.mem.alignForward(u64, self.size, alignment) - self.size;
        return if (bytes == 0) null else bytes;
    }

    fn append(self: *Layout, next: Layout) void {
        self.size = std.mem.alignForward(u64, self.size, next.alignment) + next.size;
        self.alignment = @max(self.alignment, next.alignment);
    }

    /// Arrays of it have no gaps.
    fn finished(self: Layout) Layout {
        return .{ .size = std.mem.alignForward(u64, self.size, self.alignment), .alignment = self.alignment };
    }
};

/// Types in types in types. Code that parses may still declare one that contains itself.
const max_depth = 16;

fn fieldLayout(source: *const Source, field: Ast.full.ContainerField, depth: usize) ?Layout {
    var layout = typeLayout(source, field.ast.type_expr.unwrap() orelse return null, depth) orelse return null;
    if (field.ast.align_expr.unwrap()) |node| {
        const alignment = number(source, node, depth) orelse return null;
        if (!std.math.isPowerOfTwo(alignment)) return null;
        layout.alignment = alignment;
    }
    return layout;
}

/// Null for what this file does not say. On a 64-bit machine.
fn typeLayout(source: *const Source, node: Node.Index, depth: usize) ?Layout {
    if (depth == max_depth) return null;
    const tree = &source.tree;
    if (tree.fullPtrType(node) != null) return .pointer;
    if (tree.nodeTag(node) == .optional_type) return typeLayout(source, tree.nodeData(node).node, depth + 1);
    if (tree.nodeTag(node) == .array_type) {
        const array = tree.arrayType(node);
        const element = typeLayout(source, array.ast.elem_type, depth + 1) orelse return null;
        const count = number(source, array.ast.elem_count, depth + 1) orelse return null;
        return .{ .size = std.math.mul(u64, element.size, count) catch return null, .alignment = element.alignment };
    }
    if (tree.nodeTag(node) == .identifier) {
        const token = tree.nodeMainToken(node);
        const name = source.name(token);
        return builtin_types.get(name) orelse typeLayout(source, source.declared(name, token) orelse return null, depth + 1);
    }
    var buffer: [2]Node.Index = undefined;
    if (tree.builtinCallParams(&buffer, node)) |arguments| {
        if (!source.isBuiltin(tree.nodeMainToken(node), "@Vector") or arguments.len != 2) return null;
        const element = typeLayout(source, arguments[1], depth + 1) orelse return null;
        const size = std.math.mul(u64, element.size, number(source, arguments[0], depth + 1) orelse return null) catch return null;
        return .ofNumber(std.math.ceilPowerOfTwo(u64, @max(size, 1)) catch return null);
    }
    const container = tree.fullContainerDecl(&buffer, node) orelse return null;
    // `enum(u32)` and `packed struct(u32)`, which is `bitpack` from Zig 0.18 on, are what they are made of.
    if (container.ast.arg.unwrap()) |backing| return typeLayout(source, backing, depth + 1);
    const is_union = isExtern(tree, container, .keyword_union);
    if (!is_union and !isExtern(tree, container, .keyword_struct)) return null;
    var layout: Layout = .{ .size = 0, .alignment = 1 };
    for (container.ast.members) |member| {
        const next = fieldLayout(source, tree.fullContainerField(member) orelse continue, depth + 1) orelse return null;
        if (is_union)
            layout = .{ .size = @max(layout.size, next.size), .alignment = @max(layout.alignment, next.alignment) }
        else
            layout.append(next);
    }
    return layout.finished();
}

const builtin_types: std.StaticStringMap(Layout) = .initComptime(.{
    .{ "u8", Layout.ofNumber(1) },      .{ "i8", Layout.ofNumber(1) },       .{ "bool", Layout.ofNumber(1) },
    .{ "u16", Layout.ofNumber(2) },     .{ "i16", Layout.ofNumber(2) },      .{ "f16", Layout.ofNumber(2) },
    .{ "u32", Layout.ofNumber(4) },     .{ "i32", Layout.ofNumber(4) },      .{ "f32", Layout.ofNumber(4) },
    .{ "c_int", Layout.ofNumber(4) },   .{ "c_uint", Layout.ofNumber(4) },   .{ "u64", Layout.ofNumber(8) },
    .{ "i64", Layout.ofNumber(8) },     .{ "f64", Layout.ofNumber(8) },      .{ "usize", Layout.pointer },
    .{ "isize", Layout.pointer },       .{ "u128", Layout.ofNumber(16) },    .{ "i128", Layout.ofNumber(16) },
    .{ "c_short", Layout.ofNumber(2) }, .{ "c_ushort", Layout.ofNumber(2) }, .{ "c_longlong", Layout.ofNumber(8) },
    // `c_long` has 4 bytes on Windows and 8 elsewhere: no padding is right for both.
});

fn number(source: *const Source, node: Node.Index, depth: usize) ?u64 {
    if (depth == max_depth) return null;
    const token = source.tree.nodeMainToken(node);
    return switch (source.tree.nodeTag(node)) {
        .number_literal => std.fmt.parseInt(u64, source.tree.tokenSlice(token), 0) catch null,
        .identifier => number(source, source.declared(source.name(token), token) orelse return null, depth + 1),
        .mul, .add => |tag| {
            const sides = source.tree.nodeData(node).node_and_node;
            const a = number(source, sides[0], depth + 1) orelse return null;
            const b = number(source, sides[1], depth + 1) orelse return null;
            return (if (tag == .mul) std.math.mul(u64, a, b) else std.math.add(u64, a, b)) catch null;
        },
        else => null,
    };
}

fn isExtern(tree: *const Ast, container: Ast.full.ContainerDecl, kind: std.zig.Token.Tag) bool {
    const layout = container.layout_token orelse return false;
    return tree.tokenTag(layout) == .keyword_extern and tree.tokenTag(container.ast.main_token) == kind;
}

test "bytes that no field names are reported" {
    const text =
        \\const Draw = extern struct {
        \\    color: [3]f32,
        \\    model: [16]f32 align(16),
        \\};
        \\const Lights = extern struct { count: u32, address: u64 };
        \\const Step = extern struct { offset: u64, count: u32 };
        \\const Nested = extern struct { before: u32, step: Step };
        \\const Wide = extern struct { before: u32, at: @Vector(4, f32) };
        \\const Long = extern struct { rows: [3 * 1]f32, id: u128 };
    ;
    try Check.expect(check, "src/a.zig", text, &.{
        .{ 3, .hidden_padding }, .{ 5, .hidden_padding }, .{ 6, .hidden_padding }, .{ 7, .hidden_padding },
        .{ 8, .hidden_padding }, .{ 9, .hidden_padding },
    });
}

test "a struct that names all its bytes is fine" {
    const text =
        \\const max = 0x10;
        \\const Kind = enum(u32) { a, b };
        \\const Light = extern struct { position: [3]f32, kind: Kind };
        \\const Lights = extern struct {
        \\    all: [max]Light,
        \\    detail: extern union { color: [4]f16, id: u64 },
        \\    kind: Kind,
        \\    count: u32,
        \\    next: ?*Lights,
        \\};
        \\const Plain = struct { count: u32, address: u64 };
        \\const Unknown = extern struct { a: u32, b: other.Type, c: u64 };
        \\const Endless = extern struct { inner: Endless, count: u32 };
        \\fn a() void { const T = u64; const A = extern struct { a: T, b: T }; }
        \\fn b() void { const T = u32; const B = extern struct { a: u32, b: T, c: u64 }; }
    ;
    try Check.expect(check, "src/a.zig", text, &.{});
}
