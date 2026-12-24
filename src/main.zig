//! Checks Zig code against PROJECT_STANDARDS.md:
//!
//!     zlinter [--fix] [--only rule] [folder]
//!     zlinter --rules
//!
//! Prints one line for each problem, as the compiler does, and exits with 1 if there is any. `--fix` formats the files.

const std = @import("std");
const Linter = @import("Linter.zig");
const Rule = @import("rule.zig").Rule;

const usage =
    \\Usage: zlinter [--fix] [--only rule] [folder]
    \\
    \\  --fix         format the files first
    \\  --only rule   report nothing else
    \\  --rules       list the rules
    \\
;

const Arguments = struct {
    folder: []const u8 = ".",
    is_fixing: bool = false,
    only: ?Rule = null,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(io, &buffer);
    const out = &file.interface;

    const texts = try init.minimal.args.toSlice(arena);
    if (texts.len == 2 and std.mem.eql(u8, texts[1], "--rules")) {
        for (std.enums.values(Rule)) |rule| try out.print("{t:<20}{s}\n", .{ rule, rule.summary() });
        try out.flush();
        return 0;
    }
    const arguments = parse(texts[1..]) orelse {
        try out.writeAll(usage);
        try out.flush();
        return 2;
    };

    var linter: Linter = .{ .arena = arena };
    var folder = try std.Io.Dir.cwd().openDir(io, arguments.folder, .{ .iterate = true });
    defer folder.close(io);
    // No `deinit`: the program ends after it, and what that takes is not the same in every version of Zig.
    var walker = try folder.walkSelectively(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (isSource(entry.basename)) try walker.enter(io, entry);
            continue;
        }
        if (entry.kind != .file) continue;
        const extension = std.fs.path.extension(entry.basename);
        if (!std.mem.eql(u8, extension, ".zig") and !std.mem.eql(u8, extension, ".zon")) continue;
        const text = try folder.readFileAllocOptions(io, entry.path, arena, .unlimited, .of(u8), 0);
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        try linter.add(path, if (arguments.is_fixing) try formatted(arena, io, folder, path, text) else text);
    }

    var count: usize = 0;
    for (try linter.run()) |finding| {
        if (arguments.only) |only| if (finding.rule != only) continue;
        count += 1;
        try out.print("{s}:{d}:{d}: error: {s} [{t}]\n", .{ finding.path, finding.line, finding.column, finding.message, finding.rule });
    }
    if (count != 0) try out.print("{d} problems in {d} files\n", .{ count, linter.sources.items.len });
    try out.flush();
    return @intFromBool(count != 0);
}

fn parse(texts: []const [:0]const u8) ?Arguments {
    var arguments: Arguments = .{};
    var i: usize = 0;
    while (i < texts.len) : (i += 1) {
        const text = texts[i];
        if (std.mem.eql(u8, text, "--fix")) {
            arguments.is_fixing = true;
        } else if (std.mem.eql(u8, text, "--only")) {
            i += 1;
            if (i == texts.len) return null;
            arguments.only = std.meta.stringToEnum(Rule, texts[i]) orelse return null;
        } else if (std.mem.startsWith(u8, text, "-")) {
            return null;
        } else arguments.folder = text;
    }
    return arguments;
}

/// Not caches, builds and downloaded packages.
fn isSource(folder: []const u8) bool {
    if (folder[0] == '.') return false;
    return !std.mem.eql(u8, folder, "zig-out") and !std.mem.eql(u8, folder, "zig-pkg");
}

/// `text` as `zig fmt` would have it, also in the file. One that does not parse stays.
fn formatted(arena: std.mem.Allocator, io: std.Io, folder: std.Io.Dir, path: []const u8, text: [:0]const u8) ![:0]const u8 {
    const mode: std.zig.Ast.Mode = if (std.mem.endsWith(u8, path, ".zon")) .zon else .zig;
    const tree: std.zig.Ast = try .parse(arena, text, .{ .mode = mode });
    if (tree.errors.len != 0) return text;
    const result = try arena.dupeSentinel(u8, try tree.renderAlloc(arena), 0);
    if (!std.mem.eql(u8, result, text)) try folder.writeFile(io, .{ .sub_path = path, .data = result });
    return result;
}

test {
    _ = Linter;
}
