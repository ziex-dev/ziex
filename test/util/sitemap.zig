const std = @import("std");
const zx = @import("zx");
const sitemap = zx.util.sitemap;

const Page = struct {};
const Get = struct {
    pub fn GET(_: zx.Route) !void {}
};
const Post = struct {
    pub fn POST(_: zx.Route) !void {}
};

const routes = [_]zx.App.Route{
    .{ .path = "/", .page = Page },
    .{ .path = "/about", .page = Page, .route = Post },
    .{ .path = "/blog", .layout = Page },
    .{ .path = "/blog/:id", .page = Page },
    .{ .path = "/docs/*", .page = Page },
    .{ .path = "/api", .route = Get },
    .{ .path = "/api/:id", .route = Get },
    .{ .path = "/api/submit", .route = Post },
    .{ .path = "/files/*", .route = Get },
    .{ .path = "/about", .route = Get },
};

fn expectUrls(comptime list: []const zx.App.Route, options: sitemap.Options, expected: []const []const u8) !void {
    var actual: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer actual.deinit();
    try sitemap.write(&actual.writer, list, options);

    var want: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer want.deinit();
    try want.writer.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
        \\
    );
    for (expected) |url| try want.writer.print("  <url>\n    <loc>{s}</loc>\n  </url>\n", .{url});
    try want.writer.writeAll("</urlset>\n");
    try std.testing.expectEqualStrings(want.written(), actual.written());
}

test "lists static pages only" {
    try expectUrls(&routes, .{ .base_url = "https://x.dev" }, &.{ "https://x.dev/", "https://x.dev/about" });
}

test "include_routes adds static routes with GET" {
    try expectUrls(&routes, .{ .base_url = "https://x.dev", .include_routes = true }, &.{
        "https://x.dev/", "https://x.dev/about", "https://x.dev/api",
    });
}

test "extra_paths are added once" {
    try expectUrls(&routes, .{ .base_url = "https://x.dev", .extra_paths = &.{ "/blog/1", "/about", "/blog/1" } }, &.{
        "https://x.dev/", "https://x.dev/about", "https://x.dev/blog/1",
    });
}

test "escapes urls and trims the base url's slash" {
    try expectUrls(&.{.{ .path = "/a&b", .page = Page }}, .{ .base_url = "https://x.dev/base/", .extra_paths = &.{"/?a=1&b=<2>"} }, &.{
        "https://x.dev/base/a&amp;b", "https://x.dev/base/?a=1&amp;b=&lt;2&gt;",
    });
}

test "no routes" {
    try expectUrls(&.{}, .{ .base_url = "https://x.dev" }, &.{});
}
