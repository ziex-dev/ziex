/// The rows a text is shown in: long lines wrap into several, folded lines have none.
/// Every row has the same height, so a row number is a position on screen.
const Display = @This();

const std = @import("std");
const Text = @import("Text.zig");
const unicode = @import("unicode.zig");

// Lines after the one `from` is on, up to the one `to` is on, are hidden.
pub const Fold = struct { from: u32, to: u32 };

pub const Row = struct {
    line: u32,
    from: u32,
    to: u32,
    // Whether it starts and ends its line.
    first: bool,
    last: bool,
};

gpa: std.mem.Allocator,
tab: u32 = 4,
// Columns before a line wraps.
wrap: ?u32 = null,
// Each line's first row, then how many rows there are. Empty while every line is one row.
rows: std.ArrayList(u32) = .empty,

pub fn deinit(self: *Display) void {
    self.rows.deinit(self.gpa);
}

pub fn rebuild(self: *Display, text: *const Text, folds: []const Fold) !void {
    self.rows.clearRetainingCapacity();
    if (self.wrap == null and folds.len == 0) return;
    const n = text.lineCount();
    try self.rows.ensureTotalCapacity(self.gpa, n + 1);
    var total: u32 = 0;
    var fold: usize = 0;
    var hidden_until: u32 = 0;
    for (0..n) |i| {
        const line: u32 = @intCast(i);
        self.rows.appendAssumeCapacity(total);
        const hidden = line > 0 and line <= hidden_until;
        if (!hidden) total += self.rowsOf(text.lineSlice(line));
        while (fold < folds.len and folds[fold].from <= text.lineEnd(line)) : (fold += 1) {
            hidden_until = @max(hidden_until, text.lineAt(folds[fold].to));
        }
    }
    self.rows.appendAssumeCapacity(total);
}

fn rowsOf(self: *const Display, line: []const u8) u32 {
    // No character is wider than its bytes, tabs aside.
    if (self.wrap == null or (line.len <= self.wrap.? and std.mem.findScalar(u8, line, '\t') == null)) return 1;
    var n: u32 = 1;
    var at: usize = 0;
    while (self.breakAfter(line, at)) |next| : (n += 1) at = next;
    return n;
}

// Where the row that starts at `from` ends, if the line goes on after it. Prefers to break after spaces.
fn breakAfter(self: *const Display, line: []const u8, from: usize) ?usize {
    const max = self.wrap orelse return null;
    var col: u32 = 0;
    var pos = from;
    var space: ?usize = null;
    while (pos < line.len) {
        const next = unicode.nextGrapheme(line, pos);
        const cp = unicode.decode(line, pos).cp;
        const is_space = cp == ' ' or cp == '\t';
        const w: u32 = if (cp == '\t') self.tab - col % self.tab else unicode.width(cp);
        // Spaces may hang past the edge, as browsers let them.
        if (col + w > max and pos > from and !is_space) return space orelse pos;
        col += w;
        pos = next;
        if (is_space) space = pos;
    }
    return null;
}

pub fn count(self: *const Display, text: *const Text) u32 {
    return if (self.rows.items.len == 0) text.lineCount() else self.rows.items[self.rows.items.len - 1];
}

pub fn isHidden(self: *const Display, line: u32) bool {
    return self.rows.items.len > 0 and self.rows.items[line] == self.rows.items[line + 1];
}

pub fn row(self: *const Display, text: *const Text, index: u32) Row {
    if (self.rows.items.len == 0) {
        return .{ .line = index, .from = text.lineStart(index), .to = text.lineEnd(index), .first = true, .last = true };
    }
    // The last line whose first row is at or before it; hidden lines share their number with the next one.
    var lo: usize = 0;
    var hi = self.rows.items.len - 1;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (self.rows.items[mid] <= index) lo = mid else hi = mid;
    }
    const line: u32 = @intCast(lo);
    const start = text.lineStart(line);
    const bytes = text.lineSlice(line);
    var skip = index - self.rows.items[lo];
    var from: usize = 0;
    while (skip > 0) : (skip -= 1) from = self.breakAfter(bytes, from) orelse break;
    const end = self.breakAfter(bytes, from);
    return .{ .line = line, .from = start + @as(u32, @intCast(from)), .to = start + @as(u32, @intCast(end orelse bytes.len)), .first = from == 0, .last = end == null };
}

// The row a position is on; where a line wraps, the one it starts. Hidden positions are on their fold's row.
pub fn rowOf(self: *const Display, text: *const Text, pos: u32) u32 {
    const line = text.lineAt(pos);
    if (self.rows.items.len == 0) return line;
    if (self.isHidden(line)) return self.rows.items[line] -| 1;
    const bytes = text.lineSlice(line);
    const target = pos - text.lineStart(line);
    var n = self.rows.items[line];
    var from: usize = 0;
    while (self.breakAfter(bytes, from)) |next| : (n += 1) {
        if (next > target) break;
        from = next;
    }
    return n;
}

pub fn firstRow(self: *const Display, line: u32) u32 {
    return if (self.rows.items.len == 0) line else self.rows.items[line];
}

// The column after `bytes`, which start a row.
pub fn columns(self: *const Display, bytes: []const u8) u32 {
    var col: u32 = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] >= 0x80) {
            const next = unicode.nextGrapheme(bytes, i);
            col += unicode.width(unicode.decode(bytes, i).cp);
            i = next;
            continue;
        }
        col += if (bytes[i] == '\t') self.tab - col % self.tab else 1;
        i += 1;
    }
    return col;
}

// The position on a row whose column is `col`, or the nearest before it.
pub fn posAtColumn(self: *const Display, text: *const Text, r: Row, col: u32) u32 {
    const bytes = text.slice(r.from, r.to);
    var at: usize = 0;
    var c: u32 = 0;
    while (at < bytes.len) {
        const next = unicode.nextGrapheme(bytes, at);
        const cp = unicode.decode(bytes, at).cp;
        const w = if (cp == '\t') self.tab - c % self.tab else unicode.width(cp);
        if (c + w > col) break;
        c += w;
        // The end of a wrapped row is the next one's start.
        if (next == bytes.len and !r.last) break;
        at = next;
    }
    return r.from + @as(u32, @intCast(at));
}

test "display > folds hide lines" {
    const t = std.testing;
    var text: Text = try .init(t.allocator, "a {\n  b\n  c\n}\nd");
    defer text.deinit();
    var d: Display = .{ .gpa = t.allocator };
    defer d.deinit();
    try d.rebuild(&text, &.{});
    try t.expectEqual(5, d.count(&text));
    try d.rebuild(&text, &.{.{ .from = 3, .to = 11 }});
    try t.expectEqual(3, d.count(&text));
    try t.expectEqual(3, d.row(&text, 1).line);
    try t.expectEqual(0, d.rowOf(&text, 6));
    try t.expectEqual(1, d.rowOf(&text, 12));
    try t.expect(d.isHidden(2) and !d.isHidden(3));
}

test "display > lines wrap after spaces" {
    const t = std.testing;
    var text: Text = try .init(t.allocator, "hello big world\nabcdefghijkl\n\nx");
    defer text.deinit();
    var d: Display = .{ .gpa = t.allocator, .wrap = 8 };
    defer d.deinit();
    try d.rebuild(&text, &.{});
    try t.expectEqual(7, d.count(&text));
    const want = [_][]const u8{ "hello ", "big ", "world", "abcdefgh", "ijkl", "", "x" };
    for (want, 0..) |w, i| {
        const r = d.row(&text, @intCast(i));
        try t.expectEqualStrings(w, text.slice(r.from, r.to));
        try t.expectEqual(i, d.rowOf(&text, r.from));
    }
    try t.expectEqual(5, d.posAtColumn(&text, d.row(&text, 0), 20));
    try t.expectEqual(15, d.posAtColumn(&text, d.row(&text, 2), 20));
}

test "display > columns of tabs and wide characters" {
    const t = std.testing;
    const d: Display = .{ .gpa = t.allocator };
    try t.expectEqual(4, d.columns("\t"));
    try t.expectEqual(5, d.columns("ab\tc"));
    try t.expectEqual(4, d.columns("中文"));
    try t.expectEqual(2, d.columns("👩‍👩‍👧"));
}
