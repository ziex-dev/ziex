pub fn GET(route: zx.Route) !void {
    try route.response.json(.{ .name = "nurul" }, .{});
}

const options: zx.Route.Options = .{};

const zx = @import("zx");
const std = @import("std");
