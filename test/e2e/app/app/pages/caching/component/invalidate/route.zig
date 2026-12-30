pub fn POST(route: zx.Route) !void {
    try route.response.json(.{ .deleted = try zx.cache.components().delete("e2e-stamp") }, .{});
}

const zx = @import("zx");
