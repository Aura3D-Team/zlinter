//! Where things are: the name of a file, its imports, its tests, and how it is formatted.

const std = @import("std");
const Token = std.zig.Ast.TokenIndex;
const Check = @import("../Check.zig");
const Case = @import("naming.zig").Case;

/// Reports a wrong file name, late imports, public code below tests, and formatting.
pub fn check(c: Check) Check.Error!void {
    try format(c);
    try fileName(c);
    const source = c.source;
    const tree = &source.tree;

    var is_past_imports = false;
    var is_past_tests = false;
    for (tree.rootDecls()) |node| {
        const token = tree.firstToken(node);
        if (tree.nodeTag(node) == .test_decl) {
            is_past_tests = true;
            continue;
        }
        if (is_past_tests and (tree.tokenTag(token) == .keyword_pub or tree.fullContainerField(node) != null))
            try c.report(.code_after_tests, token, "tests go at the bottom: move this above them", .{});
        const declaration = tree.fullVarDecl(node) orelse {
            is_past_imports = true;
            continue;
        };
        const value = declaration.ast.init_node.unwrap() orelse continue;
        if (source.isBuiltin(tree.firstToken(value), "@import")) {
            if (is_past_imports and !is_past_tests and tree.tokenTag(token) != .keyword_pub)
                try c.report(.late_import, token, "imports go at the top of the file", .{});
        }
    }
    // The build script asks for packages where it needs them, some only for some targets.
    if (source.kind == .build) return;
    for (tree.tokens.items(.tag), 0..) |tag, i| {
        const token: Token = @intCast(i);
        if (tag == .builtin and source.isBuiltin(token, "@import") and source.enclosingFunction(token) != null and !source.isTest(token))
            try c.report(.late_import, token, "imports go at the top of the file, not in a function", .{});
    }
}

/// As `zig fmt`. Also for `.zon` files, which have no other rule.
pub fn format(c: Check) Check.Error!void {
    const source = c.source;
    const formatted = try source.tree.renderAlloc(c.arena);
    const at = std.mem.findDiff(u8, source.tree.source, formatted) orelse return;
    const line = std.mem.count(u8, source.tree.source[0..at], "\n");
    try c.findings.append(c.arena, .{
        .path = source.path,
        .line = line + 1,
        .column = at - source.lines[line].start + 1,
        .rule = .format,
        .message = "not formatted from here on: `zig build lint -- --fix`",
    });
}

fn fileName(c: Check) Check.Error!void {
    const source = c.source;
    const has_fields = for (source.tree.rootDecls()) |node| {
        if (source.tree.fullContainerField(node) != null) break true;
    } else false;
    const case = Case.of(std.fs.path.stem(std.fs.path.basenamePosix(source.path)));
    if (has_fields and case != .pascal) try c.report(.file_name, 0, "a file with fields is a type: name it in PascalCase", .{});
    if (!has_fields and case != .snake) try c.report(.file_name, 0, "a file without fields is a namespace: name it in snake_case", .{});
}

test "imports first, tests last" {
    try Check.expect(check, "src/a.zig",
        \\const std = @import("std");
        \\
        \\fn a() void {
        \\    const b = @import("b.zig");
        \\    _ = b;
        \\}
        \\
        \\const c = @import("c.zig");
        \\
        \\test {
        \\    _ = @import("d.zig");
        \\}
        \\
        \\pub fn e() void {}
        \\
    , &.{ .{ 4, .late_import }, .{ 8, .late_import }, .{ 14, .code_after_tests } });
}

test "the name of a file tells whether it is a type" {
    try Check.expect(check, "src/Window.zig", "handle: u32,\n", &.{});
    try Check.expect(check, "src/window.zig", "handle: u32,\n", &.{.{ 1, .file_name }});
    try Check.expect(check, "src/Math.zig", "const pi = 3;\n", &.{.{ 1, .file_name }});
    try Check.expect(check, "src/myFile.zig", "const pi = 3;\n", &.{.{ 1, .file_name }});
}

test "formatting is that of zig fmt" {
    try Check.expect(check, "src/a.zig", "const a = 1;\nconst b=2;\n", &.{.{ 2, .format }});
}
