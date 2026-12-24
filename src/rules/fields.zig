//! Fields that own something, in a type with a `deinit` that does not mention them.

const std = @import("std");
const Node = std.zig.Ast.Node;
const Token = std.zig.Ast.TokenIndex;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

/// How many calls deep `deinit` may release something.
const max_depth = 3;

/// Reports what `deinit` forgets.
pub fn check(c: Check) Check.Error!void {
    const tree = &c.source.tree;
    try container(c, tree.rootDecls());
    for (1..tree.nodes.len) |i| {
        var two: [2]Node.Index = undefined;
        const declaration = tree.fullContainerDecl(&two, c.source.nodeAt(i)) orelse continue;
        if (tree.tokenTag(declaration.ast.main_token) == .keyword_struct) try container(c, declaration.ast.members);
    }
}

fn container(c: Check, members: []const Node.Index) Check.Error!void {
    const source = c.source;
    const release = deinitOf(source, members) orelse return;
    const count = c.findings.items.len;
    for (members) |member| {
        const field = source.tree.fullContainerField(member) orelse continue;
        const token = field.ast.main_token;
        const type_name = try ownerName(c, field.ast.type_expr.unwrap() orelse continue) orelse continue;
        const is_released = isMentioned(source, release.span, source.name(token), max_depth);
        // An arena beside them frees the others.
        if (is_released and std.mem.eql(u8, type_name, "ArenaAllocator")) return c.findings.shrinkRetainingCapacity(count);
        if (is_released or isInArena(source, field.firstToken())) continue;
        try c.report(.unreleased_field, token, "`deinit` does not release this `{s}`", .{type_name});
    }
}

/// The documentation says that an arena has it.
fn isInArena(source: *const Source, field: Token) bool {
    var token = field;
    while (token > 0 and source.tree.tokenTag(token - 1) == .doc_comment) {
        token -= 1;
        if (std.ascii.findIgnoreCase(source.tree.tokenSlice(token), "arena") != null) return true;
    }
    return false;
}

/// The function `deinit` among the members of a type.
pub fn deinitOf(source: *const Source, members: []const Node.Index) ?Source.Function {
    for (members) |member| for (source.functions) |function| {
        const is_member = function.span.first == source.tree.firstToken(member) and function.span.last == source.tree.lastToken(member);
        if (is_member and std.mem.eql(u8, function.name, "deinit")) return function;
    };
    return null;
}

/// The name of a type that has to be released: a list or a map of `std`, or a file of this package with a `deinit`.
fn ownerName(c: Check, node: Node.Index) Check.Error!?[]const u8 {
    const source = c.source;
    const tree = &source.tree;
    switch (tree.nodeTag(node)) {
        .optional_type => return ownerName(c, tree.nodeData(node).node),
        .identifier => {
            const name = source.name(tree.nodeMainToken(node));
            for (tree.rootDecls()) |member| {
                const declaration = tree.fullVarDecl(member) orelse continue;
                if (!std.mem.eql(u8, source.name(declaration.ast.mut_token + 1), name)) continue;
                const value = declaration.ast.init_node.unwrap() orelse return null;
                const path = try source.importAt(c.arena, tree.firstToken(value)) orelse return null;
                return if (c.owners.contains(path) and tree.nodeTag(value) != .field_access) name else null;
            }
            return null;
        },
        .field_access => {
            const name = source.name(tree.nodeData(node).node_and_token[1]);
            for ([_][]const u8{ "ArrayList", "ArrayListUnmanaged", "MultiArrayList", "ArenaAllocator" }) |owner|
                if (std.mem.eql(u8, name, owner)) return name;
            return if (std.mem.find(u8, name, "HashMap") != null) name else null;
        },
        else => {},
    }
    var one: [1]Node.Index = undefined;
    const call = tree.fullCall(&one, node) orelse return null;
    // A generic type of this package may be anything.
    return if (tree.nodeTag(call.ast.fn_expr) == .field_access) ownerName(c, call.ast.fn_expr) else null;
}

/// In `where`, or in a function of this file that it calls.
fn isMentioned(source: *const Source, where: Source.Span, name: []const u8, depth: usize) bool {
    for (where.first..where.last + 1) |i| {
        const token: Token = @intCast(i);
        if (source.tree.tokenTag(token) != .identifier) continue;
        if (std.mem.eql(u8, source.name(token), name)) return true;
        if (depth == 0 or token == where.first + 1 or !source.isAt(token + 1, &.{.l_paren})) continue;
        for (source.functions) |function| {
            if (function.span.first == where.first or !std.mem.eql(u8, function.name, source.name(token))) continue;
            if (isMentioned(source, function.span, name, depth - 1)) return true;
        }
    }
    return false;
}
