// Whole responses of routes with `caching`, kept in `zx.cache.pages()` as `<path>?<query>`:
// the content type on a line of its own, then the body.
const std = @import("std");
const zx = @import("../../root.zig");
const handlers = @import("handlers.zig");
const Request = @import("../core/http/Request.zig");
const Response = @import("../core/http/Response.zig");
const navigation = @import("../core/App/Router/navigation.zig");

const Allocator = std.mem.Allocator;
const ServerApp = zx.server.App;

pub const Status = @import("PageCache/status.zig").Status;

pub const Stored = struct {
    status: u16,
    body: []const u8,
    content_type: ?[]const u8 = null,
    // See `Conn.personal`.
    personal: bool = false,
};

pub fn tryServe(req: Request, res: Response) Status {
    if (zx.cache.memory == null) return .disabled;
    const ttl = cacheableTtl(req) orelse return .skip;
    const name = key(req) catch return .skip;
    const found = (zx.cache.pages().getRendered(req.arena, name, handlers.build_id) catch null) orelse return .miss;
    const line = std.mem.findScalar(u8, found.bytes, '\n') orelse return .miss;
    const body = found.bytes[line + 1 ..];

    const now = std.Io.Timestamp.now(zx.cache.io, .real).toSeconds();
    const left: u32 = @intCast(std.math.clamp(@as(i64, @intCast(found.expires_at)) - now, 0, ttl));
    const etag = setHeaders(res, req.arena, body, ttl, left);

    if (req.headers.get("if-none-match")) |known| if (std.mem.eql(u8, known, etag)) {
        res.setStatus(.not_modified);
        return .hit;
    };
    if (line > 0) res.headers.set("Content-Type", found.bytes[0..line]);
    res.text(body);
    return .hit;
}

// Whether the response was kept, for everyone who asks for the same URL.
pub fn store(req: Request, res: Response, info: Stored) bool {
    if (info.status != 200 or info.body.len == 0 or info.personal) return false;
    const http = req.transport;
    if (http.resHeaderGet("Set-Cookie") != null) return false;
    if (http.resHeaderGet("Cache-Control")) |cc| for ([_][]const u8{ "no-store", "private" }) |directive| {
        if (std.ascii.findIgnoreCase(cc, directive) != null) return false;
    };
    const ttl = cacheableTtl(req) orelse return false;
    const name = key(req) catch return false;
    const entry = std.mem.concat(req.arena, u8, &.{ info.content_type orelse "", "\n", info.body }) catch return false;
    zx.cache.pages().putRendered(name, entry, handlers.build_id, .{ .ttl = .fromSeconds(ttl) }) catch |err| {
        std.log.scoped(.page_cache).warn("Failed to cache page {s}: {t}", .{ req.pathname, err });
        return false;
    };
    _ = setHeaders(res, req.arena, info.body, ttl, null);
    return true;
}

fn key(req: Request) Allocator.Error![]const u8 {
    const query = std.mem.trimStart(u8, req.search, "?");
    return std.mem.concat(req.arena, u8, &.{ req.pathname, if (query.len > 0) "?" else "", query });
}

// Returns the ETag. `left` is what remains of a hit's TTL, null when just stored.
// `Cache-Status` is RFC 9211.
fn setHeaders(res: Response, arena: Allocator, body: []const u8, ttl: u32, left: ?u32) []const u8 {
    const etag = arena.print("\"{x}\"", .{std.hash.Wyhash.hash(0, body)}) catch "";
    if (etag.len > 0) res.headers.set("ETag", etag);
    res.headers.set("Cache-Control", arena.print("public, max-age={d}", .{ttl}) catch "public, max-age=300");
    if (left) |l| {
        res.headers.set("Age", arena.print("{d}", .{ttl - l}) catch "0");
        res.headers.set("Cache-Status", arena.print("ziex; hit; ttl={d}", .{l}) catch "ziex; hit");
    } else res.headers.set("Cache-Status", "ziex; fwd=uri-miss; stored");
    return etag;
}

/// Adjust cache status for display when the response is not cacheable.
pub fn effectiveStatus(cache_status: Status, http_status: u16) Status {
    return if (http_status == 200) cache_status else .skip;
}

/// The route's `caching` TTL in seconds.
pub fn routeTtl(route: *const ServerApp.Route) error{ NotConfigured, ZeroTtl }!u32 {
    const caching = route.caching orelse return error.NotConfigured;
    if (caching.ttl.nanoseconds == 0) return error.ZeroTtl;
    return @intCast(caching.ttl.toSeconds());
}

fn cacheableTtl(req: Request) ?u32 {
    if (req.method != .GET) return null;
    if (std.mem.startsWith(u8, req.pathname, "/.well-known/_zx/")) return null;
    // Partial replies depend on the client's outlets; full ones are cached for documents.
    if (navigation.segment.requested(req)) return null;
    const match = zx.Router.matchRoute(req.pathname, .{ .match = .exact }) orelse return null;
    return routeTtl(match.route) catch null;
}
