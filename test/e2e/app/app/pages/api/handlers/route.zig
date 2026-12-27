const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    try route.response.json(.{
        .method = "GET",
        .path = route.request.pathname,
    }, .{});
}

pub fn POST(route: zx.Route) !void {
    const user = try route.request.json(struct { name: []const u8 }, .{});

    if (user == null) return try route.response.json(.{
        .message = "`name` field is required",
    }, .{});

    try route.response.json(.{
        .id = 1,
        .name = user.?.name,
        .status = "created",
    }, .{});
}
