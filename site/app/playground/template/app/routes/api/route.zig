pub fn GET(route: zx.Route) !void {
    try route.response.json(.{ .status = "ok" }, .{});
}

const zx = @import("zx");
