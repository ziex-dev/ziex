// Answers after `delay` ms, so the page can show requests overlapping.
pub fn GET(route: zx.Route) !void {
    const name = route.request.query.get("name") orelse "item";
    const delay = std.fmt.parseInt(u32, route.request.query.get("delay") orelse "0", 10) catch 0;
    route.io.sleep(.fromMilliseconds(@min(delay, 5000)), .awake) catch {};
    try route.response.json(.{ .name = name, .delay = delay }, .{});
}

const std = @import("std");
const zx = @import("zx");
