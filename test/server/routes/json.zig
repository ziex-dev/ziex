const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    try route.response.json(.{ .ok = true, .n = 42 }, .{});
}
