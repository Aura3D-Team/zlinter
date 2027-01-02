//! Checks Zig code against PROJECT_STANDARDS.md:
//!
//!     zlinter [--fix] [--only rule] [folder]
//!     zlinter --rules
//!
//! Prints one line for each problem, as the compiler does, and exits with 1 if there is any, and with 2 if it could not
//! look. `--fix` formats the files.

const std = @import("std");
const build_options = @import("build_options");
const Linter = @import("Linter.zig");
const Rule = @import("rule.zig").Rule;

const usage =
    \\Usage: zlinter [--fix] [--only rule] [folder]
    \\
    \\  --fix         format the files first
    \\  --only rule   report nothing else, besides code that does not parse
    \\  --rules       list the rules
    \\  --version
    \\  --help
    \\
    \\Exits with 0 when all is well, 1 when there are problems, and 2 when it could not look.
    \\Hidden folders, zig-out and zig-pkg are left out, and so are links to folders.
    \\
;

/// What the command line asks for, besides checking.
const Question = enum { @"--rules", @"--version", @"--help" };

const could_not_look = 2;

const Arguments = struct {
    /// The working folder when none is given.
    folder: []const u8 = ".",
    is_fixing: bool = false,
    only: ?Rule = null,
};

pub fn main(init: std.process.Init) !u8 {
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file.interface;
    const code = run(init, out) catch |err| code: {
        try out.print("error: {t}\n", .{err});
        break :code could_not_look;
    };
    try out.flush();
    return code;
}

fn run(init: std.process.Init, out: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const texts = try init.minimal.args.toSlice(arena);
    if (texts.len == 2) if (std.meta.stringToEnum(Question, texts[1])) |question| {
        switch (question) {
            .@"--rules" => for (std.enums.values(Rule)) |rule| try out.print("{t:<20}{s}\n", .{ rule, rule.summary() }),
            .@"--version" => try out.writeAll(build_options.zlinter_version ++ "\n"),
            .@"--help" => try out.writeAll(usage),
        }
        return 0;
    };
    const arguments = parse(texts[1..]) orelse {
        try out.writeAll(usage);
        return could_not_look;
    };

    var linter: Linter = .{ .arena = arena };
    var folder = std.Io.Dir.cwd().openDir(io, arguments.folder, .{ .iterate = true }) catch |err| {
        try out.print("error: {s}: {t}\n", .{ arguments.folder, err });
        return could_not_look;
    };
    defer folder.close(io);
    // No `deinit`: the program ends after it, and what that takes is not the same in every version of Zig.
    var walker = try folder.walkSelectively(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (isSource(entry.basename)) try walker.enter(io, entry);
            continue;
        }
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const extension = std.fs.path.extension(entry.basename);
        if (!std.mem.eql(u8, extension, ".zig") and !std.mem.eql(u8, extension, ".zon")) continue;
        const text = try folder.readFileAllocOptions(io, entry.path, arena, .unlimited, .of(u8), 0);
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        try linter.add(path, if (arguments.is_fixing) try formatted(arena, io, folder, path, text) else text);
    }
    if (linter.sources.items.len == 0) {
        try out.print("error: {s}: no Zig files here\n", .{arguments.folder});
        return could_not_look;
    }

    var count: usize = 0;
    for (try linter.run()) |finding| {
        // Of a file that does not parse nothing else is known.
        if (arguments.only) |only| if (finding.rule != only and finding.rule != .syntax) continue;
        count += 1;
        try out.print("{s}:{d}:{d}: error: {s} [{t}]\n", .{ finding.path, finding.line, finding.column, finding.message, finding.rule });
    }
    if (count != 0) try out.print("{d} problems in {d} files\n", .{ count, linter.sources.items.len });
    return @intFromBool(count != 0);
}

fn parse(texts: []const [:0]const u8) ?Arguments {
    var arguments: Arguments = .{};
    var has_folder = false;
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
        } else {
            // One at a time: each is a package of its own.
            if (has_folder) return null;
            has_folder = true;
            arguments.folder = text;
        }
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
    if (std.mem.eql(u8, result, text)) return result;
    // Whole or not at all, should it be interrupted.
    const stat = try folder.statFile(io, path, .{});
    var file = try folder.createFileAtomic(io, path, .{ .permissions = stat.permissions, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, result);
    try file.replace(io);
    return result;
}

test "one folder, and only known options" {
    try std.testing.expectEqualStrings("src", parse(&.{ "--fix", "src" }).?.folder);
    try std.testing.expectEqual(.naming, parse(&.{ "--only", "naming" }).?.only);
    try std.testing.expectEqual(null, parse(&.{ "src", "tests" }));
    try std.testing.expectEqual(null, parse(&.{"--all"}));
    try std.testing.expectEqual(null, parse(&.{"--only"}));
}

test {
    _ = Linter;
}
