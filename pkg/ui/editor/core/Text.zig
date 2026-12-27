/// A document: valid UTF-8 with `\n` line ends, and where its lines start.
const Text = @This();

const std = @import("std");
const unicode = @import("unicode.zig");

gpa: std.mem.Allocator,
bytes: std.ArrayList(u8) = .empty,
starts: std.ArrayList(u32) = .empty,

pub const Eol = enum { lf, crlf };

// A line and a byte column, both from 0; what tree-sitter calls a point.
pub const Point = struct { line: u32 = 0, col: u32 = 0 };

pub fn init(gpa: std.mem.Allocator, src: []const u8) !Text {
    var self: Text = .{ .gpa = gpa };
    errdefer self.deinit();
    try self.starts.append(gpa, 0);
    const clean = try normalize(gpa, src);
    defer gpa.free(clean);
    try self.replace(0, 0, clean);
    return self;
}

pub fn deinit(self: *Text) void {
    self.bytes.deinit(self.gpa);
    self.starts.deinit(self.gpa);
}

// Line ends become `\n` and bytes that aren't UTF-8 U+FFFD. Every inserted text goes through this.
pub fn normalize(gpa: std.mem.Allocator, src: []const u8) ![]u8 {
    if (std.mem.findScalar(u8, src, '\r') == null and std.unicode.utf8ValidateSlice(src)) return gpa.dupe(u8, src);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '\r') {
            try out.append(gpa, '\n');
            i += if (i + 1 < src.len and src[i + 1] == '\n') 2 else 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(src[i]) catch 0;
        if (n > 0 and i + n <= src.len and std.unicode.utf8ValidateSlice(src[i..][0..n])) {
            try out.appendSlice(gpa, src[i..][0..n]);
            i += n;
        } else {
            try out.appendSlice(gpa, "\u{fffd}");
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

pub fn eolOf(src: []const u8) Eol {
    const at = std.mem.findScalar(u8, src, '\n') orelse return .lf;
    return if (at > 0 and src[at - 1] == '\r') .crlf else .lf;
}

pub fn len(self: *const Text) u32 {
    return @intCast(self.bytes.items.len);
}

pub fn all(self: *const Text) []const u8 {
    return self.bytes.items;
}

pub fn slice(self: *const Text, from: u32, to: u32) []const u8 {
    return self.bytes.items[from..to];
}

pub fn lineCount(self: *const Text) u32 {
    return @intCast(self.starts.items.len);
}

pub fn lineAt(self: *const Text, pos: u32) u32 {
    var lo: usize = 0;
    var hi = self.starts.items.len;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (self.starts.items[mid] <= pos) lo = mid else hi = mid;
    }
    return @intCast(lo);
}

pub fn lineStart(self: *const Text, line: u32) u32 {
    return self.starts.items[line];
}

// Before its `\n`.
pub fn lineEnd(self: *const Text, line: u32) u32 {
    return if (line + 1 < self.starts.items.len) self.starts.items[line + 1] - 1 else self.len();
}

pub fn lineSlice(self: *const Text, line: u32) []const u8 {
    return self.slice(self.lineStart(line), self.lineEnd(line));
}

pub fn point(self: *const Text, pos: u32) Point {
    const line = self.lineAt(pos);
    return .{ .line = line, .col = pos - self.lineStart(line) };
}

// The nearest position to a point that may be outside the text or inside a character.
pub fn posAt(self: *const Text, p: Point) u32 {
    if (p.line >= self.lineCount()) return self.len();
    const from = self.lineStart(p.line);
    return self.boundary(from + @min(p.col, self.lineEnd(p.line) - from));
}

// `pos`, moved back to a character's start.
pub fn boundary(self: *const Text, pos: u32) u32 {
    var p = @min(pos, self.len());
    while (p > 0 and p < self.len() and self.bytes.items[p] & 0xc0 == 0x80) p -= 1;
    return p;
}

// `insert` must be normalized.
pub fn replace(self: *Text, from: u32, to: u32, insert: []const u8) !void {
    const added = std.mem.countScalar(u8, insert, '\n');
    const first = self.lineAt(from) + 1;
    const last = self.lineAt(to) + 1;
    try self.bytes.ensureUnusedCapacity(self.gpa, insert.len);
    try self.starts.ensureUnusedCapacity(self.gpa, added);

    self.bytes.replaceRangeAssumeCapacity(from, to - from, insert);
    // Wraps when the text shrinks.
    const shift = @as(u32, @intCast(insert.len)) -% (to - from);
    for (self.starts.items[last..]) |*s| s.* +%= shift;
    const old = last - first;
    if (added > old) {
        _ = self.starts.addManyAtAssumeCapacity(last, added - old);
    } else if (added < old) {
        self.starts.replaceRangeAssumeCapacity(first, old - added, &.{});
    }
    var at: usize = 0;
    for (self.starts.items[first..][0..added]) |*s| {
        at = std.mem.findScalarPos(u8, insert, at, '\n').? + 1;
        s.* = from + @as(u32, @intCast(at));
    }
}

// Leading spaces and tabs of a line.
pub fn indentOf(self: *const Text, line: u32) []const u8 {
    const s = self.lineSlice(line);
    return s[0 .. std.mem.findNone(u8, s, " \t") orelse s.len];
}

pub fn isBlank(self: *const Text, line: u32) bool {
    return self.indentOf(line).len == self.lineSlice(line).len;
}

pub fn writeEol(self: *const Text, gpa: std.mem.Allocator, eol: Eol) ![]u8 {
    return switch (eol) {
        .lf => gpa.dupe(u8, self.all()),
        .crlf => std.mem.replaceOwned(u8, gpa, self.all(), "\n", "\r\n"),
    };
}

test "text > lines follow edits" {
    const t = std.testing;
    var text: Text = try .init(t.allocator, "one\r\ntwo\rthree");
    defer text.deinit();
    try t.expectEqualStrings("one\ntwo\nthree", text.all());
    try t.expectEqual(3, text.lineCount());
    try text.replace(2, 5, "X\nY\nZ");
    try t.expectEqualStrings("onX\nY\nZwo\nthree", text.all());
    try t.expectEqualSlices(u32, &.{ 0, 4, 6, 10 }, text.starts.items);
    try text.replace(0, text.len(), "");
    try t.expectEqualSlices(u32, &.{0}, text.starts.items);
    try t.expectEqual(0, text.lineEnd(0));
}

test "text > random edits match a rebuilt index" {
    const t = std.testing;
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var text: Text = try .init(t.allocator, "a\nbc\n\nd");
    defer text.deinit();
    const pieces = [_][]const u8{ "", "\n", "x", "ab\ncd", "\n\n\n", "long line of text", "é\n" };
    for (0..2000) |_| {
        const a = text.boundary(r.uintAtMost(u32, text.len()));
        const b = text.boundary(@min(text.len(), a + r.uintAtMost(u32, 9)));
        try text.replace(@min(a, b), @max(a, b), pieces[r.uintLessThan(usize, pieces.len)]);
        var starts: std.ArrayList(u32) = .empty;
        defer starts.deinit(t.allocator);
        try starts.append(t.allocator, 0);
        for (text.all(), 1..) |c, i| if (c == '\n') try starts.append(t.allocator, @intCast(i));
        try t.expectEqualSlices(u32, starts.items, text.starts.items);
        if (text.len() > 400) try text.replace(0, text.boundary(300), "");
    }
}

test "text > invalid bytes and points" {
    const t = std.testing;
    var text: Text = try .init(t.allocator, "a\xffb\né");
    defer text.deinit();
    try t.expectEqualStrings("a\u{fffd}b\né", text.all());
    try t.expectEqual(text.len(), text.posAt(.{ .line = 9 }));
    try t.expectEqual(text.lineStart(1), text.posAt(.{ .line = 1, .col = 1 }));
    try t.expectEqual(.crlf, eolOf("a\r\nb"));
}
