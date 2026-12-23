//! A comment that lets one finding pass, always with a reason:
//!
//!     // lint: allow(mutex) the driver calls this from its own threads
//!
//! It counts for its own line, or for the next line of code when it stands alone. Written `//!` at the top of a file, it
//! counts for all of it. One that lets nothing pass is reported, so none outlives its cause.

const Allow = @This();

const std = @import("std");
const Check = @import("Check.zig");
const Source = @import("Source.zig");
const Rule = @import("rule.zig").Rule;

rule: Rule,
/// Where the comment is, from 1.
line: usize,
/// The line it counts for, from 1. Null for the file.
target: ?usize,
is_used: bool = false,

/// Reads those of `source`, and reports the ones that are wrong.
pub fn collect(arena: std.mem.Allocator, source: *const Source, findings: *std.ArrayList(Check.Finding)) Check.Error![]Allow {
    var allows: std.ArrayList(Allow) = .empty;
    for (source.lines, 0..) |line, i| {
        const comment = line.comment orelse continue;
        const target = if (line.has_code) i else for (source.lines[i + 1 ..], i + 1..) |next, at| {
            if (next.has_code) break at;
        } else i;
        try add(arena, source, findings, &allows, comment, i + 1, target + 1);
    }
    for (source.tree.tokens.items(.tag), 0..) |tag, i| {
        if (tag != .container_doc_comment) continue;
        const comment = source.tree.tokenSlice(@intCast(i))["//!".len..];
        try add(arena, source, findings, &allows, comment, source.lineOf(@intCast(i)) + 1, null);
    }
    return allows.items;
}

fn add(
    arena: std.mem.Allocator,
    source: *const Source,
    findings: *std.ArrayList(Check.Finding),
    allows: *std.ArrayList(Allow),
    comment: []const u8,
    line: usize,
    target: ?usize,
) Check.Error!void {
    const text = std.mem.trim(u8, comment, " \t\r");
    const start = "lint:";
    if (!std.mem.startsWith(u8, text, start)) return;
    const rule, const reason = parse(text[start.len..]) orelse
        return problem(arena, source.path, findings, line, "write `lint: allow(rule) reason`, with a rule of `zlinter --rules`");
    if (reason.len == 0) return problem(arena, source.path, findings, line, "say why this is allowed, after the parenthesis");
    try allows.append(arena, .{ .rule = rule, .line = line, .target = target });
}

fn parse(text: []const u8) ?struct { Rule, []const u8 } {
    const trimmed = std.mem.trimStart(u8, text, " ");
    const start = "allow(";
    if (!std.mem.startsWith(u8, trimmed, start)) return null;
    const end = std.mem.findScalar(u8, trimmed, ')') orelse return null;
    const rule = std.meta.stringToEnum(Rule, trimmed[start.len..end]) orelse return null;
    return if (rule.isAlwaysOn()) null else .{ rule, std.mem.trim(u8, trimmed[end + 1 ..], " ") };
}

/// Whether it lets `finding` pass, of the same file.
pub fn covers(self: Allow, finding: Check.Finding) bool {
    return self.rule == finding.rule and (self.target == null or self.target == finding.line);
}

/// Reports a comment for the linter that is itself wrong.
pub fn problem(
    arena: std.mem.Allocator,
    path: []const u8,
    findings: *std.ArrayList(Check.Finding),
    line: usize,
    message: []const u8,
) Check.Error!void {
    try findings.append(arena, .{ .path = path, .line = line, .column = 1, .rule = .allow, .message = message });
}
