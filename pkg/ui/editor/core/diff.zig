// The changed lines between two texts, as few and small as is quick to find.
const std = @import("std");
const Change = @import("change.zig").Change;

const max_edits = 400;

// Myers' algorithm by line; texts too different become one change.
pub fn lines(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]const Change {
    const a = try split(arena, old);
    const b = try split(arena, new);
    var start: usize = 0;
    while (start < a.len and start < b.len and std.mem.eql(u8, a[start], b[start])) start += 1;
    var tail: usize = 0;
    while (tail < a.len - start and tail < b.len - start and std.mem.eql(u8, a[a.len - 1 - tail], b[b.len - 1 - tail])) tail += 1;
    const x = a[start .. a.len - tail];
    const y = b[start .. b.len - tail];

    var out: std.ArrayList(Change) = .empty;
    const base = offset(old, a, start);
    const from_new = offset(new, b, start);
    const keep = try common(arena, x, y) orelse &[_][2]u32{};
    var i: usize = 0;
    var j: usize = 0;
    var at = base;
    var at_new = from_new;
    for (0..keep.len + 1) |k| {
        const next: [2]usize = if (k < keep.len) .{ keep[k][0], keep[k][1] } else .{ x.len, y.len };
        const from = at;
        const text_from = at_new;
        while (i < next[0]) : (i += 1) at += x[i].len;
        while (j < next[1]) : (j += 1) at_new += y[j].len;
        if (at > from or at_new > text_from) try out.append(arena, trim(old, @intCast(from), @intCast(at), new[text_from..at_new]));
        if (k < keep.len) {
            at += x[i].len;
            at_new += y[j].len;
            i += 1;
            j += 1;
        }
    }
    return out.items;
}

// A change without the text both sides start and end with.
fn trim(old: []const u8, from: u32, to: u32, insert: []const u8) Change {
    const was = old[from..to];
    var a: usize = 0;
    while (a < was.len and a < insert.len and was[a] == insert[a]) a += 1;
    while (a > 0 and ((a < was.len and was[a] & 0xc0 == 0x80) or (a < insert.len and insert[a] & 0xc0 == 0x80))) a -= 1;
    var b: usize = 0;
    while (b < was.len - a and b < insert.len - a and was[was.len - 1 - b] == insert[insert.len - 1 - b]) b += 1;
    while (b > 0 and was[was.len - b] & 0xc0 == 0x80) b -= 1;
    return .{ .from = from + @as(u32, @intCast(a)), .to = to - @as(u32, @intCast(b)), .insert = insert[a .. insert.len - b] };
}

// Lines with their `\n`.
fn split(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, text, from, '\n')) |at| {
        try out.append(arena, text[from .. at + 1]);
        from = at + 1;
    }
    if (from < text.len) try out.append(arena, text[from..]);
    return out.items;
}

fn offset(text: []const u8, parts: []const []const u8, n: usize) usize {
    return if (n < parts.len) parts[n].ptr - text.ptr else text.len;
}

// Pairs of equal lines in both, or null past `max_edits`.
fn common(arena: std.mem.Allocator, a: []const []const u8, b: []const []const u8) !?[]const [2]u32 {
    const n: isize = @intCast(a.len);
    const m: isize = @intCast(b.len);
    if (n == 0 or m == 0) return null;
    const max: isize = @min(n + m, max_edits);
    const width: usize = @intCast(2 * max + 3);
    const v = try arena.alloc(isize, width);
    @memset(v, 0);
    var trace: std.ArrayList([]const isize) = .empty;
    const mid = max + 1;
    var d: isize = 0;
    const found = search: while (d <= max) : (d += 1) {
        try trace.append(arena, try arena.dupe(isize, v));
        var k = -d;
        while (k <= d) : (k += 2) {
            const down = k == -d or (k != d and v[@intCast(mid + k - 1)] < v[@intCast(mid + k + 1)]);
            var x = if (down) v[@intCast(mid + k + 1)] else v[@intCast(mid + k - 1)] + 1;
            var y = x - k;
            while (x < n and y < m and std.mem.eql(u8, a[@intCast(x)], b[@intCast(y)])) {
                x += 1;
                y += 1;
            }
            v[@intCast(mid + k)] = x;
            if (x >= n and y >= m) break :search true;
        }
    } else false;
    if (!found) return null;

    var pairs: std.ArrayList([2]u32) = .empty;
    var x = n;
    var y = m;
    while (d >= 0) : (d -= 1) {
        const w = trace.items[@intCast(d)];
        const k = x - y;
        const down = k == -d or (k != d and w[@intCast(mid + k - 1)] < w[@intCast(mid + k + 1)]);
        const pk = if (down) k + 1 else k - 1;
        const px = w[@intCast(mid + pk)];
        const py = px - pk;
        while (x > px and y > py and x > 0 and y > 0) {
            // Down moves and right moves end where the diagonal starts.
            const sx = if (down) px else px + 1;
            if (d > 0 and x <= sx) break;
            x -= 1;
            y -= 1;
            try pairs.append(arena, .{ @intCast(x), @intCast(y) });
        }
        if (d == 0) {
            while (x > 0 and y > 0) {
                x -= 1;
                y -= 1;
                try pairs.append(arena, .{ @intCast(x), @intCast(y) });
            }
            break;
        }
        x = px;
        y = py;
    }
    std.mem.reverse([2]u32, pairs.items);
    return pairs.items;
}

test "diff > rebuilds the new text" {
    const t = std.testing;
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    for (0..1500) |_| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const al = arena.allocator();
        var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
        for (&texts) |*x| for (0..r.uintLessThan(usize, 14)) |_| {
            try x.appendSlice(al, ([_][]const u8{ "a\n", "b\n", "ccc\n", "\n", "dé\n", "dè", "e" })[r.uintLessThan(usize, 7)]);
        };
        const old = texts[0].items;
        const new = texts[1].items;
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        for (try lines(al, old, new)) |c| {
            try t.expect(c.from >= at);
            try out.appendSlice(al, old[at..c.from]);
            try out.appendSlice(al, c.insert);
            at = c.to;
            try t.expect(std.unicode.utf8ValidateSlice(c.insert));
        }
        try out.appendSlice(al, old[at..]);
        try t.expectEqualStrings(new, out.items);
    }
}

test "diff > leaves equal lines alone" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const c = try lines(arena.allocator(), "a\nb\nc\nd\ne\n", "a\nB\nc\nd\nx\ne\n");
    try t.expectEqual(2, c.len);
    try t.expectEqualDeep(Change{ .from = 2, .to = 3, .insert = "B" }, c[0]);
    try t.expectEqualDeep(Change{ .from = 8, .to = 8, .insert = "x\n" }, c[1]);
}
