//! What has to be written down: what public code does, and who does open work.

const std = @import("std");
const Node = std.zig.Ast.Node;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

/// Reports public declarations without a doc comment, and open work without an owner.
pub fn check(c: Check) Check.Error!void {
    if (c.source.kind == .library) try documentedAll(c, c.source.tree.rootDecls());
    for (c.source.lines, 1..) |line, number| if (line.comment) |comment| try openWork(c, comment, number);
    for (c.source.tree.tokens.items(.tag), 0..) |tag, i| switch (tag) {
        .doc_comment, .container_doc_comment => {
            const token: std.zig.Ast.TokenIndex = @intCast(i);
            try openWork(c, c.source.tree.tokenSlice(token)["///".len..], c.source.lineOf(token) + 1);
        },
        else => {},
    };
}

fn openWork(c: Check, text: []const u8, line: usize) Check.Error!void {
    const comment = std.mem.trim(u8, text, " \t\r");
    const is_owned = std.mem.startsWith(u8, comment, "TODO(") and std.mem.find(u8, comment, "):") != null;
    const is_open = for ([_][]const u8{ "TODO", "FIXME", "XXX" }) |mark| {
        // `XXXL` is a size.
        if (std.mem.startsWith(u8, comment, mark) and (comment.len == mark.len or !std.ascii.isAlphanumeric(comment[mark.len]))) break true;
    } else false;
    if (is_open and !is_owned) try c.findings.append(c.arena, .{
        .path = c.source.path,
        .line = line,
        .column = 1,
        .rule = .todo_owner,
        .message = "write `TODO(name): reason`, so that somebody does it",
    });
}

/// A comment covers the constants right below its own too, up to an empty line:
///
///     /// The colors of the axes.
///     pub const red = ...
///     pub const green = ...
fn documentedAll(c: Check, nodes: []const Node.Index) Check.Error!void {
    const source = c.source;
    var last_covered: ?usize = null;
    for (nodes) |node| {
        const first = source.tree.firstToken(node);
        const is_constant = source.tree.fullVarDecl(node) != null;
        const has_comment = first > 0 and source.tree.tokenTag(first - 1) == .doc_comment;
        const is_covered = has_comment or (is_constant and last_covered != null and source.lineOf(first) == last_covered.? + 1);
        try documented(c, node, is_covered);
        last_covered = if (is_covered and is_constant) source.lineOf(source.tree.lastToken(node)) else null;
    }
}

/// Public in public containers all the way: what others can call.
fn documented(c: Check, node: Node.Index, has_comment: bool) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    const first = tree.firstToken(node);
    if (tree.tokenTag(first) != .keyword_pub) return;
    if (tree.fullVarDecl(node)) |declaration| {
        const value = declaration.ast.init_node.unwrap() orelse return;
        // Another name for something documented where it is.
        switch (tree.nodeTag(value)) {
            .field_access, .identifier => return,
            // The names say it.
            .error_set_decl, .merge_error_sets => return,
            .container_decl, .container_decl_two => if (tree.tokenTag(tree.nodeMainToken(value)) == .keyword_enum and
                tree.tokensOnSameLine(tree.firstToken(value), tree.lastToken(value))) return,
            else => if (source.isBuiltin(tree.firstToken(value), "@import")) return,
        }
        // `Pool(u32)` is documented as `Pool`.
        var one: [1]Node.Index = undefined;
        if (tree.fullCall(&one, value)) |call| {
            if (std.ascii.isUpper(tree.tokenSlice(tree.lastToken(call.ast.fn_expr))[0])) return;
        }
        if (!has_comment) try report(c, declaration.ast.mut_token + 1);
        try documentedMembers(c, value);
        return;
    }
    const function = for (source.functions) |function| {
        if (function.span.first == first) break function;
    } else return;
    const token = function.proto.name_token orelse return;
    if (!has_comment and !isKnown(c, function.name)) try report(c, token);
    // The type a function returns is as public as the function.
    for (0..tree.nodes.len) |i| {
        const inner = source.nodeAt(i);
        if (tree.nodeTag(inner) != .@"return") continue;
        const returning = source.enclosingFunction(tree.nodeMainToken(inner)) orelse continue;
        if (returning.span.first != first) continue;
        if (tree.nodeData(inner).opt_node.unwrap()) |value| try documentedMembers(c, value);
    }
}

fn documentedMembers(c: Check, container: Node.Index) Check.Error!void {
    var two: [2]Node.Index = undefined;
    const declaration = c.source.tree.fullContainerDecl(&two, container) orelse return;
    try documentedAll(c, declaration.ast.members);
}

/// Everyone knows what `init` does. The rest implement an interface, which has the documentation.
fn isKnown(c: Check, name: []const u8) bool {
    return Source.isOneOf(name, &.{ "init", "deinit", "format" }) or c.hooks.contains(name);
}

fn report(c: Check, token: std.zig.Ast.TokenIndex) Check.Error!void {
    try c.report(.undocumented_pub, token, "`{s}` is public: say in a `///` comment what it does, and who owns what it returns", .{c.source.name(token)});
}

test "public code is documented" {
    const text =
        \\pub const std = @import("std");
        \\pub fn a() void {}
        \\/// Does b.
        \\pub fn b() void {}
        \\pub fn init() void {}
        \\const Hidden = struct { pub fn c() void {} };
        \\/// A pool.
        \\pub fn Pool(comptime T: type) type {
        \\    return struct {
        \\        pub fn take() T {}
        \\    };
        \\}
        \\pub const Bytes = Pool(u8);
        \\/// Colors.
        \\pub const red = 1;
        \\pub const green = 2;
        \\
        \\pub const size = 3;
        \\pub const Side = enum { left, right };
    ;
    try Check.expect(check, "src/a.zig", text, &.{ .{ 2, .undocumented_pub }, .{ 10, .undocumented_pub }, .{ 18, .undocumented_pub } });
    try Check.expect(check, "examples/a.zig", text, &.{});
}

test "open work has an owner" {
    try Check.expect(check, "src/a.zig",
        \\// TODO: later
        \\// TODO(ana): when the driver is fixed
        \\// Not a TODO
        \\// XXXL shirts
        \\/// TODO: document
        \\const a = 1;
    , &.{ .{ 1, .todo_owner }, .{ 5, .todo_owner } });
}
