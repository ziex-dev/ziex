const std = @import("std");
const zx = @import("../root.zig");
const html = @import("html.zig");

pub const Options = struct {
    /// Origin of the site, plus its base path if it has one: `https://example.com`.
    base_url: []const u8,
    /// Also list route files that have a `GET` handler.
    include_routes: bool = false,
    /// More paths to list, such as the known values of a dynamic route. Each starts with `/`.
    extra_paths: []const []const u8 = &.{},
};

/// Writes a sitemap.xml of the pages in `routes`, usually `&app.routes`.
/// Dynamic (`/blog/:id`) and catch-all (`/docs/*`) paths are left out.
pub fn write(w: *std.Io.Writer, comptime routes: []const zx.App.Route, options: Options) !void {
    const base_url = std.mem.trimEnd(u8, options.base_url, "/");
    const paths = if (options.include_routes) comptime staticPaths(routes, true) else comptime staticPaths(routes, false);

    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
        \\
    );
    for (paths) |path| try writeUrl(w, base_url, path);
    for (options.extra_paths, 0..) |path, i| {
        if (contains(paths, path) or contains(options.extra_paths[0..i], path)) continue;
        try writeUrl(w, base_url, path);
    }
    try w.writeAll("</urlset>\n");
}

fn staticPaths(comptime routes: []const zx.App.Route, comptime include_routes: bool) []const []const u8 {
    @setEvalBranchQuota(1_000_000);
    var paths: []const []const u8 = &.{};
    for (routes) |route| {
        const listed = route.page != null or
            (include_routes and route.route != null and @hasDecl(route.route.?, "GET"));
        if (!listed or std.mem.findAny(u8, route.path, ":*") != null) continue;
        if (!contains(paths, route.path)) paths = paths ++ .{route.path};
    }
    return paths;
}

fn contains(paths: []const []const u8, path: []const u8) bool {
    for (paths) |p| if (std.mem.eql(u8, p, path)) return true;
    return false;
}

fn writeUrl(w: *std.Io.Writer, base_url: []const u8, path: []const u8) !void {
    try w.writeAll("  <url>\n    <loc>");
    try html.escapeText(w, base_url);
    try html.escapeText(w, path);
    try w.writeAll("</loc>\n  </url>\n");
}
