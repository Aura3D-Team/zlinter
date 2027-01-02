//! One parsed file, and the questions the rules ask about it: what encloses a token, and what the comments say. The
//! parser is the compiler's own, `std.zig.Ast`. It keeps no comments besides doc comments, so `lines` has them.
//!
//! Rules mostly walk `nodes` or the tokens in order, and ask here for what is around one.

const Source = @This();

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Token = Ast.TokenIndex;

/// From the root of the package, with `/` on every system.
path: []const u8,
kind: Kind,
tree: Ast,
/// By line, counted from 0.
lines: []const Line,
functions: []const Function,
tests: []const Span,
/// Where the first test at the bottom of the file begins. Those inside a type do not count.
first_test: ?Token,
/// What `defer` and `errdefer` run.
deferred: []const Span,

/// Some rules hold only for code that others build on.
pub const Kind = enum {
    library,
    /// Examples, benchmarks and tools: whoever runs them reads their code, not their documentation.
    app,
    @"test",
    /// `build.zig`: runs on the developer's machine, and cannot recover from anything.
    build,

    fn of(path: []const u8) Kind {
        const file = std.fs.path.basenamePosix(path);
        if (std.mem.eql(u8, file, "build.zig")) return .build;
        var folders = std.mem.splitScalar(u8, path[0 .. path.len - file.len], '/');
        while (folders.next()) |folder| {
            if (isOneOf(folder, &.{ "test", "tests" })) return .@"test";
            if (isOneOf(folder, &.{ "bench", "benchmarks", "example", "examples", "scripts", "template", "tools" })) return .app;
        }
        return if (std.mem.eql(u8, file, "main.zig")) .app else .library;
    }
};

/// What is on a line of the file.
pub const Line = struct {
    /// Offset of its first byte.
    start: usize,
    /// After the slashes, trimmed. Not doc comments.
    comment: ?[]const u8 = null,
    has_code: bool = false,
};

/// Tokens, both ends included.
pub const Span = struct {
    first: Token,
    last: Token,

    /// Whether `token` is between the ends.
    pub fn contains(self: Span, token: Token) bool {
        return token >= self.first and token <= self.last;
    }
};

/// A function with a body.
pub const Function = struct {
    proto: Ast.full.FnProto,
    name: []const u8,
    body: Node.Index,
    span: Span,
};

/// Everything is allocated in `arena`, and `text` has to live as long.
pub fn init(arena: std.mem.Allocator, path: []const u8, text: [:0]const u8) std.mem.Allocator.Error!Source {
    const is_zon = std.mem.endsWith(u8, path, ".zon");
    var self: Source = .{
        .path = path,
        .kind = .of(path),
        .tree = try .parse(arena, text, .{ .mode = if (is_zon) .zon else .zig }),
        .lines = &.{},
        .functions = &.{},
        .tests = &.{},
        .first_test = null,
        .deferred = &.{},
    };
    self.lines = try linesOf(arena, &self.tree);
    if (is_zon or self.tree.errors.len != 0) return self;

    var functions: std.ArrayList(Function) = .empty;
    var tests: std.ArrayList(Span) = .empty;
    var deferred: std.ArrayList(Span) = .empty;
    for (0..self.tree.nodes.len) |i| {
        const node = self.nodeAt(i);
        switch (self.tree.nodeTag(node)) {
            .fn_decl => {
                const buffer = try arena.create([1]Node.Index);
                const proto = self.tree.fullFnProto(buffer, node) orelse continue;
                try functions.append(arena, .{
                    .proto = proto,
                    .name = if (proto.name_token) |token| self.name(token) else "",
                    .body = self.tree.nodeData(node).node_and_node[1],
                    .span = self.span(node),
                });
            },
            .test_decl => try tests.append(arena, self.span(node)),
            .@"defer", .@"errdefer" => try deferred.append(arena, self.span(node)),
            else => {},
        }
    }
    self.functions = functions.items;
    self.tests = tests.items;
    self.deferred = deferred.items;
    self.first_test = for (self.tree.rootDecls()) |node| {
        if (self.tree.nodeTag(node) == .test_decl) break self.tree.firstToken(node);
    } else null;
    return self;
}

fn linesOf(arena: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(arena, .{ .start = 0 });
    for (tree.source, 0..) |byte, i| if (byte == '\n') try lines.append(arena, .{ .start = i + 1 });

    // Between two tokens there is only space and comments.
    var line: usize = 0;
    var at: usize = 0;
    for (0..tree.tokens.len) |i| {
        const token: Token = @intCast(i);
        const start = tree.tokenStart(token);
        while (at < start) {
            const end = if (line + 1 < lines.items.len) lines.items[line + 1].start else tree.source.len;
            const gap = tree.source[at..@min(start, end)];
            if (std.mem.find(u8, gap, "//")) |slashes|
                lines.items[line].comment = std.mem.trim(u8, gap[slashes + 2 ..], " \t\r\n");
            at += gap.len;
            if (at == end and line + 1 < lines.items.len) line += 1;
        }
        if (tree.tokenTag(token) == .eof) break;
        at = start + tree.tokenSlice(token).len;
        lines.items[line].has_code = true;
        // A line of a doc comment or of a multiline string may hold its own end.
        while (line + 1 < lines.items.len and at >= lines.items[line + 1].start) line += 1;
    }
    return lines.items;
}

/// Counts from 0, for `lines`.
pub fn lineOf(self: *const Source, token: Token) usize {
    const start = self.tree.tokenStart(token);
    return std.sort.upperBound(Line, self.lines, @as(usize, start), struct {
        fn order(offset: usize, line: Line) std.math.Order {
            return std.math.order(offset, line.start);
        }
    }.order) - 1;
}

/// The nodes are in no useful order, but every one is there: `for (0..tree.nodes.len) |i|`.
pub fn nodeAt(_: *const Source, i: usize) Node.Index {
    return @fromBackingInt(@as(u32, @intCast(i)));
}

/// The tokens of `node` and all in it.
pub fn span(self: *const Source, node: Node.Index) Span {
    return .{ .first = self.tree.firstToken(node), .last = self.tree.lastToken(node) };
}

/// An identifier, without the `@""` it may have.
pub fn name(self: *const Source, token: Token) []const u8 {
    const slice = self.tree.tokenSlice(token);
    return if (std.mem.startsWith(u8, slice, "@\"")) slice[2 .. slice.len - 1] else slice;
}

/// Whether `text` is among `names`.
pub fn isOneOf(text: []const u8, names: []const []const u8) bool {
    for (names) |each| if (std.mem.eql(u8, text, each)) return true;
    return false;
}

/// Whether the tokens from `first` on are these.
pub fn isAt(self: *const Source, first: Token, tags: []const std.zig.Token.Tag) bool {
    const all = self.tree.tokens.items(.tag);
    return std.mem.startsWith(std.zig.Token.Tag, all[@min(first, all.len)..], tags);
}

/// Whether `token` is this builtin, such as "@import".
pub fn isBuiltin(self: *const Source, token: Token, builtin: []const u8) bool {
    return self.tree.tokenTag(token) == .builtin and std.mem.eql(u8, self.tree.tokenSlice(token), builtin);
}

/// The file that `@import("name.zig")` at `token` reads, from the root of the package. A package gives its name there.
pub fn importAt(self: *const Source, arena: std.mem.Allocator, token: Token) std.mem.Allocator.Error!?[]const u8 {
    if (!self.isBuiltin(token, "@import") or !self.isAt(token + 1, &.{ .l_paren, .string_literal })) return null;
    const folder = std.fs.path.dirnamePosix(self.path) orelse "";
    return try std.fs.path.resolvePosix(arena, &.{ folder, std.mem.trim(u8, self.tree.tokenSlice(token + 2), "\"") });
}

/// The first token in `where` with this tag.
pub fn find(self: *const Source, where: Span, tag: std.zig.Token.Tag) ?Token {
    for (where.first..where.last + 1) |i| if (self.tree.tokenTag(@intCast(i)) == tag) return @intCast(i);
    return null;
}

/// Where `where` mentions a variable, not a field or a member of the same name.
pub fn findVariable(self: *const Source, where: Span, variable: []const u8) ?Token {
    for (where.first..where.last + 1) |i| {
        const token: Token = @intCast(i);
        if (self.isVariable(token, variable)) return token;
    }
    return null;
}

/// Whether `token` is this variable, not a field, a member or a label of the same name.
pub fn isVariable(self: *const Source, token: Token, variable: []const u8) bool {
    if (self.tree.tokenTag(token) != .identifier or !std.mem.eql(u8, self.name(token), variable)) return false;
    if (token == 0) return true;
    const is_label = token > 1 and (self.isAt(token - 2, &.{ .keyword_break, .colon }) or self.isAt(token - 2, &.{ .keyword_continue, .colon }));
    return self.tree.tokenTag(token - 1) != .period and !is_label;
}

/// Where an error leaves the function: `try`, `return error.X`, `return err` after `catch |err|`.
pub fn failureIn(self: *const Source, where: Span) ?Token {
    for (where.first..where.last + 1) |i| {
        const token: Token = @intCast(i);
        switch (self.tree.tokenTag(token)) {
            .keyword_try => return token,
            .keyword_return => {
                if (self.isAt(token + 1, &.{ .keyword_error, .period })) return token;
                if (!self.isAt(token + 1, &.{.identifier}) or self.isAt(token + 2, &.{.period}) or self.isAt(token + 2, &.{.l_paren})) continue;
                if (std.mem.eql(u8, self.name(token + 1), "err") or self.isCaughtError(token + 1)) return token;
            },
            else => {},
        }
    }
    return null;
}

/// Whether the variable at `token` is what a `catch` or an `else` above it caught.
fn isCaughtError(self: *const Source, token: Token) bool {
    const function = self.enclosingFunction(token) orelse return false;
    for (function.span.first..token) |i| {
        const at: Token = @intCast(i);
        switch (self.tree.tokenTag(at)) {
            .keyword_catch, .keyword_else => {},
            else => continue,
        }
        if (self.isAt(at + 1, &.{ .pipe, .identifier, .pipe }) and std.mem.eql(u8, self.name(at + 2), self.name(token))) return true;
    }
    return false;
}

/// The innermost function around `token`.
pub fn enclosingFunction(self: *const Source, token: Token) ?Function {
    var innermost: ?Function = null;
    for (self.functions) |function| {
        if (!function.span.contains(token)) continue;
        if (innermost == null or function.span.first > innermost.?.span.first) innermost = function;
    }
    return innermost;
}

/// In a test, in a file of tests, or below the first test of the file, where only its helpers are. A panic or a leak there
/// fails the test, which is its job.
pub fn isTest(self: *const Source, token: Token) bool {
    if (self.kind == .@"test" or isIn(self.tests, token)) return true;
    return token >= self.first_test orelse return false;
}

/// In a `deinit`, or run by `defer`: nobody is left to take an error.
pub fn isCleanup(self: *const Source, token: Token) bool {
    if (isIn(self.deferred, token)) return true;
    const function = self.enclosingFunction(token) orelse return false;
    return std.mem.eql(u8, function.name, "deinit");
}

fn isIn(spans: []const Span, token: Token) bool {
    for (spans) |each| if (each.contains(token)) return true;
    return false;
}

/// Whether a comment explains `token`: on its line, right above it, or right above its statement.
pub fn isExplained(self: *const Source, token: Token) bool {
    const line = self.lineOf(token);
    if (isReason(self.lines[line])) return true;
    if (self.hasReasonAbove(line)) return true;
    return self.hasReasonAbove(self.lineOf(self.statementStart(token)));
}

/// The first token of the statement or declaration around `token`.
fn statementStart(self: *const Source, token: Token) Token {
    var depth: usize = 0;
    var first = token;
    while (first > 0) : (first -= 1) switch (self.tree.tokenTag(first - 1)) {
        .r_paren => depth += 1,
        // Out of the arguments that hold `token`, when none was open.
        .l_paren => depth -|= 1,
        .semicolon, .r_brace, .doc_comment, .container_doc_comment => if (depth == 0) return first,
        // `.{` goes on.
        .l_brace => if (depth == 0 and (first < 2 or self.tree.tokenTag(first - 2) != .period)) return first,
        else => {},
    };
    return first;
}

fn hasReasonAbove(self: *const Source, line: usize) bool {
    return line > 0 and !self.lines[line - 1].has_code and isReason(self.lines[line - 1]);
}

fn isReason(line: Line) bool {
    const comment = line.comment orelse return false;
    return comment.len != 0 and !std.mem.startsWith(u8, comment, "lint:");
}

/// The value of `const name = ...`, as code at `at` finds it: in its own functions first, then outside of them.
pub fn declared(self: *const Source, wanted: []const u8, at: Token) ?Node.Index {
    var found: ?Node.Index = null;
    var innermost: Token = 0;
    for (0..self.tree.nodes.len) |i| {
        const declaration = self.tree.fullVarDecl(self.nodeAt(i)) orelse continue;
        if (!std.mem.eql(u8, self.name(declaration.ast.mut_token + 1), wanted)) continue;
        const first = if (self.enclosingFunction(declaration.ast.mut_token)) |function| first: {
            if (!function.span.contains(at)) continue;
            break :first function.span.first;
        } else 0;
        if (found != null and first <= innermost) continue;
        found = declaration.ast.init_node.unwrap();
        innermost = first;
    }
    return found;
}

/// Whether a variable is an array, as far as its declaration says.
pub fn isArray(self: *const Source, declaration: Ast.full.VarDecl) bool {
    if (declaration.ast.type_node.unwrap()) |node| return self.tree.fullArrayType(node) != null;
    var two: [2]Node.Index = undefined;
    const init_array = self.tree.fullArrayInit(&two, declaration.ast.init_node.unwrap() orelse return false) orelse return false;
    return self.tree.fullArrayType(init_array.ast.type_expr.unwrap() orelse return false) != null;
}

/// The error set of a function is not empty: it may fail.
pub fn canFail(self: *const Source, function: Function) bool {
    const returned = function.proto.ast.return_type.unwrap() orelse return false;
    return self.tree.nodeTag(returned) == .error_union or self.tree.tokenTag(self.tree.firstToken(returned) - 1) == .bang;
}

test "comments are found between tokens, and not in strings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source: Source = try .init(arena.allocator(), "src/a.zig",
        \\// above
        \\const a = "// no"; // beside
        \\/// doc
        \\const b =
        \\    \\// no
        \\;
        \\// last
    );
    const expected = [_]?[]const u8{ "above", "beside", null, null, null, null, "last" };
    try std.testing.expectEqual(expected.len, source.lines.len);
    for (expected, source.lines) |comment, line| {
        if (comment) |text| try std.testing.expectEqualStrings(text, line.comment.?) else try std.testing.expectEqual(null, line.comment);
    }
    try std.testing.expect(!source.lines[0].has_code and source.lines[1].has_code);
}

test "a comment explains its line, and the statement below it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source: Source = try .init(arena.allocator(), "src/a.zig",
        \\fn a() void {
        \\    // why
        \\    call(&.{
        \\        .x = one(.{ .y = 1 }),
        \\    }) catch unreachable;
        \\    other() catch unreachable;
        \\}
    );
    var explained: [2]bool = undefined;
    var count: usize = 0;
    for (source.tree.tokens.items(.tag), 0..) |tag, i| if (tag == .keyword_unreachable) {
        explained[count] = source.isExplained(@intCast(i));
        count += 1;
    };
    try std.testing.expectEqual([2]bool{ true, false }, explained);
}

test "a test inside a type hides only itself" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source: Source = try .init(arena.allocator(), "src/a.zig",
        \\const Inner = struct { test { a(); } };
        \\fn b() void {}
        \\test { c(); }
        \\fn d() void {}
    );
    for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        if (tag != .identifier or source.name(@intCast(i)).len != 1) continue;
        const is_test = source.name(@intCast(i))[0] != 'b';
        try std.testing.expectEqual(is_test, source.isTest(@intCast(i)));
    }
}

test "what a file is for follows from its path" {
    try std.testing.expectEqual(.library, Kind.of("src/gpu.zig"));
    try std.testing.expectEqual(.app, Kind.of("examples/ui/main.zig"));
    try std.testing.expectEqual(.app, Kind.of("src/main.zig"));
    try std.testing.expectEqual(.@"test", Kind.of("tests/gpu.zig"));
    try std.testing.expectEqual(.build, Kind.of("template/build.zig"));
}
