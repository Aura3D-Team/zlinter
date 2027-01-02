//! `import_cycle`: files that reach each other through `@import` cannot be read, tested or moved one at a time. Zig
//! compiles them all the same. Imports in tests do not count.
//!
//! Two types that point to each other need it. `// lint: allow(import_cycle) reason` at one of the imports cuts the cycle
//! there.

const std = @import("std");
const Allow = @import("Allow.zig");
const Check = @import("Check.zig");
const Source = @import("Source.zig");

/// Reports each cycle once, at the import that closes it. `allows` has the comments of each of `sources`.
pub fn check(
    arena: std.mem.Allocator,
    sources: []const Source,
    allows: []const []const Allow,
    findings: *std.ArrayList(Check.Finding),
) Check.Error!void {
    var walk: Walk = .{
        .arena = arena,
        .sources = sources,
        .allows = allows,
        .findings = findings,
        .states = try arena.alloc(Walk.State, sources.len),
    };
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
    allows: []const []const Allow,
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
            if (import.to == index) {
                try self.reportAt(index, import.token, "this file imports itself: `@This()` is what it is, and its own names need nothing before them", .{});
            } else if (self.isCut(import)) {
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
            if (tag != .builtin or source.isTest(token)) continue;
            const path = try source.importAt(self.arena, token) orelse continue;
            const to = self.by_path.get(path) orelse continue; // a package, or generated
            try imports.append(self.arena, .{ .from = index, .to = to, .token = token });
        }
        return imports.items;
    }

    fn isCut(self: *const Walk, import: Import) bool {
        const line = self.sources[import.from].lineOf(import.token) + 1;
        for (self.allows[import.from]) |allow| {
            if (allow.rule == .import_cycle and (allow.target == null or allow.target == line)) return true;
        }
        return false;
    }

    fn report(self: *Walk, index: usize, token: std.zig.Ast.TokenIndex, cycle: []const usize) Check.Error!void {
        var names: std.ArrayList(u8) = .empty;
        for (cycle) |file| try names.print(self.arena, "{s} -> ", .{self.sources[file].path});
        const first = self.sources[cycle[0]].path;
        try self.reportAt(index, token, "{s}{s}: move what both need into a file of its own", .{ names.items, first });
    }

    fn reportAt(self: *Walk, index: usize, token: std.zig.Ast.TokenIndex, comptime format: []const u8, args: anytype) Check.Error!void {
        const c: Check = .{ .arena = self.arena, .source = &self.sources[index], .hooks = &.empty, .owners = &.empty, .findings = self.findings };
        try c.report(.import_cycle, token, format, args);
    }
};

test "a cycle is reported once, where it closes" {
    try expect(&.{
        .{ "src/a.zig", "const b = @import(\"gpu/b.zig\");" },
        .{ "src/gpu/b.zig", "const c = @import(\"c.zig\"); test { _ = @import(\"b.zig\"); }" },
        .{ "src/gpu/c.zig", "const std = @import(\"std\");\nconst a = @import(\"../a.zig\");" },
    }, &.{.{ 2, .import_cycle }}, "src/gpu/c.zig");
}

test "a cut import is reported only while it closes a cycle" {
    try expect(&.{
        .{ "src/a.zig", "const b = @import(\"b.zig\");\nconst c = @import(\"c.zig\"); // lint: allow(import_cycle) old" },
        .{ "src/b.zig", "// lint: allow(import_cycle) they own each other\nconst a = @import(\"a.zig\");" },
        .{ "src/c.zig", "const d = 1;" },
    }, &.{.{ 2, .import_cycle }}, "src/b.zig");
}

test "a file that imports itself" {
    try expect(&.{.{ "src/a.zig", "const a = @import(\"a.zig\");" }}, &.{.{ 1, .import_cycle }}, "src/a.zig");
}

/// Lines of `expected` are in the file that closes the cycle.
fn expect(files: []const [2][:0]const u8, expected: []const Check.Expected, at: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var findings: std.ArrayList(Check.Finding) = .empty;
    const sources = try gpa.alloc(Source, files.len);
    const allows = try gpa.alloc([]const Allow, files.len);
    for (files, sources, allows) |file, *source, *of_source| {
        source.* = try .init(gpa, file[0], file[1]);
        of_source.* = try Allow.collect(gpa, source, &findings);
    }
    try check(gpa, sources, allows, &findings);
    try Check.expectFindings(expected, findings.items);
    for (findings.items) |found| try std.testing.expectEqualStrings(at, found.path);
}
