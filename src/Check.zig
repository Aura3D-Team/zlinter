//! What a check in `rules/` gets: the file to look at, and where to report.

const Check = @This();

const std = @import("std");
const Source = @import("Source.zig");
const Rule = @import("rule.zig").Rule;

arena: std.mem.Allocator,
source: *const Source,
/// Names some file looks for with `@hasDecl`: functions like that follow an interface documented there.
hooks: *const std.StringHashMapUnmanaged(void),
/// The files that are a type with a `deinit`.
owners: *const std.StringHashMapUnmanaged(void),
findings: *std.ArrayList(Finding),

pub const Error = std.mem.Allocator.Error;

/// One problem, at one place. Lines and columns count from 1.
pub const Finding = struct {
    path: []const u8,
    line: usize,
    column: usize,
    rule: Rule,
    message: []const u8,

    /// By file, then from top to bottom, and the same ones side by side.
    pub fn isBefore(_: void, a: Finding, b: Finding) bool {
        return switch (std.mem.order(u8, a.path, b.path)) {
            .lt => true,
            .gt => false,
            .eq => if (a.line != b.line)
                a.line < b.line
            else if (a.column != b.column)
                a.column < b.column
            else
                @backingInt(a.rule) < @backingInt(b.rule),
        };
    }
};

/// For tests: a finding by its line and rule.
pub const Expected = struct { usize, Rule };

/// Says what is wrong at `token`, and what to do instead.
pub fn report(self: Check, rule: Rule, token: std.zig.Ast.TokenIndex, comptime format: []const u8, args: anytype) Error!void {
    const line = self.source.lineOf(token);
    try self.findings.append(self.arena, .{
        .path = self.source.path,
        .line = line + 1,
        .column = self.source.tree.tokenStart(token) - self.source.lines[line].start + 1,
        .rule = rule,
        .message = try std.fmt.allocPrint(self.arena, format, args),
    });
}

/// For tests: runs `check` over `text` as the file `path`, and compares the lines and rules it reports.
pub fn expect(
    check: *const fn (Check) Error!void,
    path: []const u8,
    text: [:0]const u8,
    expected: []const Expected,
) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source: Source = try .init(arena.allocator(), path, text);
    try std.testing.expectEqual(0, source.tree.errors.len);
    var findings: std.ArrayList(Finding) = .empty;
    try check(.{ .arena = arena.allocator(), .source = &source, .hooks = &.empty, .owners = &.empty, .findings = &findings });
    std.mem.sort(Finding, findings.items, {}, Finding.isBefore);
    try expectFindings(expected, findings.items);
}

/// For tests: compares lines and rules.
pub fn expectFindings(expected: []const Expected, findings: []const Finding) !void {
    // lint: allow(debug_print) only tests call this
    errdefer for (findings) |found| std.debug.print("{d}: {s} [{t}]\n", .{ found.line, found.message, found.rule });
    try std.testing.expectEqual(expected.len, findings.len);
    for (expected, findings) |want, found| {
        try std.testing.expectEqual(want[0], found.line);
        try std.testing.expectEqual(want[1], found.rule);
    }
}
