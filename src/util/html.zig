const std = @import("std");

// Entity per byte, built at comptime; null bytes are written as-is.
fn entities(comptime attr: bool) [256]?[]const u8 {
    var t: [256]?[]const u8 = @splat(null);
    t['&'] = "&amp;";
    t['<'] = "&lt;";
    t['>'] = "&gt;";
    if (attr) {
        t['"'] = "&quot;";
        t['\''] = "&#x27;";
    }
    return t;
}

const text_entities = entities(false);
const attr_entities = entities(true);

// Index of the first byte at or after `start` that needs an entity.
fn special(value: []const u8, start: usize, comptime attr: bool) ?usize {
    var i = start;
    if (!@inComptime()) if (std.simd.suggestVectorLength(u8)) |n| {
        const V = @Vector(n, u8);
        while (i + n <= value.len) : (i += n) {
            const v: V = value[i..][0..n].*;
            var hit = (v == @as(V, @splat('&'))) | (v == @as(V, @splat('<'))) | (v == @as(V, @splat('>')));
            if (attr) hit = hit | (v == @as(V, @splat('"'))) | (v == @as(V, @splat('\'')));
            if (std.simd.firstTrue(hit)) |j| return i + j;
        }
    };
    const table = if (attr) &attr_entities else &text_entities;
    for (value[i..], i..) |c, j| {
        if (table[c] != null) return j;
    }
    return null;
}

/// Escape a string for use inside an HTML attribute value.
/// Escapes: `& < > " '`
pub fn escapeAttr(writer: *std.Io.Writer, value: []const u8) !void {
    try escape(writer, value, true);
}

/// Escape a string for use inside an HTML text node.
/// Escapes: `& < >`
pub fn escapeText(writer: *std.Io.Writer, value: []const u8) !void {
    try escape(writer, value, false);
}

// Writes safe runs whole, one entity per special byte.
fn escape(writer: *std.Io.Writer, value: []const u8, comptime attr: bool) !void {
    const table = if (attr) &attr_entities else &text_entities;
    var start: usize = 0;
    while (special(value, start, attr)) |i| {
        if (i > start) try writer.writeAll(value[start..i]);
        try writer.writeAll(table[value[i]].?);
        start = i + 1;
    }
    if (start < value.len) try writer.writeAll(value[start..]);
}

// Comptime `escapeText`/`escapeAttr`: the escaped string itself.
pub fn escaped(comptime value: []const u8, comptime attr: bool) []const u8 {
    comptime {
        const table = if (attr) &attr_entities else &text_entities;
        if (special(value, 0, attr) == null) return value;
        var len: usize = 0;
        for (value) |c| len += if (table[c]) |e| e.len else 1;
        var buf: [len]u8 = undefined;
        var n: usize = 0;
        for (value) |c| {
            if (table[c]) |e| {
                @memcpy(buf[n..][0..e.len], e);
                n += e.len;
            } else {
                buf[n] = c;
                n += 1;
            }
        }
        const out = buf;
        return &out;
    }
}

/// Unescape HTML entities (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&#x27;`) back
/// to their literal characters, writing the result to `writer`.
pub fn unescape(writer: *std.Io.Writer, value: []const u8) !void {
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] == '&') {
            if (i + 4 <= value.len and std.mem.eql(u8, value[i .. i + 4], "&lt;")) {
                try writer.writeByte('<');
                i += 4;
            } else if (i + 4 <= value.len and std.mem.eql(u8, value[i .. i + 4], "&gt;")) {
                try writer.writeByte('>');
                i += 4;
            } else if (i + 5 <= value.len and std.mem.eql(u8, value[i .. i + 5], "&amp;")) {
                try writer.writeByte('&');
                i += 5;
            } else if (i + 6 <= value.len and std.mem.eql(u8, value[i .. i + 6], "&quot;")) {
                try writer.writeByte('"');
                i += 6;
            } else if (i + 6 <= value.len and std.mem.eql(u8, value[i .. i + 6], "&#x27;")) {
                try writer.writeByte('\'');
                i += 6;
            } else {
                try writer.writeByte(value[i]);
                i += 1;
            }
        } else {
            try writer.writeByte(value[i]);
            i += 1;
        }
    }
}

pub fn normalizeBasePathForPrefixing(base_path: ?[]const u8) ?[]const u8 {
    const value = base_path orelse return null;
    if (value.len == 0 or std.mem.eql(u8, value, "/")) return null;
    if (value.len > 1 and value[value.len - 1] == '/') return value[0 .. value.len - 1];
    return value;
}

/// Returns true when `path` should be prefixed by `normalized_base_path`.
pub fn shouldPrefixPathWithBasePath(normalized_base_path: []const u8, path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (std.mem.startsWith(u8, path, "//")) return false;
    if (!std.mem.startsWith(u8, path, normalized_base_path)) return true;
    if (path.len == normalized_base_path.len) return false;
    return path[normalized_base_path.len] != '/';
}

/// Prefix `path` with `base_path` when needed.
pub fn prefixPathWithBasePath(allocator: std.mem.Allocator, base_path: ?[]const u8, path: []const u8) []const u8 {
    const normalized_base = normalizeBasePathForPrefixing(base_path) orelse return path;
    if (!shouldPrefixPathWithBasePath(normalized_base, path)) return path;
    return allocator.print("{s}{s}", .{ normalized_base, path }) catch @panic("OOM");
}
