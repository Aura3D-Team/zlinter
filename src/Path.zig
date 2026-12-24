//! A variable or a field of one, such as `self.list`, by the names that lead to it.

const Path = @This();

const std = @import("std");
const Source = @import("Source.zig");
const Node = std.zig.Ast.Node;
const Token = std.zig.Ast.TokenIndex;

root: []const u8,
fields: []const []const u8 = &.{},

/// What `node` names. Null for the result of a call, an element of an array and the like.
pub fn of(arena: std.mem.Allocator, source: *const Source, node: Node.Index) std.mem.Allocator.Error!?Path {
    const tree = &source.tree;
    switch (tree.nodeTag(node)) {
        .identifier => return .{ .root = source.name(tree.nodeMainToken(node)) },
        .field_access => {
            const parent, const field = tree.nodeData(node).node_and_token;
            const path = try of(arena, source, parent) orelse return null;
            const fields = try arena.alloc([]const u8, path.fields.len + 1);
            @memcpy(fields[0..path.fields.len], path.fields);
            fields[path.fields.len] = source.name(field);
            return .{ .root = path.root, .fields = fields };
        },
        else => return null,
    }
}

/// As the code writes it.
pub fn format(self: Path, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(self.root);
    for (self.fields) |field| try writer.print(".{s}", .{field});
}

/// The last token of this path when it starts at `token`.
pub fn endAt(self: Path, source: *const Source, token: Token) ?Token {
    if (!source.isVariable(token, self.root)) return null;
    var end = token;
    for (self.fields) |field| {
        if (!source.isAt(end + 1, &.{ .period, .identifier }) or !std.mem.eql(u8, source.name(end + 2), field)) return null;
        end += 2;
    }
    return end;
}

/// The name of the method called on this path at `token`: `append` in `self.list.append(x)`.
pub fn methodAt(self: Path, source: *const Source, token: Token) ?Token {
    const end = self.endAt(source, token) orelse return null;
    return if (source.isAt(end + 1, &.{ .period, .identifier, .l_paren })) end + 2 else null;
}

/// Both name the same.
pub fn eql(self: Path, other: Path) bool {
    if (!std.mem.eql(u8, self.root, other.root) or self.fields.len != other.fields.len) return false;
    for (self.fields, other.fields) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}
