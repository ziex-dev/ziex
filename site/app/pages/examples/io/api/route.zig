// Answers after `delay` ms, so the page can show requests overlapping.
pub fn GET(ctx: zx.RouteContext) !void {
    const name = ctx.request.query.get("name") orelse "item";
    const delay = std.fmt.parseInt(u32, ctx.request.query.get("delay") orelse "0", 10) catch 0;
    zx.Io.default().sleep(.fromMilliseconds(@min(delay, 5000)), .awake) catch {};
    try ctx.response.json(.{ .name = name, .delay = delay }, .{});
}

const std = @import("std");
const zx = @import("zx");
