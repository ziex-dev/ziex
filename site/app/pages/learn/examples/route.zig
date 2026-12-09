const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    try route.response.json(.{ .message = "Hello World!" }, .{});
}
