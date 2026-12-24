//! Pointers that outlive what they point to: a local variable, or a value that moves when it is returned.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Token = Ast.TokenIndex;
const Check = @import("../Check.zig");
const Path = @import("../Path.zig");
const Source = @import("../Source.zig");

/// Reports pointers to local variables that leave the function, and copies of an interface.
pub fn check(c: Check) Check.Error!void {
    const tree = &c.source.tree;
    for (0..tree.nodes.len) |i| {
        const node = c.source.nodeAt(i);
        switch (tree.nodeTag(node)) {
            .@"return" => try returned(c, node),
            .assign => {
                const target, const value = tree.nodeData(node).node_and_node;
                try stored(c, target, value);
                try copied(c, value);
            },
            else => if (tree.fullVarDecl(node)) |declaration| {
                if (declaration.ast.init_node.unwrap()) |value| try copied(c, value);
            },
        }
    }
}

fn returned(c: Check, node: Node.Index) Check.Error!void {
    const source = c.source;
    const value = source.tree.nodeData(node).opt_node.unwrap() orelse return;
    if (try localBehind(c, value)) |local| try c.report(
        .dangling_return,
        local.at,
        "`{s}` ends with this function, so this points to nothing",
        .{local.name},
    );
    // `self.allocator = self.arena.allocator(); return self;`
    if (source.tree.nodeTag(value) != .identifier) return;
    const token = source.tree.nodeMainToken(value);
    const variable = localVariable(source, token) orelse return;
    if (source.tree.tokenTag(variable.ast.mut_token) != .keyword_var) return;
    const name = source.name(token);
    for (0..source.tree.nodes.len) |i| {
        const assignment = source.nodeAt(i);
        if (source.tree.nodeTag(assignment) != .assign) continue;
        const target, const pointer = source.tree.nodeData(assignment).node_and_node;
        const first = source.tree.firstToken(target);
        if (first < variable.ast.mut_token or first > token or !source.isVariable(first, name)) continue;
        if (source.tree.nodeTag(target) != .field_access) continue;
        const local = try localBehind(c, pointer) orelse continue;
        if (std.mem.eql(u8, local.name, name)) try c.report(
            .dangling_return,
            local.at,
            "`{s}` moves when line {d} returns it, and this still points to where it was",
            .{ name, source.lineOf(token) + 1 },
        );
    }
}

/// `self.name = &buffer`
fn stored(c: Check, target: Node.Index, value: Node.Index) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    const local = try localBehind(c, value) orelse return;
    const function = source.enclosingFunction(local.at) orelse return;
    const root = tree.firstToken(target);
    if (tree.nodeTag(target) == .identifier) return;
    var parameters = function.proto.iterate(tree);
    const is_parameter = while (parameters.next()) |parameter| {
        if (source.isVariable(root, source.name(parameter.name_token orelse continue))) break true;
    } else false;
    if (!is_parameter) return;
    // Set to something else before the function ends.
    const text = tree.getNodeSource(target);
    for (0..tree.nodes.len) |i| {
        const other = source.nodeAt(i);
        if (tree.nodeTag(other) != .assign or !function.span.contains(tree.nodeMainToken(other))) continue;
        const again = tree.nodeData(other).node_and_node[0];
        if (again != target and std.mem.eql(u8, tree.getNodeSource(again), text)) return;
    }
    try c.report(.dangling_store, local.at, "`{s}` ends with this function, and `{s}` still points to it", .{ local.name, text });
}

/// `const out = file_writer.interface;`
fn copied(c: Check, value: Node.Index) Check.Error!void {
    const tree = &c.source.tree;
    if (tree.nodeTag(value) != .field_access) return;
    const field = tree.nodeData(value).node_and_token[1];
    if (std.mem.eql(u8, c.source.name(field), "interface"))
        try c.report(.copied_interface, field, "a copy no longer finds what it is a part of: take `&{s}`", .{tree.getNodeSource(value)});
}

const Local = struct { name: []const u8, at: Token };

/// The local variable that `value` points to, or a field of one.
fn localBehind(c: Check, value: Node.Index) Check.Error!?Local {
    const source = c.source;
    const tree = &source.tree;
    var two: [2]Node.Index = undefined;
    if (tree.fullStructInit(&two, value)) |init| {
        for (init.ast.fields) |field| if (try localBehind(c, field)) |local| return local;
        return null;
    }
    var one: [1]Node.Index = undefined;
    const target, const is_slice = if (tree.nodeTag(value) == .address_of)
        .{ tree.nodeData(value).node, false }
    else if (tree.fullSlice(value)) |slice|
        .{ slice.ast.sliced, true }
    else if (tree.fullCall(&one, value)) |call| allocator: {
        // An allocator is a pointer to what makes it.
        if (tree.nodeTag(call.ast.fn_expr) != .field_access or call.ast.params.len != 0) return null;
        const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        if (!std.mem.eql(u8, source.name(method), "allocator")) return null;
        break :allocator .{ receiver, false };
    } else return null;

    const path = try Path.of(c.arena, source, target) orelse return null;
    const first = tree.firstToken(target);
    const variable = localVariable(source, first) orelse return null;
    // A constant may live in the program itself.
    if (tree.tokenTag(variable.ast.mut_token) != .keyword_var or variable.comptime_token != null) return null;
    // A slice may be sliced further: only an array lives here.
    if (is_slice and (path.fields.len != 0 or !source.isArray(variable))) return null;
    // Behind a pointer the fields are elsewhere.
    const is_whole = tree.nodeTag(value) == .address_of and path.fields.len == 0;
    if (!is_whole and isPointer(source, variable)) return null;
    return .{ .name = path.root, .at = tree.firstToken(value) };
}

fn isPointer(source: *const Source, declaration: Ast.full.VarDecl) bool {
    const tree = &source.tree;
    if (declaration.ast.type_node.unwrap()) |node| return tree.fullPtrType(node) != null;
    const span = source.span(declaration.ast.init_node.unwrap() orelse return false);
    // `try gpa.create(T)`, or what another function gives.
    return for (span.first..span.last + 1) |i| {
        if (source.isAt(@intCast(i), &.{ .identifier, .l_paren }) and !std.mem.eql(u8, source.name(@intCast(i)), "init")) break true;
    } else false;
}

/// The declaration in the same function that `token` names.
fn localVariable(source: *const Source, token: Token) ?Ast.full.VarDecl {
    const function = source.enclosingFunction(token) orelse return null;
    const name = source.name(token);
    for (0..source.tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        const declaration = source.tree.fullVarDecl(node) orelse continue;
        const mut_token = declaration.ast.mut_token;
        if (mut_token > token or !function.span.contains(mut_token) or !std.mem.eql(u8, source.name(mut_token + 1), name)) continue;
        const owner = source.enclosingFunction(mut_token) orelse continue;
        if (owner.span.first == function.span.first and isVisible(source, mut_token, token)) return declaration;
    }
    return null;
}

/// Whether the block with `declaration` also has `token`.
fn isVisible(source: *const Source, declaration: Token, token: Token) bool {
    var innermost: ?Source.Span = null;
    for (0..source.tree.nodes.len) |i| {
        var two: [2]Node.Index = undefined;
        if (source.tree.blockStatements(&two, source.nodeAt(i)) == null) continue;
        const span = source.span(source.nodeAt(i));
        if (span.contains(declaration) and (innermost == null or span.first > innermost.?.first)) innermost = span;
    }
    return innermost != null and innermost.?.contains(token);
}

test "pointers to local variables are not returned" {
    try Check.expect(check, "src/a.zig",
        \\fn name(n: u32) []const u8 {
        \\    var buffer: [16]u8 = @splat(0);
        \\    var rest: []const u8 = full;
        \\    if (n == 1) return rest[1..];
        \\    if (n == 2) return copy(&buffer);
        \\    if (n == 3) return buffer[0..4];
        \\    return .{ .text = &buffer };
        \\}
    , &.{ .{ 6, .dangling_return }, .{ 7, .dangling_return } });
}
