//! Leaks when something fails halfway, and memory used before it is set. The parser knows no types, so these
//! go by names: a call to `alloc`, `clone`, `create`, `dupe`, `init`, `open` or `load` acquires something, unless an arena
//! takes part in it.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Token = Ast.TokenIndex;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

/// Reports leaks, `undefined` that stays, and builtins that turn off checks.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    for (0..tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        var two: [2]Node.Index = undefined;
        if (tree.blockStatements(&two, node)) |statements| {
            try undefinedUse(c, statements);
            if (canLeak(source, node)) for (statements, 1..) |statement, next|
                try leakInBlock(c, statement, statements[next..]);
        } else if (tree.fullStructInit(&two, node)) |init| {
            if (canLeak(source, node)) try leakInList(c, init.ast.fields);
        } else if (tree.fullArrayInit(&two, node)) |init| {
            if (canLeak(source, node)) try leakInList(c, init.ast.elements);
        } else switch (tree.nodeTag(node)) {
            .assign => if (canLeak(source, node)) try leakInLoop(c, node),
            .container_field_init, .container_field_align, .container_field => try undefinedField(c, node),
            else => {},
        }
    }
    for (tree.tokens.items(.tag), 0..) |tag, i| {
        const token: Token = @intCast(i);
        if (tag != .builtin or source.isTest(token) or source.isExplained(token)) continue;
        const builtin = tree.tokenSlice(token);
        if (Source.isOneOf(builtin, &.{ "@constCast", "@volatileCast", "@ptrFromInt", "@setRuntimeSafety" }))
            try c.report(.unsafe_builtin, token, "{s} turns off a check: say in a comment why it holds here", .{builtin});
    }
}

/// Only a function that may fail can leave something behind, and only in a library: an app that fails to start ends, and
/// the system takes everything back.
fn canLeak(source: *const Source, node: Node.Index) bool {
    const token = source.tree.nodeMainToken(node);
    if (source.kind != .library or source.isTest(token)) return false;
    return source.canFail(source.enclosingFunction(token) orelse return false);
}

/// Whether `node` is `try acquire(...)`.
fn isAcquisition(source: *const Source, node: Node.Index) bool {
    const tree = &source.tree;
    if (tree.nodeTag(node) != .@"try") return false;
    var one: [1]Node.Index = undefined;
    const call = tree.fullCall(&one, tree.nodeData(node).node) orelse return false;
    const callee = tree.lastToken(call.ast.fn_expr);
    if (tree.tokenTag(callee) != .identifier or !isAcquiring(source.name(callee))) return false;
    const span = source.span(node);
    for (span.first..span.last + 1) |i| {
        const token: Token = @intCast(i);
        if (tree.tokenTag(token) == .identifier and std.ascii.findIgnoreCase(source.name(token), "arena") != null) return false;
    }
    return true;
}

fn isAcquiring(name: []const u8) bool {
    if (Source.isOneOf(name, &.{ "alignedAlloc", "toOwnedSlice" })) return true;
    for ([_][]const u8{ "alloc", "clone", "create", "dupe", "init", "open", "load" }) |word| {
        if (!std.mem.startsWith(u8, name, word)) continue;
        // `initial` is another word.
        if (name.len == word.len or !std.ascii.isLower(name[word.len])) return true;
    }
    return false;
}

/// `const x = try acquire()`, then something that may fail before `x` is released or handed over.
fn leakInBlock(c: Check, statement: Node.Index, rest: []const Node.Index) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    const holder = if (tree.fullVarDecl(statement)) |declaration| holder: {
        if (!isAcquisition(source, declaration.ast.init_node.unwrap() orelse return)) return;
        break :holder source.name(declaration.ast.mut_token + 1);
    } else if (tree.nodeTag(statement) == .assign) holder: {
        // `self.a = try acquire()` where `self` is being made here. One that came as a parameter has an owner, whose
        // `deinit` still runs.
        const target, const value = tree.nodeData(statement).node_and_node;
        if (tree.nodeTag(target) != .field_access or !isAcquisition(source, value)) return;
        const owner = source.name(tree.firstToken(target));
        if (!isLocal(source, tree.firstToken(target), owner) or isReleasedBefore(source, tree.firstToken(target), owner)) return;
        break :holder source.name(tree.lastToken(target));
    } else return;

    for (rest) |next| {
        const span = source.span(next);
        switch (tree.nodeTag(next)) {
            .@"defer", .@"errdefer" => if (mentions(source, span, holder)) return,
            else => {
                if (source.failureIn(span)) |failure| {
                    // `catch |err| { release(x); return err; }` did it by hand.
                    const caught = source.find(.{ .first = span.first, .last = failure }, .keyword_catch) orelse span.first;
                    const is_released = tree.tokenTag(failure) == .keyword_return and
                        source.findVariable(.{ .first = caught, .last = failure }, holder) != null;
                    if (is_released) continue;
                    return c.report(
                        .missing_errdefer,
                        failure,
                        "`{s}` leaks if this fails: release it with `errdefer` right after line {d}",
                        .{ holder, source.lineOf(tree.firstToken(statement)) + 1 },
                    );
                }
                if (isHandedOver(source, span, holder)) return;
            },
        }
    }
}

/// `.{ .a = try acquire(), .b = try acquire() }`: nothing can release `a` if `b` fails.
fn leakInList(c: Check, items: []const Node.Index) Check.Error!void {
    const source = c.source;
    var acquired: ?Token = null;
    for (items) |item| {
        const span = source.span(item);
        if (acquired) |first| if (source.failureIn(span)) |failure| return c.report(
            .missing_errdefer,
            failure,
            "what line {d} acquired leaks if this fails: acquire both before, each with its `errdefer`",
            .{source.lineOf(first) + 1},
        );
        for (0..source.tree.nodes.len) |i| {
            const node = source.nodeAt(i);
            const token = source.tree.nodeMainToken(node);
            if (span.contains(token) and isAcquisition(source, node)) acquired = token;
        }
    }
}

/// `for (items) |*item| item.* = try acquire()`: the first ones leak if a later one fails.
fn leakInLoop(c: Check, assignment: Node.Index) Check.Error!void {
    const source = c.source;
    const target, const value = source.tree.nodeData(assignment).node_and_node;
    if (!isAcquisition(source, value)) return;
    switch (source.tree.nodeTag(target)) {
        .array_access, .deref => {},
        else => return,
    }
    const function = source.enclosingFunction(source.tree.firstToken(assignment)) orelse return;
    const first = source.tree.firstToken(assignment);
    const is_in_loop = for (function.span.first..first) |i| switch (source.tree.tokenTag(@intCast(i))) {
        .keyword_for, .keyword_while => break true,
        else => {},
    } else false;
    if (!is_in_loop) return;
    for (source.deferred) |span| if (function.span.contains(span.first) and span.first < first) return;
    try c.report(.missing_errdefer, first, "the ones before leak if this fails: release them with an `errdefer` above the loop", .{});
}

fn isLocal(source: *const Source, at: Token, variable: []const u8) bool {
    const function = source.enclosingFunction(at) orelse return false;
    for (function.span.first..at) |i| {
        if (source.isAt(@intCast(i), &.{ .keyword_var, .identifier }) and
            std.mem.eql(u8, source.name(@intCast(i + 1)), variable)) return true;
    }
    return false;
}

fn isReleasedBefore(source: *const Source, at: Token, variable: []const u8) bool {
    const function = source.enclosingFunction(at) orelse return false;
    for (source.deferred) |span| {
        if (function.span.contains(span.first) and span.first < at and source.findVariable(span, variable) != null) return true;
    }
    return false;
}

fn mentions(source: *const Source, where: Source.Span, name: []const u8) bool {
    for (where.first..where.last + 1) |i| {
        const token: Token = @intCast(i);
        if (source.tree.tokenTag(token) == .identifier and std.mem.eql(u8, source.name(token), name)) return true;
    }
    return false;
}

/// Whether `where` returns, stores or passes on all of `holder`, not one of its fields.
fn isHandedOver(source: *const Source, where: Source.Span, holder: []const u8) bool {
    const tree = &source.tree;
    if (tree.tokenTag(where.first) == .keyword_return) return mentions(source, where, holder);
    var from = where;
    while (source.findVariable(from, holder)) |token| {
        switch (tree.tokenTag(token + 1)) {
            .comma, .semicolon, .r_brace, .r_paren => if (!isBuiltinArgument(source, where, token)) return true,
            else => {},
        }
        if (token == where.last) break;
        from.first = token + 1;
    }
    return false;
}

/// `@memcpy` and the like keep nothing.
fn isBuiltinArgument(source: *const Source, where: Source.Span, argument: Token) bool {
    var depth: usize = 0;
    var token = argument;
    while (token > where.first) {
        token -= 1;
        switch (source.tree.tokenTag(token)) {
            .r_paren, .r_brace => depth += 1,
            .l_paren, .l_brace => {
                if (depth == 0) return token > 0 and source.tree.tokenTag(token - 1) == .builtin;
                depth -= 1;
            },
            else => {},
        }
    }
    return false;
}

fn isUndefined(source: *const Source, value: Node.OptionalIndex) bool {
    const node = value.unwrap() orelse return false;
    return source.tree.nodeTag(node) == .identifier and
        std.mem.eql(u8, source.tree.tokenSlice(source.tree.nodeMainToken(node)), "undefined");
}

fn undefinedField(c: Check, node: Node.Index) Check.Error!void {
    const source = c.source;
    const field = source.tree.fullContainerField(node) orelse return;
    const token = field.ast.main_token;
    if (!isUndefined(source, field.ast.value_expr) or source.isTest(token) or source.isExplained(token)) return;
    // Its documentation is a comment too.
    if (token > 0 and source.tree.tokenTag(field.firstToken() - 1) == .doc_comment) return;
    try c.report(.undefined_field, token, "whoever forgets `{s}` reads garbage: drop the default, or say in a comment who sets it", .{source.name(token)});
}

fn undefinedUse(c: Check, statements: []const Node.Index) Check.Error!void {
    const source = c.source;
    for (statements, 1..) |statement, next| {
        const declaration = source.tree.fullVarDecl(statement) orelse continue;
        const token = declaration.ast.mut_token + 1;
        if (!isUndefined(source, declaration.ast.init_node) or source.isTest(token) or source.isExplained(token)) continue;
        // Those are filled one by one, with a count beside them.
        if (source.isArray(declaration)) continue;
        // Several in a row may be filled together.
        const first_use = for (statements[next..]) |later| {
            const other = source.tree.fullVarDecl(later) orelse break later;
            if (!isUndefined(source, other.ast.init_node)) break later;
        } else null;
        if (first_use) |use| if (fills(source, use, source.name(token))) continue;
        try c.report(.undefined_use, token, "the next statement does not fill `{s}`: declare it there", .{source.name(token)});
    }
}

/// Whether `statement` may set `name`. One that only reads it, such as `x = x + 1`, does not.
fn fills(source: *const Source, statement: Node.Index, name: []const u8) bool {
    const tree = &source.tree;
    switch (tree.nodeTag(statement)) {
        .assign => {
            const target, const value = tree.nodeData(statement).node_and_node;
            const is_target = tree.nodeTag(target) == .identifier and source.isVariable(tree.nodeMainToken(target), name);
            if (is_target) return source.findVariable(source.span(value), name) == null;
        },
        .assign_add, .assign_sub, .assign_mul, .assign_div, .assign_bit_or, .assign_bit_and, .assign_bit_xor => {
            const target = tree.nodeData(statement).node_and_node[0];
            if (tree.nodeTag(target) == .identifier and source.isVariable(tree.nodeMainToken(target), name)) return false;
        },
        else => {},
    }
    return source.findVariable(source.span(statement), name) != null;
}

test "what was acquired is released when a later step fails" {
    try Check.expect(check, "src/a.zig",
        \\fn init(gpa: Allocator) !A {
        \\    const a = try gpa.alloc(u8, 4);
        \\    const b = try gpa.alloc(u8, 4);
        \\    errdefer gpa.free(b);
        \\    @memset(b, 0);
        \\    if (b[0] != 0) return error.Impossible;
        \\    return .{ .a = a, .b = b };
        \\}
        \\fn handOver(list: *List, gpa: Allocator) !void {
        \\    const a = try gpa.create(A);
        \\    list.appendAssumeCapacity(a);
        \\    try list.grow();
        \\}
        \\fn build(arena: Allocator) !void {
        \\    const a = try arena.alloc(u8, 4);
        \\    try use(a);
        \\}
        \\fn byHand(gpa: Allocator) !*A {
        \\    const a = try gpa.create(A);
        \\    fill(a) catch |err| {
        \\        gpa.destroy(a);
        \\        return err;
        \\    };
        \\    return a;
        \\}
        \\fn ownerIsSafe(self: *A, gpa: Allocator) !void {
        \\    self.a = try gpa.alloc(u8, 4);
        \\    try self.grow();
        \\}
        \\fn made(gpa: Allocator) !A {
        \\    var self: A = .empty;
        \\    self.a = try gpa.alloc(u8, 4);
        \\    self.b = try gpa.alloc(u8, 4);
        \\    return self;
        \\}
        \\fn madeSafely(gpa: Allocator) !A {
        \\    var self: A = .empty;
        \\    errdefer self.deinit(gpa);
        \\    self.a = try gpa.alloc(u8, 4);
        \\    self.b = try gpa.alloc(u8, 4);
        \\    return self;
        \\}
        \\fn copied(gpa: Allocator, list: *List) !List {
        \\    const copy = try list.clone(gpa);
        \\    check(copy.items) catch |e| return e;
        \\    return copy;
        \\}
    , &.{ .{ 3, .missing_errdefer }, .{ 33, .missing_errdefer }, .{ 45, .missing_errdefer } });
}

test "a list that acquires twice leaks the first" {
    try Check.expect(check, "src/a.zig",
        \\fn init(gpa: Allocator) !A {
        \\    return .{
        \\        .a = try gpa.alloc(u8, 4),
        \\        .b = try gpa.alloc(u8, 4),
        \\    };
        \\}
        \\fn one(gpa: Allocator) !A {
        \\    return .{ .size = try size(), .a = try gpa.alloc(u8, 4) };
        \\}
        \\fn all(gpa: Allocator, items: [][]u8) !void {
        \\    for (items) |*item| item.* = try gpa.alloc(u8, 4);
        \\}
    , &.{ .{ 4, .missing_errdefer }, .{ 11, .missing_errdefer } });
}

test "undefined is filled at once, or explained" {
    try Check.expect(check, "src/a.zig",
        \\a: [4]u8 = undefined,
        \\/// Set by `open`.
        \\b: u8 = undefined,
        \\fn c() void {
        \\    var x: u32 = undefined;
        \\    var y: u32 = undefined;
        \\    fill(&x, &y);
        \\    var list: [4]u32 = undefined;
        \\    var z: u32 = undefined;
        \\    other();
        \\    fill(&z);
        \\    var w: u32 = undefined;
        \\    w = w + 1;
        \\    var v: u32 = undefined;
        \\    v += 1;
        \\    var u: u32 = undefined;
        \\    u = next();
        \\}
    , &.{ .{ 1, .undefined_field }, .{ 9, .undefined_use }, .{ 12, .undefined_use }, .{ 14, .undefined_use } });
}

test "builtins that turn off checks need a reason" {
    try Check.expect(check, "src/a.zig",
        \\const a = @constCast(b);
        \\const c = @constCast(d); // the C function does not write
    , &.{.{ 1, .unsafe_builtin }});
}
