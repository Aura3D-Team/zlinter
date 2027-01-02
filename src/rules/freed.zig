//! Memory used after it was freed, or freed twice, in the block that frees it. What a function called on the way frees
//! is not seen.

const std = @import("std");
const Node = std.zig.Ast.Node;
const Token = std.zig.Ast.TokenIndex;
const Check = @import("../Check.zig");
const Path = @import("../Path.zig");
const Source = @import("../Source.zig");

/// `gpa.free(path)`, `gpa.destroy(path)` or `path.deinit()`.
const Release = struct {
    path: Path,
    token: Token,
    /// The memory `path` points to is gone. `deinit` leaves the variable itself, for another value.
    is_pointer: bool,
};

/// Reports what the rest of a block does with something it freed.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    for (0..tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        if (tree.fullWhile(node)) |loop| try freedInLoop(c, node, loop.ast.then_expr);
        if (tree.fullFor(node)) |loop| try freedInLoop(c, node, loop.ast.then_expr);
        var two: [2]Node.Index = undefined;
        const block = source.nodeAt(i);
        const statements = tree.blockStatements(&two, block) orelse continue;
        for (statements, 0..) |statement, above| {
            const rest: Source.Span = .{ .first = tree.lastToken(statement) + 1, .last = tree.lastToken(block) };
            switch (tree.nodeTag(statement)) {
                .@"defer" => if (try releasedBy(c, tree.nodeData(statement).node)) |release| try returned(c, release, rest),
                .@"errdefer" => {},
                else => if (try releasedBy(c, statement)) |release| {
                    try usedAfter(c, release, rest);
                    try freedTwice(c, release, statements[0..above], rest);
                },
            }
        }
    }
}

/// The next turn starts with what this one freed.
fn freedInLoop(c: Check, loop: Node.Index, body: Node.Index) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    var two: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&two, body) orelse &.{body};
    const inside = source.span(body);
    // Another one each turn: what the loop gives, and what its `: (...)` sets.
    const head: Source.Span = .{ .first = tree.firstToken(loop), .last = inside.first - 1 };
    for (statements, 1..) |statement, next| {
        const release = try releasedBy(c, statement) orelse continue;
        const is_new = for (head.first..head.last + 1) |i| {
            const token: Token = @intCast(i);
            if (isRenewed(source, release, token)) break true;
            const is_payload = tree.tokenTag(token -| 1) == .pipe or tree.tokenTag(token -| 1) == .asterisk or tree.tokenTag(token -| 1) == .comma;
            if (is_payload and source.isVariable(token, release.path.root) and !source.isAt(token + 1, &.{.period})) break true;
        } else for (inside.first..release.token) |i| {
            const token: Token = @intCast(i);
            if (source.isAt(token, &.{ .keyword_const, .identifier }) or source.isAt(token, &.{ .keyword_var, .identifier }))
                if (std.mem.eql(u8, source.name(token + 1), release.path.root)) break true;
            if (isRenewed(source, release, token)) break true;
        } else false;
        if (is_new) continue;
        const ends = for (statements[next..]) |later| {
            switch (tree.nodeTag(later)) {
                .@"return", .@"break", .unreachable_literal => break true,
                else => {},
            }
            const span = source.span(later);
            const is_renewed = for (span.first..span.last + 1) |i| {
                if (isRenewed(source, release, @intCast(i))) break true;
            } else false;
            if (is_renewed) break true;
        } else false;
        if (!ends) try usedAfter(c, release, .{ .first = inside.first, .last = tree.lastToken(statement) });
    }
}

fn releasedBy(c: Check, node: Node.Index) Check.Error!?Release {
    const source = c.source;
    const tree = &source.tree;
    var one: [1]Node.Index = undefined;
    const call = tree.fullCall(&one, node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    const name = source.name(method);
    // `gpu.destroy(texture)` and the like know when a handle is no longer valid.
    const is_pointer = call.ast.params.len == 1 and isAllocator(source.name(tree.lastToken(receiver))) and
        (std.mem.eql(u8, name, "free") or std.mem.eql(u8, name, "destroy"));
    if (!is_pointer and !std.mem.eql(u8, name, "deinit")) return null;
    const path = try Path.of(c.arena, source, if (is_pointer) call.ast.params[0] else receiver) orelse return null;
    return .{ .path = path, .token = tree.firstToken(node), .is_pointer = is_pointer };
}

fn isAllocator(name: []const u8) bool {
    for ([_][]const u8{ "alloc", "gpa", "pool" }) |word| if (std.ascii.findIgnoreCase(name, word) != null) return true;
    return false;
}

fn usedAfter(c: Check, release: Release, rest: Source.Span) Check.Error!void {
    const source = c.source;
    for (rest.first..rest.last + 1) |i| {
        const token: Token = @intCast(i);
        if (isRenewed(source, release, token)) return;
        const end = release.path.endAt(source, token) orelse continue;
        if (isBesideMemory(source, release, token, end)) continue;
        return c.report(.use_after_free, token, "`{f}` was freed on line {d}", .{ release.path, source.lineOf(release.token) + 1 });
    }
}

/// What still holds of a freed variable: the length of a slice, where a pointer pointed, and after `deinit` the memory
/// the variable itself is in.
fn isBesideMemory(source: *const Source, release: Release, first: Token, last: Token) bool {
    const tree = &source.tree;
    if (source.isAt(last + 1, &.{ .period, .identifier }) and std.mem.eql(u8, source.name(last + 2), "len")) return true;
    const goes_on = switch (tree.tokenTag(last + 1)) {
        .equal_equal, .bang_equal => return true,
        // `4 == x[0]` reads what is there, `a == x` does not.
        .l_bracket, .period, .period_asterisk, .l_paren => true,
        else => false,
    };
    if (!goes_on) switch (tree.tokenTag(first - 1)) {
        .equal_equal, .bang_equal => return true,
        else => {},
    };
    if (release.is_pointer or !source.isAt(first - 2, &.{ .identifier, .l_paren })) return false;
    const function = source.name(first - 2);
    return std.mem.eql(u8, function, "destroy") or std.mem.eql(u8, function, "free");
}

/// Whether `token` starts to give the variable, or what holds it, another value.
fn isRenewed(source: *const Source, release: Release, token: Token) bool {
    const path = release.path;
    for (0..path.fields.len + 1) |count| {
        const holder: Path = .{ .root = path.root, .fields = path.fields[0..count] };
        const end = holder.endAt(source, token) orelse return false;
        if (source.isAt(end + 1, &.{.equal})) return true;
        const is_whole = count == path.fields.len;
        if (is_whole and release.is_pointer) return false;
        if (source.isAt(end + 1, &.{ .period_asterisk, .equal })) return true;
        // `init(&self.list)`.
        if (is_whole and source.tree.tokenTag(token - 1) == .ampersand) return true;
        // `self.size = 0`, after a `deinit` that leaves something to use again.
        if (is_whole and source.isAt(end + 1, &.{ .period, .identifier, .equal })) return true;
    }
    return false;
}

/// A `defer` above frees it again.
fn freedTwice(c: Check, release: Release, above: []const Node.Index, rest: Source.Span) Check.Error!void {
    const source = c.source;
    for (above) |statement| {
        const is_always = switch (source.tree.nodeTag(statement)) {
            .@"defer" => true,
            .@"errdefer" => false,
            else => continue,
        };
        const again = try releasedBy(c, source.tree.nodeData(statement).node) orelse continue;
        if (!again.path.eql(release.path)) continue;
        const until: Token = for (rest.first..rest.last + 1) |i| {
            if (isRenewed(source, release, @intCast(i))) break @intCast(i);
        } else rest.last + 1;
        const line = source.lineOf(again.token) + 1;
        if (is_always) {
            if (until > rest.last) try c.report(.use_after_free, release.token, "the `defer` on line {d} frees `{f}` again", .{ line, release.path });
        } else if (source.failureIn(.{ .first = rest.first, .last = until - 1 })) |failure| {
            try c.report(.use_after_free, failure, "if this fails, the `errdefer` on line {d} frees `{f}` again", .{ line, release.path });
        }
        return;
    }
}

/// `defer list.deinit(gpa)`, then `return list.items`.
fn returned(c: Check, release: Release, rest: Source.Span) Check.Error!void {
    const tree = &c.source.tree;
    for (0..tree.nodes.len) |i| {
        const node = c.source.nodeAt(i);
        if (tree.nodeTag(node) != .@"return" or !rest.contains(tree.nodeMainToken(node))) continue;
        try leaves(c, release, tree.nodeData(node).opt_node.unwrap() orelse continue);
    }
}

fn leaves(c: Check, release: Release, value: Node.Index) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    var two: [2]Node.Index = undefined;
    if (tree.fullStructInit(&two, value)) |init| {
        for (init.ast.fields) |field| try leaves(c, release, field);
        return;
    }
    var path = try Path.of(c.arena, source, if (tree.fullSlice(value)) |slice| slice.ast.sliced else value) orelse return;
    if (!release.is_pointer and path.fields.len != 0 and std.mem.eql(u8, path.fields[path.fields.len - 1], "items"))
        path.fields.len -= 1;
    if (!path.eql(release.path)) return;
    try c.report(
        .dangling_return,
        tree.firstToken(value),
        "the `defer` on line {d} frees this before the caller gets it",
        .{source.lineOf(release.token) + 1},
    );
}

test "what was freed is not used, in the same turn of a loop or the next" {
    try Check.expect(check, "src/a.zig",
        \\fn read(gpa: Allocator, x: []u8) u8 {
        \\    gpa.free(x);
        \\    if (4 == x[0]) return 1;
        \\    return 0;
        \\}
        \\fn beside(gpa: Allocator, x: []u8, y: []u8) usize {
        \\    gpa.free(x);
        \\    return x.len;
        \\}
        \\fn twice(gpa: Allocator, x: []u8) void {
        \\    defer gpa.free(x);
        \\    gpa.free(x);
        \\}
        \\fn loop(gpa: Allocator, x: []u8) void {
        \\    while (isOpen()) {
        \\        use(x);
        \\        gpa.free(x);
        \\    }
        \\}
        \\fn list(gpa: Allocator, first: *Node, all: []*Node) void {
        \\    for (all) |node| gpa.destroy(node);
        \\    for (all) |node| {
        \\        node.close();
        \\        gpa.destroy(node);
        \\    }
        \\    var node = first;
        \\    while (isOpen()) {
        \\        const next = node.next;
        \\        gpa.destroy(node);
        \\        node = next;
        \\    }
        \\    while (isOpen()) {
        \\        gpa.destroy(first);
        \\        break;
        \\    }
        \\}
        \\fn items(gpa: Allocator) ![]u8 {
        \\    var made: std.ArrayList(u8) = .empty;
        \\    defer made.deinit(gpa);
        \\    return made.items;
        \\}
    , &.{ .{ 3, .use_after_free }, .{ 12, .use_after_free }, .{ 16, .use_after_free }, .{ 40, .dangling_return } });
}
