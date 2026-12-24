// Zig package tarballs for the playground, whose worker can't read them cross-origin.
// GitHub repositories only come here when jsDelivr can't serve them (see `build/fetch.zig` in the playground).

const hosts = [_][]const u8{ "github.com", "codeload.github.com", "codeberg.org", "gitlab.com", "registry.npmjs.org" };
const max_size = 8 << 20;

pub fn GET(route: zx.Route) !void {
    const url = route.request.query.get("url") orelse return fail(route, .bad_request, "Missing url");
    if (!allowed(url)) return fail(route, .bad_request, "Only https tarballs from GitHub, GitLab, Codeberg and npm");

    var client: zx.http.Client = .{ .io = route.io, .allocator = route.arena };
    defer client.deinit();
    const res = client.fetch(.{
        .url = url,
        .headers = &.{.{ .name = "User-Agent", .value = "ziex-playground" }},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch return fail(route, .bad_gateway, "Couldn't reach the host");
    if (res.status == .not_found) return fail(route, .not_found, "No such package");
    if (res.status.class() != .success) return fail(route, .bad_gateway, "The host refused");
    if (res.body.len > max_size) return fail(route, .payload_too_large, "Package too large");
    // Gzip only, so this can't serve pages from here.
    if (!std.mem.startsWith(u8, res.body, "\x1f\x8b")) return fail(route, .unsupported_media_type, "Not a .tar.gz");

    route.response.setContentType(.@"application/gzip");
    route.response.headers.set("X-Content-Type-Options", "nosniff");
    route.response.headers.set("Cache-Control", "public, max-age=300");
    try route.response.write(res.body);
}

fn allowed(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.user != null or uri.password != null or uri.port != null) return false;
    const host = (uri.host orelse return false).percent_encoded;
    for (hosts) |h| if (std.ascii.eqlIgnoreCase(host, h)) return true;
    return false;
}

fn fail(route: zx.Route, status: zx.http.Status, message: []const u8) void {
    route.response.setStatus(status);
    route.response.setContentType(.@"text/plain");
    route.response.text(message);
}

const std = @import("std");
const zx = @import("zx");
