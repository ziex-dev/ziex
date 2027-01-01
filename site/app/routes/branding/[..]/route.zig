// /branding/banner.svg?label=<label> renders per request,
// /branding/banner-<preset>.svg is pre-rendered from `banner.presets`
pub fn GET(route: zx.Route) !void {
    const label = resolveLabel(route) catch {
        route.response.setStatus(.not_found);
        return route.response.text("Not Found");
    };

    var aw = std.Io.Writer.Allocating.init(route.arena);
    try banner.render(&aw.writer, label);

    route.response.text(aw.written());
    route.response.setContentType(.@"image/svg+xml");
    route.response.headers.append("Cache-Control", "public, max-age=86400");
}

fn resolveLabel(route: zx.Route) !?[]const u8 {
    const prefix = "/branding/";
    const pathname = route.request.pathname;
    if (!std.mem.startsWith(u8, pathname, prefix) or !std.mem.endsWith(u8, pathname, ".svg")) {
        return error.NotFound;
    }
    const name = pathname[prefix.len .. pathname.len - ".svg".len];

    if (std.mem.eql(u8, name, "banner")) return route.request.query.get("label");
    if (std.mem.startsWith(u8, name, "banner-")) {
        return banner.presetLabel(name["banner-".len..]) orelse error.NotFound;
    }
    return error.NotFound;
}

fn staticParams(static: *zx.Static) !void {
    inline for (banner.presets) |preset| {
        try static.params.add(.{ .@"*" = "banner-" ++ preset.slug ++ ".svg" });
    }
}

pub const options = zx.Route.Options{
    .static = staticParams,
};

const banner = @import("banner.zig");
const zx = @import("zx");
const std = @import("std");
