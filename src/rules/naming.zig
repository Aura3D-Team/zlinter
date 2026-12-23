//! PascalCase for types, camelCase for functions, snake_case for the rest. The parser knows no types: where the right
//! side of a declaration does not tell whether it is one, both pass.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Token = Ast.TokenIndex;
const Check = @import("../Check.zig");
const Source = @import("../Source.zig");

const Case = enum {
    pascal,
    camel,
    snake,

    fn of(name: []const u8) ?Case {
        // An acronym is a word: `HttpClient`.
        var capitals: usize = 0;
        for (name) |byte| {
            capitals = if (std.ascii.isUpper(byte)) capitals + 1 else 0;
            if (capitals > 2) return null;
        }
        const has_underscore = std.mem.findScalar(u8, name, '_') != null;
        const has_capital = for (name) |byte| {
            if (std.ascii.isUpper(byte)) break true;
        } else false;
        if (std.ascii.isUpper(name[0])) return if (has_underscore) null else .pascal;
        if (!has_capital) return .snake;
        return if (has_underscore) null else .camel;
    }

    /// One lowercase word is both snake_case and camelCase.
    fn fits(name: []const u8, expected: Case) bool {
        const case = of(name) orelse return false;
        return case == expected or
            (expected == .camel and case == .snake and std.mem.findScalar(u8, name, '_') == null);
    }

    fn label(self: Case) []const u8 {
        return switch (self) {
            .pascal => "PascalCase",
            .camel => "camelCase",
            .snake => "snake_case",
        };
    }
};

/// Reports names that are not in the case of what they name.
pub fn check(c: Check) Check.Error!void {
    const source = c.source;
    const tree = &source.tree;
    for (0..tree.nodes.len) |i| {
        const node = source.nodeAt(i);
        var two: [2]Node.Index = undefined;
        if (tree.fullVarDecl(node)) |declaration| {
            if (declaration.extern_export_token != null) continue;
            const case = caseOfValue(source, declaration.ast.init_node) orelse
                if (declaration.ast.type_node != .none) Case.snake else null;
            const token = declaration.ast.mut_token + 1;
            if (case) |expected| {
                try expectCase(c, token, expected, "a constant or variable");
            } else if (Case.of(source.name(token)) == null) {
                try c.report(.naming, token, "`{s}` is in no case of the standard: types are PascalCase, values snake_case", .{source.name(token)});
            }
        } else if (tree.fullContainerField(node)) |field| {
            if (field.ast.tuple_like or tree.tokenTag(field.ast.main_token) != .identifier) continue;
            // A pointer to a function is called like one.
            const type_node = field.ast.type_expr.unwrap();
            const is_function = type_node != null and source.find(source.span(type_node.?), .keyword_fn) != null;
            if (is_function and Case.fits(source.name(field.ast.main_token), .camel)) continue;
            const case: Case = if (isTypeKeyword(source, field.ast.type_expr)) .pascal else .snake;
            try expectCase(c, field.ast.main_token, case, "a field");
        } else if (tree.fullContainerDecl(&two, node)) |container| {
            // The parser takes the values of an enum for types, as in a tuple.
            if (tree.tokenTag(container.ast.main_token) == .keyword_struct) continue;
            for (container.ast.members) |member| {
                const value = tree.fullContainerField(member) orelse continue;
                if (value.ast.tuple_like) try expectCase(c, value.ast.main_token, .snake, "a value of an enum");
            }
        } else if (tree.nodeTag(node) == .error_set_decl) {
            const open, const close = tree.nodeData(node).token_and_token;
            for (open..close) |token| if (tree.tokenTag(@intCast(token)) == .identifier)
                try expectCase(c, @intCast(token), .pascal, "an error");
        }
    }
    // Those without a body are declared by C.
    for (source.functions) |function| {
        const is_exported = if (function.proto.extern_export_inline_token) |token| tree.tokenTag(token) == .keyword_export else false;
        if (function.proto.name_token) |token| if (!is_exported) {
            if (isTypeKeyword(source, function.proto.ast.return_type))
                try expectCase(c, token, .pascal, "a function that returns a type")
            else
                try expectCase(c, token, .camel, "a function");
        };
        var parameters = function.proto.iterate(tree);
        while (parameters.next()) |parameter| {
            const token = parameter.name_token orelse continue;
            // It may be a type.
            const type_node = parameter.type_expr orelse continue;
            try expectCase(c, token, if (isTypeKeyword(source, type_node.toOptional())) .pascal else .snake, "a parameter");
        }
    }
}

fn expectCase(c: Check, token: Token, expected: Case, what: []const u8) Check.Error!void {
    // `@"..."` is a name from elsewhere.
    if (std.mem.startsWith(u8, c.source.tree.tokenSlice(token), "@")) return;
    const name = c.source.name(token);
    if (std.mem.eql(u8, name, "_") or Case.fits(name, expected)) return;
    try c.report(.naming, token, "`{s}` is {s}: write it in {s}", .{ name, what, expected.label() });
}

fn isTypeKeyword(source: *const Source, node: Node.OptionalIndex) bool {
    const index = node.unwrap() orelse return false;
    return source.tree.nodeTag(index) == .identifier and
        std.mem.eql(u8, source.tree.tokenSlice(source.tree.nodeMainToken(index)), "type");
}

/// What the right side of a declaration asks of its name, or null if that cannot be seen.
fn caseOfValue(source: *const Source, value: Node.OptionalIndex) ?Case {
    const tree = &source.tree;
    const node = value.unwrap() orelse return null;
    var two: [2]Node.Index = undefined;
    if (tree.fullContainerDecl(&two, node)) |container| {
        for (container.ast.members) |member| if (tree.fullContainerField(member) != null) return .pascal;
        return null; // without fields it may be a namespace
    }
    if (tree.fullPtrType(node) != null or tree.fullArrayType(node) != null) return .pascal;
    if (tree.fullStructInit(&two, node) != null or tree.fullArrayInit(&two, node) != null) return .snake;
    if (tree.builtinCallParams(&two, node)) |_| {
        const builtin = tree.tokenSlice(tree.nodeMainToken(node));
        if (std.mem.eql(u8, builtin, "@This")) return .pascal;
        return null;
    }
    return switch (tree.nodeTag(node)) {
        .error_set_decl, .merge_error_sets, .optional_type => .pascal,
        .number_literal, .string_literal, .multiline_string_literal, .char_literal, .enum_literal => .snake,
        .negation, .bool_and, .bool_or, .bool_not, .add, .sub, .mul, .div, .@"try", .deref => .snake,
        else => null,
    };
}

test "each name in its case" {
    try Check.expect(check, "src/a.zig",
        \\const MAX_FRAMES = 3;
        \\const max_frames = 3;
        \\const point = struct { x: f32 };
        \\const names = struct { const a = 1; };
        \\const Error = error{ OutOfMemory, device_lost };
        \\extern fn stbi_load() void;
        \\fn begin_frame(frameIndex: usize) void {}
        \\fn list(comptime T: type) type {}
        \\fn parseHTTP() void {}
        \\const Mode = enum { windowed, FullScreen };
        \\const Alias = other.Thing;
        \\const c = @import("c.zig");
        \\fn close() void {}
        \\const @"ODD_name" = 1;
        \\const Table = struct { readAll: *const fn () void, count: u32 };
    , &.{
        .{ 1, .naming }, .{ 3, .naming }, .{ 5, .naming }, .{ 7, .naming }, .{ 7, .naming }, .{ 8, .naming }, .{ 9, .naming }, .{ 10, .naming },
    });
}
