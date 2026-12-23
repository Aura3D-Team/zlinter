//! `import_cycle`: files that reach each other through `@import` cannot be read, tested or moved one at a time. Zig
//! compiles them all the same. Imports in tests do not count.
//!
//! Two types that point to each other need it. `// lint: allow(import_cycle) reason` at one of the imports cuts the cycle
//! there.

const std = @import("std");
const Check = @import("Check.zig");
const Source = @import("Source.zig");

/// Reports each cycle once, at the import that closes it.
pub fn check(arena: std.mem.Allocator, sources: []const Source, findings: *std.ArrayList(Check.Finding)) Check.Error!void {
    var walk: Walk = .{ .arena = arena, .sources = sources, .findings = findings, .states = try arena.alloc(Walk.State, sources.len) };
    @memset(walk.states, .new);
    for (sources) |source| try walk.by_path.put(arena, source.path, walk.by_path.count());
    for (0..sources.len) |i| if (walk.states[i] == .new) try walk.visit(i);
    // Reported too, so that each comment has something to allow as long as there is a cycle.
    for (walk.cuts.items) |cut| {
        @memset(walk.states, .new);
        if (try walk.reaches(cut.to, cut.from)) try walk.report(cut.from, cut.token, &.{ cut.from, cut.to });
    }
}

const Walk = struct {
    arena: std.mem.Allocator,
    sources: []const Source,
    findings: *std.ArrayList(Check.Finding),
    states: []State,
    by_path: std.StringHashMapUnmanaged(usize) = .empty,
    /// The files from the first to the one being looked at, each imported by the one before.
    trail: std.ArrayList(usize) = .empty,
    cuts: std.ArrayList(Import) = .empty,

    const State = enum { new, on_trail, done };
    const Import = struct { from: usize, to: usize, token: std.zig.Ast.TokenIndex };

    fn visit(self: *Walk, index: usize) Check.Error!void {
        self.states[index] = .on_trail;
        try self.trail.append(self.arena, index);
        for (try self.importsOf(index)) |import| {
            if (isCut(&self.sources[index], import.token)) {
                try self.cuts.append(self.arena, import);
            } else switch (self.states[import.to]) {
                .new => try self.visit(import.to),
                .done => {},
                .on_trail => {
                    // On the trail, so it is found.
                    const start = std.mem.findScalar(usize, self.trail.items, import.to).?;
                    try self.report(index, import.token, self.trail.items[start..]);
                },
            }
        }
        _ = self.trail.pop();
        self.states[index] = .done;
    }

    fn reaches(self: *Walk, from: usize, to: usize) Check.Error!bool {
        if (from == to) return true;
        self.states[from] = .done;
        for (try self.importsOf(from)) |import| {
            if (self.states[import.to] == .new and try self.reaches(import.to, to)) return true;
        }
        return false;
    }

    /// Of files in this package, outside tests.
    fn importsOf(self: *Walk, index: usize) Check.Error![]const Import {
        const source = &self.sources[index];
        var imports: std.ArrayList(Import) = .empty;
        for (source.tree.tokens.items(.tag), 0..) |tag, i| {
            const token: std.zig.Ast.TokenIndex = @intCast(i);
            if (tag != .builtin or !source.isBuiltin(token, "@import") or source.isTest(token)) continue;
            if (!source.isAt(token + 1, &.{ .l_paren, .string_literal })) continue;
            const imported = std.mem.trim(u8, source.tree.tokenSlice(token + 2), "\"");
            const folder = std.fs.path.dirnamePosix(source.path) orelse "";
            const path = try std.fs.path.resolvePosix(self.arena, &.{ folder, imported });
            const to = self.by_path.get(path) orelse continue; // a package, or generated
            try imports.append(self.arena, .{ .from = index, .to = to, .token = token });
        }
        return imports.items;
    }

    fn isCut(source: *const Source, token: std.zig.Ast.TokenIndex) bool {
        const line = source.lineOf(token);
        for (source.lines[line -| 1 .. line + 1], line -| 1..) |near, i| {
            if (i != line and near.has_code) continue;
            if (std.mem.startsWith(u8, near.comment orelse continue, "lint: allow(import_cycle)")) return true;
        }
        return false;
    }

    fn report(self: *Walk, index: usize, token: std.zig.Ast.TokenIndex, cycle: []const usize) Check.Error!void {
        var names: std.ArrayList(u8) = .empty;
        for (cycle) |file| try names.print(self.arena, "{s} -> ", .{self.sources[file].path});
        const c: Check = .{ .arena = self.arena, .source = &self.sources[index], .hooks = &.empty, .findings = self.findings };
        const first = self.sources[cycle[0]].path;
        try c.report(.import_cycle, token, "{s}{s}: move what both need into a file of its own", .{ names.items, first });
    }
};

test "a cycle is reported once, where it closes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var findings: std.ArrayList(Check.Finding) = .empty;
    try check(gpa, &.{
        try .init(gpa, "src/a.zig", "const b = @import(\"gpu/b.zig\");"),
        try .init(gpa, "src/gpu/b.zig", "const c = @import(\"c.zig\"); test { _ = @import(\"b.zig\"); }"),
        try .init(gpa, "src/gpu/c.zig", "const std = @import(\"std\");\nconst a = @import(\"../a.zig\");"),
    }, &findings);
    try std.testing.expectEqual(1, findings.items.len);
    try std.testing.expectEqualStrings("src/gpu/c.zig", findings.items[0].path);
    try std.testing.expectEqual(2, findings.items[0].line);
}

test "a cut import is reported only while it closes a cycle" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var findings: std.ArrayList(Check.Finding) = .empty;
    try check(gpa, &.{
        try .init(gpa, "src/a.zig", "const b = @import(\"b.zig\");\nconst c = @import(\"c.zig\"); // lint: allow(import_cycle) old"),
        try .init(gpa, "src/b.zig", "// lint: allow(import_cycle) they own each other\nconst a = @import(\"a.zig\");"),
        try .init(gpa, "src/c.zig", "const d = 1;"),
    }, &findings);
    try std.testing.expectEqual(1, findings.items.len);
    try std.testing.expectEqualStrings("src/b.zig", findings.items[0].path);
}
