pub fn GET(route: zx.Route) !void {
    var aw: std.Io.Writer.Allocating = .init(route.arena);
    try zx.util.sitemap.write(&aw.writer, &app.routes, .{
        .base_url = "https://ziex.dev",
        .extra_paths = &.{"/vs/jetzig"},
    });
    route.response.setContentType(.@"application/xml");
    route.response.text(aw.written());
}

const options: zx.Route.Options = .{};

const zx = @import("zx");
const std = @import("std");
const app = @import("app");
