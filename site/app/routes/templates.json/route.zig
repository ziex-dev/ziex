pub fn GET(route: zx.Route) !void {
    route.response.setContentType(.@"application/json");
    const w = route.response.writer() orelse return error.NoWriter;
    try zx.util.zxon.serialize(try tpl.all(route.arena), w, .{});
}

pub const options: zx.Route.Options = .{ .rendering = .prerendered };

const tpl = @import("../../pages/playground/templates.zig");
const zx = @import("zx");
