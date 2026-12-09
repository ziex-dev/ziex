const std = @import("std");
const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    const ms = std.fmt.parseInt(u32, route.request.query.get("ms") orelse "0", 10) catch 0;
    try route.io.sleep(.fromMilliseconds(ms), .awake);
    route.response.text("slow");
}
