pub fn GET(ctx: zx.RouteContext) !void {
    ctx.response.setContentType(.@"application/json");
    const w = ctx.response.writer() orelse return error.NoWriter;
    try zx.util.zxon.serialize(try tpl.all(ctx.arena), w, .{});
}

pub const options: zx.RouteOptions = .{ .rendering = .prerendered };

const tpl = @import("../../pages/playground/templates.zig");
const zx = @import("zx");
