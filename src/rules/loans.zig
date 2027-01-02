//! Pointers into a list or a map that grew since: growing may move everything to another place, and the pointer stays
//! at the old one. This is what Rust's borrow checker refuses, as far as names show it: within one function, and
//! through the methods of the same file that it calls.

const std = @import("std");
const Node = std.zig.Ast.Node;
const Token = std.zig.Ast.TokenIndex;
const Check = @import("../Check.zig");
const Path = @import("../Path.zig");
const Source = @import("../Source.zig");

/// What gives a pointer into the list or map it is called on.
const lending = [_][]const u8{
    "addManyAsSlice", "addManyAsSliceAssumeCapacity", "addOne", "addOneAssumeCapacity", "getEntry", "getOrPut",
    "getOrPutValue",  "getOrPutAssumeCapacity",       "getPtr", "getPtrAssumeCapacity", "items",    "iterator",
    "keyIterator",    "keys",                         "slice",  "valueIterator",        "values",
};

/// What may move the elements, or free them.
const moving = [_][]const u8{
    "addManyAsSlice",       "addManyAt",     "addOne",        "append",              "appendNTimes",
    "appendSlice",          "clearAndFree",  "deinit",        "ensureTotalCapacity", "ensureTotalCapacityPrecise",
    "ensureUnusedCapacity", "fetchPut",      "getOrPut",      "getOrPutValue",       "insert",
    "insertSlice",          "orderedRemove", "swapRemove",    "put",                 "putNoClobber",
    "replaceRange",         "resize",        "shrinkAndFree", "toOwnedSlice",
};

/// How many calls deep to look for one that grows the list.
const max_depth = 3;

const Loan = struct {
    /// The variable with the pointer. Empty for a loop that only copies the elements.
    name: []const u8,
    owner: Path,
    is_reported: bool = false,
};

const Block = struct {
    span: Source.Span,
    node: Node.Index,
    /// Its body is this one.
    loop: ?Node.Index = null,
};

/// The call that may have moved the elements, for the code that comes next.
const Moved = struct {
    here: ?Token = null,
    at_break: ?Token = null,
    at_continue: ?Token = null,
};

/// Follows each pointer into a list or a map until it is used too late.
pub fn check(c: Check) Check.Error!void {
    const tree = &c.source.tree;
    var blocks: std.ArrayList(Block) = .empty;
    var loops: std.AutoHashMapUnmanaged(Node.Index, Node.Index) = .empty;
    for (0..tree.nodes.len) |i| {
        const node = c.source.nodeAt(i);
        var two: [2]Node.Index = undefined;
        if (tree.blockStatements(&two, node) != null) try blocks.append(c.arena, .{ .span = c.source.span(node), .node = node });
        if (tree.fullFor(node)) |loop| try loops.put(c.arena, loop.ast.then_expr, node);
        if (tree.fullWhile(node)) |loop| try loops.put(c.arena, loop.ast.then_expr, node);
    }
    for (blocks.items) |*block| block.loop = loops.get(block.node);
    std.mem.sort(Block, blocks.items, {}, struct {
        fn isBefore(_: void, a: Block, b: Block) bool {
            return a.span.first < b.span.first;
        }
    }.isBefore);

    const self: File = .{ .c = c, .blocks = blocks.items };
    for (0..tree.nodes.len) |i| {
        const node = c.source.nodeAt(i);
        var two: [2]Node.Index = undefined;
        if (tree.blockStatements(&two, node)) |statements| {
            for (statements, 1..) |statement, next| try self.variable(statement, statements[next..]);
        } else if (tree.fullFor(node)) |loop| {
            try self.elements(loop);
        } else if (tree.fullIf(node)) |branch| {
            try self.payload(branch.payload_token, branch.ast.cond_expr, branch.ast.then_expr);
        } else if (tree.fullWhile(node)) |loop| {
            try self.payload(loop.payload_token, loop.ast.cond_expr, loop.ast.then_expr);
        } else if (tree.nodeTag(node) == .assign) try self.assignment(node);
    }
}

const File = struct {
    c: Check,
    /// By their first token.
    blocks: []const Block,

    /// `const item = &list.items[0];`
    fn variable(self: File, statement: Node.Index, rest: []const Node.Index) Check.Error!void {
        const source = self.c.source;
        const tree = &source.tree;
        const name, const value = if (tree.fullVarDecl(statement)) |declaration|
            .{ declaration.ast.mut_token + 1, declaration.ast.init_node.unwrap() orelse return }
        else if (tree.nodeTag(statement) == .assign) assigned: {
            const target, const value = tree.nodeData(statement).node_and_node;
            if (tree.nodeTag(target) != .identifier) return;
            break :assigned .{ tree.nodeMainToken(target), value };
        } else return;
        var loan: Loan = .{ .name = source.name(name), .owner = try self.ownerOf(value) orelse return };
        _ = try self.follow(&loan, rest, null);
    }

    /// `if (map.getPtr(key)) |item| { ... }`
    fn payload(self: File, token: ?Token, condition: Node.Index, body: Node.Index) Check.Error!void {
        var two: [2]Node.Index = undefined;
        const statements = self.c.source.tree.blockStatements(&two, body) orelse &.{body};
        var loan: Loan = .{
            .name = self.c.source.name(token orelse return),
            .owner = try self.ownerOf(condition) orelse return,
        };
        _ = try self.follow(&loan, statements, null);
    }

    /// `for (list.items) |*item| { ... }`: the loop itself goes on over the old memory, also with a copy of each element.
    fn elements(self: File, loop: std.zig.Ast.full.For) Check.Error!void {
        const source = self.c.source;
        var two: [2]Node.Index = undefined;
        const statements = source.tree.blockStatements(&two, loop.ast.then_expr) orelse &.{loop.ast.then_expr};
        var token = loop.payload_token;
        for (loop.ast.inputs) |input| {
            const is_pointer = source.isAt(token, &.{.asterisk});
            const name = token + @intFromBool(is_pointer);
            token = name + 2;
            var loan: Loan = .{ .name = if (is_pointer) source.name(name) else "", .owner = try self.ownerOf(input) orelse continue };
            const moved = try self.follow(&loan, statements, null);
            if (loan.is_reported) continue;
            try self.c.report(
                .stale_pointer,
                moved.here orelse moved.at_continue orelse continue,
                "this may move what is in `{f}`, and the loop goes on over the old memory: loop over a copy, or over indices",
                .{loan.owner},
            );
        }
    }

    /// `list.items[0] = try self.grow()`
    fn assignment(self: File, node: Node.Index) Check.Error!void {
        const target, const value = self.c.source.tree.nodeData(node).node_and_node;
        _ = try self.isMovedByValue(try self.ownerOfElement(target) orelse return, value);
    }

    /// The place on the left of an assignment is found first, and then `value` may move it.
    fn isMovedByValue(self: File, owner: Path, value: Node.Index) Check.Error!bool {
        const span = self.c.source.span(value);
        for (span.first..span.last + 1) |i| if (self.moves(owner, @intCast(i), max_depth)) {
            try self.c.report(
                .stale_pointer,
                @intCast(i),
                "this may move what is in `{f}` after the place to write to was found: put the value in a constant first",
                .{owner},
            );
            return true;
        };
        return false;
    }

    /// The list or map that the value of `node` points into.
    fn ownerOf(self: File, node: Node.Index) Check.Error!?Path {
        const source = self.c.source;
        const tree = &source.tree;
        const data = tree.nodeData(node);
        switch (tree.nodeTag(node)) {
            .@"try" => return self.ownerOf(data.node),
            .@"catch", .@"orelse" => return self.ownerOf(data.node_and_node[0]),
            .grouped_expression, .unwrap_optional => return self.ownerOf(data.node_and_token[0]),
            .address_of => return self.ownerOfElement(data.node),
            .field_access => {
                const parent, const field = data.node_and_token;
                if (!std.mem.eql(u8, source.name(field), "items")) return null;
                return Path.of(self.c.arena, source, parent);
            },
            else => {},
        }
        if (tree.fullSlice(node)) |slice| return self.ownerOf(slice.ast.sliced);
        var one: [1]Node.Index = undefined;
        const call = tree.fullCall(&one, node) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
        const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        return if (Source.isOneOf(source.name(method), &lending)) Path.of(self.c.arena, source, receiver) else null;
    }

    /// The list or map that has `node` in it: `list.items[0].field`.
    fn ownerOfElement(self: File, node: Node.Index) Check.Error!?Path {
        const data = self.c.source.tree.nodeData(node);
        return switch (self.c.source.tree.nodeTag(node)) {
            .field_access => self.ownerOfElement(data.node_and_token[0]),
            .array_access => try self.ownerOf(data.node_and_node[0]) orelse self.ownerOfElement(data.node_and_node[0]),
            else => null,
        };
    }

    /// Whether the call at `token` may move what is in `owner`: `owner.append(...)`, or a method of this file that does.
    fn moves(self: File, owner: Path, token: Token, depth: usize) bool {
        const source = self.c.source;
        if (owner.methodAt(source, token)) |method| return Source.isOneOf(source.name(method), &moving);
        if (owner.fields.len == 0 or depth == 0) return false;
        const method = (Path{ .root = owner.root }).methodAt(source, token) orelse return false;
        for (source.functions) |function| {
            if (!std.mem.eql(u8, function.name, source.name(method))) continue;
            var parameters = function.proto.iterate(&source.tree);
            const first = parameters.next() orelse continue;
            const inside: Path = .{ .root = source.name(first.name_token orelse continue), .fields = owner.fields };
            for (function.span.first..function.span.last + 1) |i| if (self.moves(inside, @intCast(i), depth - 1)) return true;
        }
        return false;
    }

    /// Goes through `statements` in order. `before` moved the elements already.
    fn follow(self: File, loan: *Loan, statements: []const Node.Index, before: ?Token) Check.Error!Moved {
        const source = self.c.source;
        var moved: Moved = .{ .here = before };
        for (statements) |statement| {
            const span = source.span(statement);
            if (moved.here) |call| if (self.use(loan.name, span)) |token| {
                try self.reportUse(loan, token, call);
                return .{};
            };
            try self.step(loan, span, &moved);
            if (loan.is_reported) return .{};
            switch (source.tree.nodeTag(statement)) {
                // `item.next = try self.grow()`
                .assign => {
                    const target, const value = source.tree.nodeData(statement).node_and_node;
                    if (self.use(loan.name, source.span(target)) == null) continue;
                    loan.is_reported = try self.isMovedByValue(loan.owner, value);
                    if (loan.is_reported) return .{};
                },
                .@"return", .@"break", .@"continue", .unreachable_literal => {
                    moved.here = null;
                    return moved;
                },
                else => {},
            }
        }
        return moved;
    }

    /// One statement, with the blocks in it.
    fn step(self: File, loan: *Loan, span: Source.Span, moved: *Moved) Check.Error!void {
        const source = self.c.source;
        const start = moved.here;
        var is_leaving = false;
        var is_renewed = false;
        var token = span.first;
        while (token <= span.last) : (token += 1) {
            if (self.blockAt(token)) |block| {
                const inside = try self.enter(loan, block);
                if (loan.is_reported) return;
                moved.here = moved.here orelse inside.here;
                moved.at_break = moved.at_break orelse inside.at_break;
                moved.at_continue = moved.at_continue orelse inside.at_continue;
                token = block.span.last;
                continue;
            }
            switch (source.tree.tokenTag(token)) {
                .keyword_return => is_leaving = true,
                .keyword_else, .comma => is_leaving = false,
                .keyword_break => moved.at_break = moved.at_break orelse start,
                .keyword_continue => moved.at_continue = moved.at_continue orelse start,
                .identifier => {
                    if (source.isVariable(token, loan.name) and source.isAt(token + 1, &.{.equal})) is_renewed = true;
                    if (!is_leaving and self.moves(loan.owner, token, max_depth)) moved.here = moved.here orelse token;
                },
                else => {},
            }
        }
        if (is_renewed) moved.here = null;
    }

    fn enter(self: File, loan: *Loan, block: Block) Check.Error!Moved {
        const source = self.c.source;
        var two: [2]Node.Index = undefined;
        const statements = source.tree.blockStatements(&two, block.node) orelse return .{};
        const inside = try self.follow(loan, statements, null);
        const loop = block.loop orelse {
            // Out of a block with a name.
            const has_name = source.isAt(block.span.first, &.{.identifier});
            return if (has_name) .{ .here = inside.here orelse inside.at_break, .at_continue = inside.at_continue } else inside;
        };
        if (inside.here orelse inside.at_continue) |call| {
            // The next turn.
            if (source.tree.fullWhile(loop)) |full| if (self.use(loan.name, source.span(full.ast.cond_expr))) |token|
                try self.reportUse(loan, token, call);
            if (!loan.is_reported) _ = try self.follow(loan, statements, call);
        }
        return .{ .here = inside.here orelse inside.at_continue orelse inside.at_break };
    }

    fn blockAt(self: File, token: Token) ?Block {
        const i = std.sort.lowerBound(Block, self.blocks, token, struct {
            fn order(first: Token, block: Block) std.math.Order {
                return std.math.order(first, block.span.first);
            }
        }.order);
        return if (i < self.blocks.len and self.blocks[i].span.first == token) self.blocks[i] else null;
    }

    fn reportUse(self: File, loan: *Loan, token: Token, call: Token) Check.Error!void {
        loan.is_reported = true;
        try self.c.report(
            .stale_pointer,
            token,
            "`{s}` points into `{f}`, which line {d} may move: get it again after that, or keep the index",
            .{ loan.name, loan.owner, self.c.source.lineOf(call) + 1 },
        );
    }

    /// Where `name` is read. What is beside the pointer still holds, such as the length of a slice.
    fn use(self: File, name: []const u8, where: Source.Span) ?Token {
        const source = self.c.source;
        for (where.first..where.last + 1) |i| {
            const token: Token = @intCast(i);
            if (!source.isVariable(token, name) or source.isAt(token + 1, &.{.equal})) continue;
            const has_field = source.isAt(token + 1, &.{ .period, .identifier });
            if (has_field and Source.isOneOf(source.name(token + 2), &.{ "len", "found_existing", "index" })) continue;
            return token;
        }
        return null;
    }
};

test "a pointer into a list that grew is not used again" {
    try Check.expect(check, "src/a.zig",
        \\fn kept(gpa: Allocator, list: *List) !void {
        \\    const first = &list.items[0];
        \\    try list.append(gpa, 1);
        \\    first.* = 2;
        \\}
        \\fn again(gpa: Allocator, list: *List) !void {
        \\    var first = &list.items[0];
        \\    try list.append(gpa, 1);
        \\    first = &list.items[0];
        \\    first.* = 2;
        \\}
        \\fn found(gpa: Allocator, map: *Map) !void {
        \\    if (map.getPtr(1)) |value| {
        \\        try map.put(gpa, 2, 3);
        \\        value.* = 4;
        \\    }
        \\}
        \\fn byMethod(self: *Tree) !void {
        \\    self.nodes.items[0].child = try self.addNode();
        \\}
        \\fn addNode(self: *Tree) !usize {
        \\    try self.nodes.append(self.gpa, .{});
        \\    return self.nodes.items.len - 1;
        \\}
    , &.{ .{ 4, .stale_pointer }, .{ 15, .stale_pointer }, .{ 19, .stale_pointer } });
}

test "a loop over a list does not grow it, with braces or without" {
    try Check.expect(check, "src/a.zig",
        \\fn doubled(gpa: Allocator, list: *List) !void {
        \\    for (list.items) |x| try list.append(gpa, x);
        \\    for (list.items) |x| {
        \\        try list.append(gpa, x);
        \\    }
        \\    for (list.items) |x| {
        \\        if (x == 1) return list.append(gpa, x);
        \\    }
        \\    for (0..list.items.len) |i| try list.append(gpa, list.items[i]);
        \\    for (list.items) |x| try other.append(gpa, x);
        \\}
    , &.{ .{ 2, .stale_pointer }, .{ 4, .stale_pointer } });
}
