pub fn POST(route: zx.Route) !void {
    try route.response.json(.{ .deleted = try zx.cache.delete("cmp:e2e-stamp") }, .{});
}

const zx = @import("zx");
