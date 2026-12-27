// Edits of a text, as sorted ranges of the text before them that don't overlap.
const std = @import("std");

pub const Change = struct {
    from: u32,
    to: u32,
    insert: []const u8 = "",
};

// Which side of text inserted right at a position it stays on.
pub const Side = enum { before, after };

// Where `pos` is once `changes` are made.
pub fn mapPos(changes: []const Change, pos: u32, side: Side) u32 {
    // Wraps while the text shrinks.
    var delta: u32 = 0;
    for (changes) |c| {
        if (pos < c.from) break;
        const added: u32 = @intCast(c.insert.len);
        if (pos <= c.to) {
            const end = if (c.from == c.to) side == .after else if (pos == c.from) false else if (pos == c.to) true else side == .after;
            return c.from +% delta + if (end) added else 0;
        }
        delta = delta +% added -% (c.to - c.from);
    }
    return pos +% delta;
}

// The changes that undo `changes`, given the text before them. Owns its texts.
pub fn invert(gpa: std.mem.Allocator, changes: []const Change, before: []const u8) ![]Change {
    const out = try gpa.alloc(Change, changes.len);
    errdefer gpa.free(out);
    var delta: u32 = 0;
    var done: usize = 0;
    errdefer for (out[0..done]) |c| gpa.free(c.insert);
    for (changes, out) |c, *o| {
        const added: u32 = @intCast(c.insert.len);
        const from = c.from +% delta;
        o.* = .{ .from = from, .to = from + added, .insert = try gpa.dupe(u8, before[c.from..c.to]) };
        done += 1;
        delta = delta +% added -% (c.to - c.from);
    }
    return out;
}

pub fn free(gpa: std.mem.Allocator, changes: []const Change) void {
    for (changes) |c| gpa.free(c.insert);
    gpa.free(changes);
}

test "change > positions" {
    const t = std.testing;
    const changes = [_]Change{ .{ .from = 2, .to = 4, .insert = "abc" }, .{ .from = 6, .to = 6, .insert = "x" }, .{ .from = 8, .to = 10 } };
    try t.expectEqual(1, mapPos(&changes, 1, .after));
    try t.expectEqual(2, mapPos(&changes, 2, .after));
    try t.expectEqual(5, mapPos(&changes, 3, .after));
    try t.expectEqual(2, mapPos(&changes, 3, .before));
    try t.expectEqual(5, mapPos(&changes, 4, .before));
    try t.expectEqual(7, mapPos(&changes, 6, .before));
    try t.expectEqual(8, mapPos(&changes, 6, .after));
    try t.expectEqual(10, mapPos(&changes, 9, .after));
    try t.expectEqual(10, mapPos(&changes, 10, .after));
    try t.expectEqual(12, mapPos(&changes, 12, .after));
}
