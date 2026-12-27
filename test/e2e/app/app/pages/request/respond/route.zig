pub fn GET(route: zx.Route) !void {
    const res = route.response;
    res.setStatus(.created);
    res.headers.set("X-Custom", "yes");
    res.cookies.set("session", "abc", .{ .path = "/", .http_only = true, .same_site = .lax });
    try res.json(.{ .ok = true }, .{});
}

const zx = @import("zx");
