const std = @import("std");

// Index of the first byte at or after `start` that is in `set` or below `below`.
// Vector blocks where the target has SIMD, then a table for the tail.
pub fn findAny(bytes: []const u8, start: usize, comptime set: []const u8, comptime below: u8) ?usize {
    var i = start;
    if (!@inComptime()) if (std.simd.suggestVectorLength(u8)) |n| {
        const V = @Vector(n, u8);
        while (i + n <= bytes.len) : (i += n) {
            const v: V = bytes[i..][0..n].*;
            var hit = v < @as(V, @splat(below));
            inline for (set) |c| hit = hit | (v == @as(V, @splat(c)));
            if (std.simd.firstTrue(hit)) |j| return i + j;
        }
    };
    const table = comptime table: {
        var t: [256]bool = @splat(false);
        for (0..below) |c| t[c] = true;
        for (set) |c| t[c] = true;
        break :table t;
    };
    for (bytes[i..], i..) |c, j| if (table[c]) return j;
    return null;
}
