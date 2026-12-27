/// One or more cursors and selected ranges, sorted and never overlapping.
const Selection = @This();

const std = @import("std");

pub const Range = struct {
    // Where it was started and where the cursor is.
    anchor: u32,
    head: u32,
    // The column up and down aim for, kept across shorter lines.
    goal: ?u32 = null,

    pub fn at(pos: u32) Range {
        return .{ .anchor = pos, .head = pos };
    }

    pub fn from(self: Range) u32 {
        return @min(self.anchor, self.head);
    }

    pub fn to(self: Range) u32 {
        return @max(self.anchor, self.head);
    }

    pub fn empty(self: Range) bool {
        return self.anchor == self.head;
    }

    pub fn eql(a: Range, b: Range) bool {
        return a.anchor == b.anchor and a.head == b.head;
    }
};

// Never empty.
ranges: std.ArrayList(Range) = .empty,
// The one scrolled to, and that stays when the others are dropped.
main: u32 = 0,

pub fn init(gpa: std.mem.Allocator, ranges: []const Range, main: u32) !Selection {
    var self: Selection = .{};
    try self.set(gpa, ranges, main);
    return self;
}

pub fn deinit(self: *Selection, gpa: std.mem.Allocator) void {
    self.ranges.deinit(gpa);
}

pub fn primary(self: *const Selection) Range {
    return self.ranges.items[self.main];
}

pub fn eql(a: *const Selection, b: []const Range) bool {
    if (a.ranges.items.len != b.len) return false;
    for (a.ranges.items, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

// `ranges` may be the current ones; they are sorted and merged where they overlap.
pub fn set(self: *Selection, gpa: std.mem.Allocator, ranges: []const Range, main: u32) !void {
    std.debug.assert(ranges.len > 0);
    if (ranges.ptr != self.ranges.items.ptr) {
        try self.ranges.ensureTotalCapacity(gpa, ranges.len);
        self.ranges.clearRetainingCapacity();
        self.ranges.appendSliceAssumeCapacity(ranges);
    }
    const chosen = self.ranges.items[@min(main, ranges.len - 1)];
    std.sort.pdq(Range, self.ranges.items, {}, lessThan);
    const items = self.ranges.items;
    var n: usize = 0;
    self.main = 0;
    for (items, 0..) |r, i| {
        const is_main = r.eql(chosen);
        if (i > 0) {
            const last = &items[n - 1];
            const overlaps = r.from() < last.to() or (r.from() == last.to() and (r.empty() or last.empty()));
            if (overlaps) {
                const f = last.from();
                const end = @max(last.to(), r.to());
                // Keeps the direction of the one that has a length.
                const backward = if (last.empty()) r.head < r.anchor else last.head < last.anchor;
                last.* = if (backward) .{ .anchor = end, .head = f } else .{ .anchor = f, .head = end };
                if (is_main) self.main = @intCast(n - 1);
                continue;
            }
        }
        items[n] = r;
        if (is_main) self.main = @intCast(n);
        n += 1;
    }
    self.ranges.shrinkRetainingCapacity(n);
}

fn lessThan(_: void, a: Range, b: Range) bool {
    return if (a.from() == b.from()) a.to() < b.to() else a.from() < b.from();
}

test "selection > overlapping ranges merge" {
    const t = std.testing;
    var s: Selection = try .init(t.allocator, &.{ .{ .anchor = 10, .head = 5 }, .{ .anchor = 1, .head = 3 }, .at(7), .{ .anchor = 3, .head = 5 }, .at(20) }, 2);
    defer s.deinit(t.allocator);
    try t.expect(s.eql(&.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 3, .head = 5 }, .{ .anchor = 10, .head = 5 }, .at(20) }));
    try t.expectEqual(2, s.main);
    try s.set(t.allocator, &.{ .at(4), .at(4) }, 1);
    try t.expectEqual(1, s.ranges.items.len);
}
