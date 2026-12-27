// `file:` URIs and paths.
const std = @import("std");

// An absolute path, `/`-separated.
pub fn fromPath(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    if (!std.mem.startsWith(u8, path, "/")) try out.append(gpa, '/');
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "/-._~!$&'()*+,;=@", c) != null)
            try out.append(gpa, c)
        else
            try out.print(gpa, "%{X:0>2}", .{c});
    }
    return out.toOwnedSlice(gpa);
}

// Null when it isn't a `file:` URI. Its fragment and query are left out.
pub fn toPath(gpa: std.mem.Allocator, uri: []const u8) !?[]u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file:")) return null;
    var rest = uri["file:".len..];
    if (std.mem.cutPrefix(u8, rest, "//")) |r| rest = r[std.mem.findScalar(u8, r, '/') orelse return null ..];
    rest = rest[0 .. std.mem.findAny(u8, rest, "?#") orelse rest.len];
    return try decode(gpa, rest);
}

fn decode(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, s.len);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) if (std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16)) |c| {
            out.appendAssumeCapacity(c);
            i += 2;
            continue;
        } else |_| {};
        out.appendAssumeCapacity(s[i]);
    }
    return out.toOwnedSlice(gpa);
}

// Whether two URIs name the same file, however each escapes its characters.
pub fn eql(a: []const u8, b: []const u8) bool {
    var x: Bytes = .{ .s = a };
    var y: Bytes = .{ .s = b };
    while (true) {
        const c = x.next();
        if (c != y.next()) return false;
        if (c == null) return true;
    }
}

const Bytes = struct {
    s: []const u8,
    i: usize = 0,

    fn next(self: *Bytes) ?u8 {
        if (self.i >= self.s.len) return null;
        defer self.i += 1;
        if (self.s[self.i] == '%' and self.i + 2 < self.s.len) if (std.fmt.parseInt(u8, self.s[self.i + 1 ..][0..2], 16)) |c| {
            self.i += 2;
            return c;
        } else |_| {};
        return self.s[self.i];
    }
};

test "uri > paths there and back" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "/a/b c.zig", "file:///a/b%20c.zig" },
        .{ "/é#?%", "file:///%C3%A9%23%3F%25" },
        .{ "/app/[id]/page.zx", "file:///app/%5Bid%5D/page.zx" },
    }) |case| {
        const u = try fromPath(t.allocator, case[0]);
        defer t.allocator.free(u);
        try t.expectEqualStrings(case[1], u);
        const p = (try toPath(t.allocator, u)).?;
        defer t.allocator.free(p);
        try t.expectEqualStrings(case[0], p);
    }
    const p = (try toPath(t.allocator, "file://host/a%zz.zig#L3")).?;
    defer t.allocator.free(p);
    try t.expectEqualStrings("/a%zz.zig", p);
    try t.expectEqual(null, try toPath(t.allocator, "https://a/b"));
    try t.expect(eql("file:///%5Bid%5D", "file:///[id]"));
    try t.expect(!eql("file:///a", "file:///ab"));
}
