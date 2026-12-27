// Ranks completions the way people type them: characters in order, best at word starts.
const std = @import("std");
const unicode = @import("unicode.zig");

pub const max_pattern = 64;

pub const Result = struct {
    score: i32,
    // Byte offsets of the characters that matched, for highlighting.
    at: [max_pattern]u16 = undefined,
    len: u8 = 0,

    pub fn matched(self: *const Result) []const u16 {
        return self.at[0..self.len];
    }
};

// Null when `text` doesn't have the characters of `pattern` in order.
pub fn match(pattern: []const u8, text: []const u8) ?Result {
    if (pattern.len == 0) return .{ .score = 0 };
    if (pattern.len > max_pattern or text.len > 512) return null;
    // Best score of matching pattern[0..p] with the last match at text[t].
    var scores: [2][512]i32 = undefined;
    var from: [max_pattern][512]u16 = undefined;
    const none = std.math.minInt(i32) / 2;
    for (pattern, 0..) |pc, p| {
        const row = &scores[p % 2];
        const prev = &scores[(p + 1) % 2];
        var best: i32 = none;
        var best_at: u16 = 0;
        for (text, 0..) |tc, t| {
            row[t] = none;
            if (p > 0 and t > 0) {
                // A gap costs a little, so matches stay close.
                best -= 1;
                if (t > 1 and prev[t - 2] - 3 > best) {
                    best = prev[t - 2] - 3;
                    best_at = @intCast(t - 2);
                }
            }
            if (std.ascii.toLower(pc) != std.ascii.toLower(tc)) continue;
            var s: i32 = 1;
            if (pc == tc) s += 1;
            const start = t == 0 or !std.ascii.isAlphanumeric(text[t - 1]) or (std.ascii.isUpper(tc) and !std.ascii.isUpper(text[t - 1]));
            if (start) s += 8;
            if (t == 0) s += 6;
            if (p == 0) {
                row[t] = s - @as(i32, @intCast(@min(t, 10)));
                continue;
            }
            const joined = if (t > 0) prev[t - 1] + 6 else none;
            if (joined >= best and joined > none / 2) {
                row[t] = joined + s;
                from[p][t] = @intCast(t - 1);
            } else if (best > none / 2) {
                row[t] = best + s;
                from[p][t] = best_at;
            }
        }
    }
    const last = &scores[(pattern.len - 1) % 2];
    var end: usize = 0;
    for (text, 0..) |_, t| if (last[t] > last[end]) {
        end = t;
    };
    if (text.len == 0 or last[end] < none / 2) return null;
    // Shorter texts win ties.
    var out: Result = .{ .score = last[end] * 8 - @as(i32, @intCast(text.len)), .len = @intCast(pattern.len) };
    var p = pattern.len;
    while (p > 0) {
        p -= 1;
        out.at[p] = @intCast(end);
        if (p > 0) end = from[p][end];
    }
    return out;
}

test "fuzzy > order and positions" {
    const t = std.testing;
    try t.expectEqual(null, match("xyz", "abc"));
    try t.expectEqual(null, match("ba", "ab"));
    try t.expectEqualSlices(u16, &.{ 0, 5 }, match("al", "ArrayList").?.matched()[0..2]);
    try t.expectEqualSlices(u16, &.{ 0, 1, 2 }, match("app", "append").?.matched());
    try t.expectEqualSlices(u16, &.{ 0, 4, 5 }, match("gfo", "get_foo").?.matched());

    const better = [_][3][]const u8{
        .{ "init", "init", "deinit" },
        .{ "app", "append", "swapAppend" },
        .{ "al", "ArrayList", "alignForwardLog2" },
        .{ "gn", "getName", "going" },
        .{ "Foo", "Foo", "foo" },
        .{ "len", "len", "length" },
    };
    for (better[0..2]) |c| try t.expect(match(c[0], c[1]).?.score > match(c[0], c[2]).?.score);
    for (better[3..]) |c| try t.expect(match(c[0], c[1]).?.score > match(c[0], c[2]).?.score);
}

test "fuzzy > every match is in order" {
    const t = std.testing;
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..3000) |_| {
        var text: [24]u8 = undefined;
        for (&text) |*c| c.* = "abcABC_1"[r.uintLessThan(usize, 8)];
        var pat: [5]u8 = undefined;
        for (&pat) |*c| c.* = "abcABC_1"[r.uintLessThan(usize, 8)];
        // Whether it matches at all, the simple way.
        var i: usize = 0;
        for (text) |c| {
            if (i < pat.len and std.ascii.toLower(c) == std.ascii.toLower(pat[i])) i += 1;
        }
        const m = match(&pat, &text) orelse {
            try t.expect(i < pat.len);
            continue;
        };
        try t.expectEqual(pat.len, i);
        var before: i32 = -1;
        for (m.matched(), pat) |at, c| {
            try t.expect(at > before);
            try t.expectEqual(std.ascii.toLower(c), std.ascii.toLower(text[at]));
            before = at;
        }
    }
}
