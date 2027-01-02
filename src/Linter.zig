//! All files of a package, checked together. Add them, then `run`.

const Linter = @This();

const std = @import("std");
const Allow = @import("Allow.zig");
const Check = @import("Check.zig");
const Rule = @import("rule.zig").Rule;
const Source = @import("Source.zig");
const import_cycles = @import("import_cycles.zig");
const fields = @import("rules/fields.zig");
const layout = @import("rules/layout.zig");

/// Keeps everything until the end.
arena: std.mem.Allocator,
sources: std.ArrayList(Source) = .empty,
findings: std.ArrayList(Check.Finding) = .empty,

/// Each looks at one file. `tested_files` has them too.
const checks = [_]*const fn (Check) Check.Error!void{
    @import("rules/errors.zig").check,
    @import("rules/memory.zig").check,
    @import("rules/freed.zig").check,
    @import("rules/escapes.zig").check,
    fields.check,
    @import("rules/loans.zig").check,
    @import("rules/outside_input.zig").check,
    @import("rules/padding.zig").check,
    @import("rules/design.zig").check,
    @import("rules/naming.zig").check,
    layout.check,
    @import("rules/comments.zig").check,
};

/// `path` is from the root of the package, with `/`. Both have to live as long as the arena.
pub fn add(self: *Linter, path: []const u8, text: [:0]const u8) Check.Error!void {
    try self.sources.append(self.arena, try .init(self.arena, path, text));
}

/// What is wrong, by file and line. Valid as long as the arena.
pub fn run(self: *Linter) Check.Error![]const Check.Finding {
    // Folders list their files in any order, and some findings depend on it.
    std.mem.sort(Source, self.sources.items, {}, struct {
        fn isBefore(_: void, a: Source, b: Source) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.isBefore);
    const hooks = try self.findHooks();
    const owners = try self.findOwners();
    var kept: std.ArrayList(Check.Finding) = .empty;
    const allows = try self.arena.alloc([]Allow, self.sources.items.len);
    for (self.sources.items, allows) |*source, *of_source| of_source.* = try Allow.collect(self.arena, source, &kept);
    try import_cycles.check(self.arena, self.sources.items, allows, &self.findings);
    for (self.sources.items) |*source| {
        const c: Check = .{ .arena = self.arena, .source = source, .hooks = &hooks, .owners = &owners, .findings = &self.findings };
        if (source.tree.errors.len != 0) {
            for (source.tree.errors) |parse_error| {
                // It belongs to the error before.
                if (parse_error.is_note) continue;
                var message: std.Io.Writer.Allocating = .init(self.arena);
                source.tree.renderError(parse_error, &message.writer) catch return error.OutOfMemory;
                try c.report(.syntax, parse_error.token, "{s}", .{message.written()});
            }
        } else if (std.mem.endsWith(u8, source.path, ".zon")) {
            try layout.format(c);
        } else for (checks) |check| try check(c);
    }

    for (self.sources.items, allows) |*source, of_source| {
        for (self.findings.items) |finding| {
            if (!std.mem.eql(u8, finding.path, source.path)) continue;
            const is_allowed = for (of_source) |*allow| {
                if (!allow.covers(finding)) continue;
                allow.is_used = true;
                break true;
            } else false;
            if (!is_allowed) try kept.append(self.arena, finding);
        }
        for (of_source) |allow| if (!allow.is_used)
            try Allow.problem(self.arena, source.path, &kept, allow.line, "nothing here needs this any more: remove it");
    }
    std.mem.sort(Check.Finding, kept.items, {}, Check.Finding.isBefore);
    return withoutRepeats(kept.items);
}

/// Two expressions around the same mistake both find it.
fn withoutRepeats(findings: []Check.Finding) []const Check.Finding {
    var count: usize = 0;
    for (findings) |finding| {
        if (count != 0) {
            const last = findings[count - 1];
            const is_same_place = last.line == finding.line and last.column == finding.column;
            if (is_same_place and last.rule == finding.rule and std.mem.eql(u8, last.path, finding.path)) continue;
        }
        findings[count] = finding;
        count += 1;
    }
    return findings[0..count];
}

fn findHooks(self: *Linter) Check.Error!std.StringHashMapUnmanaged(void) {
    var hooks: std.StringHashMapUnmanaged(void) = .empty;
    for (self.sources.items) |*source| for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        if (tag != .builtin or !source.isBuiltin(@intCast(i), "@hasDecl")) continue;
        const call = source.tree.tokens.items(.tag)[i..];
        const end = std.mem.findScalar(std.zig.Token.Tag, call, .r_paren) orelse continue;
        if (call[end - 1] != .string_literal) continue;
        try hooks.put(self.arena, std.mem.trim(u8, source.tree.tokenSlice(@intCast(i + end - 1)), "\""), {});
    };
    return hooks;
}

fn findOwners(self: *Linter) Check.Error!std.StringHashMapUnmanaged(void) {
    var owners: std.StringHashMapUnmanaged(void) = .empty;
    for (self.sources.items) |*source| {
        if (source.functions.len != 0 and fields.deinitOf(source, source.tree.rootDecls()) != null) try owners.put(self.arena, source.path, {});
    }
    return owners;
}

test "a finding passes with a reason only" {
    try expect(
        \\const A_B = 1; // lint: allow(naming) the format calls it that
        \\// lint: allow(naming) the format calls it that
        \\const C_D = 1;
        \\const E_F = 1; // lint: allow(naming)
        \\const g = 1; // lint: allow(naming) it is fine already
        \\const h = 1; // lint: allow(everything) please
        \\
    , &.{ .{ 4, .allow }, .{ 4, .naming }, .{ 5, .allow }, .{ 6, .allow } });
}

fn expect(text: [:0]const u8, expected: []const Check.Expected) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var linter: Linter = .{ .arena = arena.allocator() };
    try linter.add("src/a.zig", text);
    try Check.expectFindings(expected, try linter.run());
}

test "a whole file passes with a reason" {
    try expect(
        \\//! Names of the format.
        \\//! lint: allow(naming) the format calls them that
        \\
        \\const A_B = 1;
        \\const C_D = 1;
        \\
    , &.{});
}

test "code that does not parse is a finding, at each place" {
    try expect("const a = ;\nconst b = ;\n", &.{ .{ 1, .syntax }, .{ 2, .syntax } });
}

test "the order in which files come changes nothing" {
    // The comment stands above another, which still is above the import.
    const files = [_][2][:0]const u8{
        .{ "src/a.zig", "// lint: allow(import_cycle) they own each other\n// Really.\nconst b = @import(\"b.zig\");\n" },
        .{ "src/b.zig", "const a = @import(\"a.zig\");\n" },
    };
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var linter: Linter = .{ .arena = arena.allocator() };
        for (order) |i| try linter.add(files[i][0], files[i][1]);
        try Check.expectFindings(&.{}, try linter.run());
    }
}

/// Where the tests of the rules are.
const tested_files = [_][]const u8{
    @embedFile("Linter.zig"),
    @embedFile("import_cycles.zig"),
    @embedFile("rules/comments.zig"),
    @embedFile("rules/design.zig"),
    @embedFile("rules/errors.zig"),
    @embedFile("rules/escapes.zig"),
    @embedFile("rules/fields.zig"),
    @embedFile("rules/freed.zig"),
    @embedFile("rules/layout.zig"),
    @embedFile("rules/loans.zig"),
    @embedFile("rules/memory.zig"),
    @embedFile("rules/naming.zig"),
    @embedFile("rules/outside_input.zig"),
    @embedFile("rules/padding.zig"),
};

test "every rule has a test that expects it" {
    for (std.enums.values(Rule)) |rule| {
        var buffer: [64]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buffer, ", .{t} }}", .{rule});
        const is_tested = for (tested_files) |text| {
            const tests = std.mem.find(u8, text, "\ntest \"") orelse continue;
            if (std.mem.find(u8, text[tests..], expected) != null) break true;
        } else false;
        errdefer std.debug.print("no test expects {t}\n", .{rule});
        try std.testing.expect(is_tested);
    }
}

test "the standard explains every rule" {
    const standard = @embedFile("PROJECT_STANDARDS.md");
    inline for (@typeInfo(Rule).@"enum".field_names) |name| {
        errdefer std.debug.print("PROJECT_STANDARDS.md does not mention {s}\n", .{name});
        try std.testing.expect(std.mem.find(u8, standard, "`" ++ name ++ "`") != null);
    }
}
