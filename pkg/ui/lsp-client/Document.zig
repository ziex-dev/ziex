/// An open document as the client has it, and the edits the server hasn't been told of.
const Document = @This();

const std = @import("std");
const lsp = @import("lsp");
const types = lsp.types;
const Encoding = lsp.offsets.Encoding;

gpa: std.mem.Allocator,
uri: []const u8,
language: []const u8,
version: i32 = 0,
text: std.ArrayList(u8) = .empty,
// Where lines start.
starts: std.ArrayList(u32) = .empty,
unsent: std.ArrayList(Unsent) = .empty,
// Whether the server was sent `didOpen`.
opened: bool = false,

// Bytes `[from, to)`; what `Edit`s and ranges are in.
pub const Span = struct { from: u32, to: u32 };

pub const Edit = struct { from: u32, to: u32, insert: []const u8 = "" };

pub const Unsent = struct { range: types.Range, text: []const u8 };

pub fn init(gpa: std.mem.Allocator, uri: []const u8, language: []const u8, text: []const u8) !Document {
    var self: Document = .{ .gpa = gpa, .uri = &.{}, .language = &.{} };
    errdefer self.deinit();
    self.uri = try gpa.dupe(u8, uri);
    self.language = try gpa.dupe(u8, language);
    try self.set(text);
    return self;
}

pub fn deinit(self: *Document) void {
    self.forget();
    self.unsent.deinit(self.gpa);
    self.text.deinit(self.gpa);
    self.starts.deinit(self.gpa);
    self.gpa.free(self.uri);
    self.gpa.free(self.language);
}

pub fn forget(self: *Document) void {
    for (self.unsent.items) |u| self.gpa.free(u.text);
    self.unsent.clearRetainingCapacity();
}

fn set(self: *Document, text: []const u8) !void {
    self.text.clearRetainingCapacity();
    try self.text.appendSlice(self.gpa, text);
    try self.index();
}

fn index(self: *Document) !void {
    self.starts.clearRetainingCapacity();
    try self.starts.append(self.gpa, 0);
    for (self.text.items, 1..) |c, i| if (c == '\n') try self.starts.append(self.gpa, @intCast(i));
}

// `edits` are sorted, don't overlap, and are all in the text as it is.
pub fn edit(self: *Document, edits: []const Edit, encoding: Encoding) !void {
    if (edits.len == 0) return;
    // Each is told in the text the ones before it left, so the last goes first.
    try self.unsent.ensureUnusedCapacity(self.gpa, edits.len);
    const told = self.unsent.items.len;
    errdefer while (self.unsent.items.len > told) self.gpa.free(self.unsent.pop().?.text);
    var grown: usize = 0;
    var i = edits.len;
    while (i > 0) {
        i -= 1;
        const e = edits[i];
        grown += e.insert.len;
        self.unsent.appendAssumeCapacity(.{ .range = self.range(.{ .from = e.from, .to = e.to }, encoding), .text = try self.gpa.dupe(u8, e.insert) });
    }
    try self.text.ensureUnusedCapacity(self.gpa, grown);
    i = edits.len;
    while (i > 0) {
        i -= 1;
        self.text.replaceRangeAssumeCapacity(edits[i].from, edits[i].to - edits[i].from, edits[i].insert);
    }
    try self.index();
}

pub fn lineOf(self: *const Document, pos: u32) u32 {
    var lo: usize = 0;
    var hi = self.starts.items.len;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (self.starts.items[mid] <= pos) lo = mid else hi = mid;
    }
    return @intCast(lo);
}

fn line(self: *const Document, n: u32) []const u8 {
    const from = self.starts.items[n];
    const to = if (n + 1 < self.starts.items.len) self.starts.items[n + 1] - 1 else self.text.items.len;
    return self.text.items[from..to];
}

pub fn position(self: *const Document, at: u32, encoding: Encoding) types.Position {
    const pos: u32 = @intCast(@min(at, self.text.items.len));
    const n = self.lineOf(pos);
    const before = self.text.items[self.starts.items[n]..pos];
    return .{ .line = n, .character = @intCast(lsp.offsets.countCodeUnits(before, encoding)) };
}

// Past a line's end is its end, and past the text's the text's, as the protocol has it.
pub fn offset(self: *const Document, p: types.Position, encoding: Encoding) u32 {
    if (p.line >= self.starts.items.len) return @intCast(self.text.items.len);
    const text = self.line(p.line);
    var n = lsp.offsets.getNCodeUnitByteCount(text, p.character, encoding);
    // Not inside a character.
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return self.starts.items[p.line] + @as(u32, @intCast(n));
}

pub fn range(self: *const Document, s: Span, encoding: Encoding) types.Range {
    return .{ .start = self.position(s.from, encoding), .end = self.position(s.to, encoding) };
}

pub fn span(self: *const Document, r: types.Range, encoding: Encoding) Span {
    const from = self.offset(r.start, encoding);
    return .{ .from = from, .to = @max(from, self.offset(r.end, encoding)) };
}

test "document > positions in every encoding" {
    const t = std.testing;
    var doc: Document = try .init(t.allocator, "file:///a", "zig", "aé🠁b\n\nxy");
    defer doc.deinit();
    const b: u32 = 1 + 2 + 4;
    try t.expectEqual(types.Position{ .line = 0, .character = 7 }, doc.position(b, .@"utf-8"));
    try t.expectEqual(types.Position{ .line = 0, .character = 4 }, doc.position(b, .@"utf-16"));
    try t.expectEqual(types.Position{ .line = 0, .character = 3 }, doc.position(b, .@"utf-32"));
    for ([_]Encoding{ .@"utf-8", .@"utf-16", .@"utf-32" }) |e| {
        for ([_]u32{ 0, 1, 3, 7, 8, 9, 10, 11, 12 }) |pos| try t.expectEqual(pos, doc.offset(doc.position(pos, e), e));
        try t.expectEqual(8, doc.offset(.{ .line = 0, .character = 99 }, e));
        try t.expectEqual(12, doc.offset(.{ .line = 9, .character = 0 }, e));
    }
    try t.expectEqual(1, doc.offset(.{ .line = 0, .character = 2 }, .@"utf-8"));
}
