// Code points, grapheme clusters, widths and word classes in UTF-8 text.
const std = @import("std");
const tables = @import("unicode_tables.zig");

pub const Class = enum { space, word, punctuation };

pub const Decoded = struct { cp: u21, len: u3 };

// Text is kept valid, so a bad byte here only means a position inside a character.
pub fn decode(bytes: []const u8, at: usize) Decoded {
    const b = bytes[at];
    if (b < 0x80) return .{ .cp = b, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(b) catch return .{ .cp = 0xfffd, .len = 1 };
    if (at + len > bytes.len) return .{ .cp = 0xfffd, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[at..][0..len]) catch return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = cp, .len = len };
}

pub fn decodeBefore(bytes: []const u8, at: usize) Decoded {
    var from = at - 1;
    while (from > 0 and at - from < 4 and bytes[from] & 0xc0 == 0x80) from -= 1;
    return decode(bytes, from);
}

pub fn isExtend(cp: u21) bool {
    return cp >= 0x300 and in(&tables.extend, cp);
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

fn isPictographic(cp: u21) bool {
    return switch (cp) {
        0xa9, 0xae, 0x203c, 0x2049, 0x2122, 0x2139, 0x2190...0x21ff, 0x2300...0x23ff, 0x2460...0x24ff, 0x25a0...0x27bf, 0x2900...0x297f, 0x2b00...0x2bff, 0x3030, 0x303d, 0x3297, 0x3299, 0x1f000...0x1f1e5, 0x1f200...0x1f3fa, 0x1f400...0x1faff => true,
        else => false,
    };
}

const Hangul = enum { none, l, v, t, lv, lvt };

fn hangul(cp: u21) Hangul {
    return switch (cp) {
        0x1100...0x115f, 0xa960...0xa97c => .l,
        0x1160...0x11a7, 0xd7b0...0xd7c6 => .v,
        0x11a8...0x11ff, 0xd7cb...0xd7fb => .t,
        0xac00...0xd7a3 => if ((cp - 0xac00) % 28 == 0) .lv else .lvt,
        else => .none,
    };
}

// The end of the user-perceived character at `at`.
pub fn nextGrapheme(bytes: []const u8, at: usize) usize {
    if (at >= bytes.len) return bytes.len;
    const first = decode(bytes, at);
    var pos = at + first.len;
    if (first.cp < 0x20) return pos;
    var prev = first.cp;
    var regional: usize = @intFromBool(isRegional(first.cp));
    var pictographic = isPictographic(first.cp);
    while (pos < bytes.len) {
        const next = decode(bytes, pos);
        const joins = blk: {
            if (next.cp < 0x300) break :blk next.cp >= 0x80 and prev == 0x200d and isPictographic(next.cp) and pictographic;
            if (next.cp == 0x200d or isExtend(next.cp)) break :blk true;
            if (prev == 0x200d and pictographic and isPictographic(next.cp)) break :blk true;
            if (isRegional(next.cp) and regional % 2 == 1) break :blk true;
            break :blk switch (hangul(prev)) {
                .none => false,
                .l => switch (hangul(next.cp)) {
                    .l, .v, .lv, .lvt => true,
                    else => false,
                },
                .lv, .v => switch (hangul(next.cp)) {
                    .v, .t => true,
                    else => false,
                },
                .lvt, .t => hangul(next.cp) == .t,
            };
        };
        if (!joins) break;
        if (isRegional(next.cp)) regional += 1;
        if (isPictographic(next.cp)) pictographic = true;
        prev = next.cp;
        pos += next.len;
    }
    return pos;
}

// The start of the user-perceived character before `at`.
pub fn prevGrapheme(bytes: []const u8, at: usize) usize {
    if (at == 0) return 0;
    if (at == 1 or (bytes[at - 1] < 0x80 and bytes[at - 2] < 0x80)) return at - 1;
    // Clusters are found forwards, so start from an ASCII character before it.
    var from = at;
    var steps: usize = 0;
    while (from > 0 and steps < 64) : (steps += 1) {
        const d = decodeBefore(bytes, from);
        from -= d.len;
        if (d.cp < 0x80 and steps > 0) break;
    }
    while (true) {
        const next = nextGrapheme(bytes, from);
        if (next >= at) return from;
        from = next;
    }
}

pub fn width(cp: u21) u2 {
    if (cp < 0x300) return 1;
    if (cp == 0x200d or cp == 0x200b or cp == 0xfe0f or isExtend(cp)) return 0;
    return if (cp >= 0x1100 and in(&tables.wide, cp)) 2 else 1;
}

pub fn class(cp: u21) Class {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => .space,
        'a'...'z', 'A'...'Z', '0'...'9', '_' => .word,
        else => if (cp >= 0x80 and (in(&tables.word, cp) or isExtend(cp) or cp == 0x200d)) .word else .punctuation,
    };
}

fn in(ranges: []const [2]u21, cp: u21) bool {
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid][0]) hi = mid else if (cp > ranges[mid][1]) lo = mid + 1 else return true;
    }
    return false;
}

pub fn utf16Len(bytes: []const u8) usize {
    var n: usize = 0;
    // A character starts at every byte that isn't a continuation; 4-byte ones take two units.
    for (bytes) |b| n += @as(usize, @intFromBool(b & 0xc0 != 0x80)) + @intFromBool(b >= 0xf0);
    return n;
}

// The byte offset `units` UTF-16 code units into `bytes`, or its end.
pub fn fromUtf16(bytes: []const u8, units: usize) usize {
    var pos: usize = 0;
    var n: usize = 0;
    while (pos < bytes.len) {
        const d = decode(bytes, pos);
        n += if (d.cp >= 0x10000) 2 else 1;
        if (n > units) break;
        pos += d.len;
    }
    return pos;
}

// ASCII and Latin-1/Greek/Cyrillic case folding, enough for case-insensitive search.
pub fn lower(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z', 0x391...0x3a1, 0x3a3...0x3ab, 0x410...0x42f, 0xc0...0xd6, 0xd8...0xde => cp + 32,
        0x400...0x40f => cp + 80,
        0x100...0x12f, 0x132...0x137, 0x14a...0x177, 0x460...0x481, 0x48a...0x4bf, 0x4d0...0x52f, 0x1e00...0x1e95, 0x1ea0...0x1eff => cp | 1,
        0x139...0x148, 0x179...0x17e => if (cp & 1 == 1) cp + 1 else cp,
        0x178 => 0xff,
        else => cp,
    };
}

pub fn upper(cp: u21) u21 {
    return switch (cp) {
        'a'...'z', 0x3b1...0x3c1, 0x3c3...0x3cb, 0x430...0x44f, 0xe0...0xf6, 0xf8...0xfe => cp - 32,
        0x450...0x45f => cp - 80,
        0x100...0x12f, 0x132...0x137, 0x14a...0x177, 0x460...0x481, 0x48a...0x4bf, 0x4d0...0x52f, 0x1e00...0x1e95, 0x1ea0...0x1eff => cp & ~@as(u21, 1),
        0x139...0x148, 0x179...0x17e => if (cp & 1 == 0) cp - 1 else cp,
        0xff => 0x178,
        else => cp,
    };
}

test "unicode > graphemes" {
    const t = std.testing;
    const cases = [_][]const u8{ "a", "é", "e\u{301}", "👩‍👩‍👧", "🇧🇩", "👍🏽", "한", "\u{1112}\u{1161}\u{11ab}", "नि", "❤️" };
    for (cases) |c| {
        try t.expectEqual(c.len, nextGrapheme(c, 0));
        var buf: [64]u8 = undefined;
        const s = try std.mem.print(&buf, "x{s}y", .{c});
        try t.expectEqual(1 + c.len, nextGrapheme(s, 1));
        try t.expectEqual(1, prevGrapheme(s, 1 + c.len));
    }
    try t.expectEqual(8, nextGrapheme("🇧🇩🇧🇩", 0));
    try t.expectEqual(8, prevGrapheme("🇧🇩🇧🇩", 16));
    try t.expectEqual(1, nextGrapheme("\t\u{301}", 0));
}

test "unicode > utf16" {
    const t = std.testing;
    try t.expectEqual(5, utf16Len("aé😀b"));
    try t.expectEqual(3, fromUtf16("aé😀b", 2));
    try t.expectEqual(3, fromUtf16("aé😀b", 3));
    try t.expectEqual(7, fromUtf16("aé😀b", 4));
    try t.expectEqual(8, fromUtf16("aé😀b", 99));
}

test "unicode > classes and widths" {
    const t = std.testing;
    try t.expectEqual(.word, class('é'));
    try t.expectEqual(.word, class('中'));
    try t.expectEqual(.word, class('ব'));
    try t.expectEqual(.punctuation, class('。'));
    try t.expectEqual(.space, class(0xa0));
    try t.expectEqual(2, width('中'));
    try t.expectEqual(2, width(0x1f600));
    try t.expectEqual(0, width(0x301));
    try t.expectEqual('é', lower('É'));
    try t.expectEqual('Я', upper('я'));
}
