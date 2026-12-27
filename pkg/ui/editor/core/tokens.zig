// Highlighted ranges of a text: what the syntax tree and the language server say each piece is.
const std = @import("std");
const change = @import("change.zig");

// What a piece of text is, named after the usual tree-sitter captures.
pub const Kind = enum(u8) {
    none,
    attribute,
    boolean,
    bracket,
    builtin,
    comment,
    constant,
    @"enum",
    escape,
    function,
    keyword,
    label,
    module,
    number,
    operator,
    parameter,
    property,
    punctuation,
    string,
    string_prefix,
    tag,
    type,
    variable,
    heading,
    link,
    strong,
    emphasis,
    @"error",
};

pub const Modifiers = bitpack struct(u16) {
    declaration: bool = false,
    definition: bool = false,
    readonly: bool = false,
    static: bool = false,
    deprecated: bool = false,
    documentation: bool = false,
    default_library: bool = false,
    generic: bool = false,
    _: u8 = 0,
};

pub const Token = struct {
    from: u32,
    to: u32,
    kind: Kind,
    modifiers: Modifiers = .{},
};

// Sorted tokens that don't overlap.
pub const Layer = struct {
    list: std.ArrayList(Token) = .empty,

    pub fn deinit(self: *Layer, gpa: std.mem.Allocator) void {
        self.list.deinit(gpa);
    }

    pub fn set(self: *Layer, gpa: std.mem.Allocator, tokens: []const Token) !void {
        self.list.clearRetainingCapacity();
        try self.list.appendSlice(gpa, tokens);
    }

    // Puts `tokens`, which are inside `[from, to)`, in place of those there.
    pub fn replace(self: *Layer, gpa: std.mem.Allocator, from: u32, to: u32, tokens: []const Token) !void {
        const items = self.list.items;
        const start = firstEndingAfter(items, from);
        var end = start;
        while (end < items.len and items[end].from < to) end += 1;
        // Those across an edge keep their part outside.
        const before: ?Token = if (start < end and items[start].from < from) items[start] else null;
        const after: ?Token = if (start < end and items[end - 1].to > to) items[end - 1] else null;
        try self.list.ensureUnusedCapacity(gpa, tokens.len + 2);
        self.list.replaceRangeAssumeCapacity(start, end - start, tokens);
        if (after) |t| self.list.insertAssumeCapacity(start + tokens.len, .{ .from = to, .to = t.to, .kind = t.kind, .modifiers = t.modifiers });
        if (before) |t| self.list.insertAssumeCapacity(start, .{ .from = t.from, .to = from, .kind = t.kind, .modifiers = t.modifiers });
    }

    pub fn map(self: *Layer, changes: []const change.Change) void {
        var n: usize = 0;
        for (self.list.items) |t| {
            // Text typed at a token's end is part of it until the next highlighting, as it mostly is.
            const from = change.mapPos(changes, t.from, .after);
            const to = change.mapPos(changes, t.to, .after);
            if (to <= from) continue;
            const last: u32 = if (n > 0) self.list.items[n - 1].to else 0;
            if (to <= last) continue;
            self.list.items[n] = t;
            self.list.items[n].from = @max(from, last);
            self.list.items[n].to = to;
            n += 1;
        }
        self.list.shrinkRetainingCapacity(n);
    }

    // Tokens that touch the range.
    pub fn in(self: *const Layer, from: u32, to: u32) []const Token {
        const items = self.list.items;
        const start = firstEndingAfter(items, from);
        var end = start;
        while (end < items.len and items[end].from < to) end += 1;
        return items[start..end];
    }

    pub fn at(self: *const Layer, pos: u32) ?Token {
        const items = self.list.items;
        const i = firstEndingAfter(items, pos);
        return if (i < items.len and items[i].from <= pos) items[i] else null;
    }
};

fn firstEndingAfter(items: []const Token, pos: u32) usize {
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].to <= pos) lo = mid + 1 else hi = mid;
    }
    return lo;
}

test "tokens > follow edits" {
    const t = std.testing;
    var layer: Layer = .{};
    defer layer.deinit(t.allocator);
    try layer.set(t.allocator, &.{ .{ .from = 0, .to = 3, .kind = .keyword }, .{ .from = 4, .to = 8, .kind = .string }, .{ .from = 8, .to = 9, .kind = .operator } });
    layer.map(&.{ .{ .from = 1, .to = 1, .insert = "xx" }, .{ .from = 8, .to = 9 } });
    try t.expectEqual(2, layer.list.items.len);
    try t.expectEqual(5, layer.list.items[0].to);
    try t.expectEqual(6, layer.list.items[1].from);
    try t.expectEqual(.string, layer.at(9).?.kind);
    try t.expectEqual(null, layer.at(5));
    try t.expectEqual(2, layer.in(0, 20).len);
}

test "tokens > a part is replaced" {
    const t = std.testing;
    var layer: Layer = .{};
    defer layer.deinit(t.allocator);
    try layer.set(t.allocator, &.{ .{ .from = 0, .to = 10, .kind = .comment }, .{ .from = 12, .to = 14, .kind = .string }, .{ .from = 15, .to = 20, .kind = .number } });
    try layer.replace(t.allocator, 5, 17, &.{.{ .from = 6, .to = 8, .kind = .keyword }});
    const want = [_][2]u32{ .{ 0, 5 }, .{ 6, 8 }, .{ 17, 20 } };
    try t.expectEqual(want.len, layer.list.items.len);
    for (want, layer.list.items) |w, k| try t.expectEqual(w, [2]u32{ k.from, k.to });
    try layer.replace(t.allocator, 1, 3, &.{});
    try t.expectEqual(4, layer.list.items.len);
    try t.expectEqual(3, layer.list.items[1].from);
}
