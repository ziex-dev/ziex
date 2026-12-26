const std = @import("std");
const zx = @import("zx");

const io = std.testing.io;
const allocator = std.testing.allocator;
const Allocator = std.mem.Allocator;
const Backend = zx.testing.Backend;
const Harness = zx.testing.Harness;
const FetchResult = zx.testing.FetchResult;
const Static = zx.App.Server.Static;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const backends = @import("../backends.zig").tcp;
const content = "body { color: red; }\n";

test "static: GET sends validators and cache headers" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .path = "/assets/site.css" });
            try expectEqual(@as(u16, 200), res.status);
            try expectEqualStrings(content, res.body);
            try expectEqualStrings("text/css; charset=utf-8", res.header("content-type").?);
            try expectEqualStrings("no-cache", res.header("cache-control").?);
            try expectEqualStrings("nosniff", res.header("x-content-type-options").?);
            try expectEqualStrings("bytes", res.header("accept-ranges").?);
            try expect(res.header("etag") != null);
            try expect(res.header("last-modified") != null);
        }
    }.run);
}

test "static: If-None-Match answers 304 without a body" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const first = try h.fetch(arena, .{ .path = "/assets/site.css" });
            const etag = first.header("etag").?;
            const res = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "If-None-Match", .value = etag }} });
            try expectEqual(@as(u16, 304), res.status);
            try expectEqualStrings("", res.body);
            try expectEqualStrings(etag, res.header("etag").?);
            try expectEqualStrings("no-cache", res.header("cache-control").?);

            const weak = try std.fmt.allocPrint(arena, "\"other\", W/{s}", .{etag});
            const res2 = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "If-None-Match", .value = weak }} });
            try expectEqual(@as(u16, 304), res2.status);

            const miss = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "If-None-Match", .value = "\"stale\"" }} });
            try expectEqual(@as(u16, 200), miss.status);
            try expectEqualStrings(content, miss.body);
        }
    }.run);
}

test "static: If-Modified-Since answers 304 while unchanged" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const first = try h.fetch(arena, .{ .path = "/assets/site.css" });
            const lm = first.header("last-modified").?;
            const res = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "If-Modified-Since", .value = lm }} });
            try expectEqual(@as(u16, 304), res.status);
            const old = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "If-Modified-Since", .value = "Thu, 01 Jan 1970 00:00:00 GMT" }} });
            try expectEqual(@as(u16, 200), old.status);
        }
    }.run);
}

test "static: HEAD sends headers without a body" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .method = .HEAD, .path = "/assets/site.css" });
            try expectEqual(@as(u16, 200), res.status);
            try expectEqualStrings("", res.body);
            try expectEqualStrings(std.fmt.comptimePrint("{d}", .{content.len}), res.header("content-length").?);
            try expect(res.header("etag") != null);
        }
    }.run);
}

test "static: Range answers 206 or 416" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "Range", .value = "bytes=0-3" }} });
            try expectEqual(@as(u16, 206), res.status);
            try expectEqualStrings("body", res.body);
            try expectEqualStrings(std.fmt.comptimePrint("bytes 0-3/{d}", .{content.len}), res.header("content-range").?);

            const tail = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "Range", .value = "bytes=-2" }} });
            try expectEqual(@as(u16, 206), tail.status);
            try expectEqualStrings("}\n", tail.body);

            const bad = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{.{ .name = "Range", .value = "bytes=9999-" }} });
            try expectEqual(@as(u16, 416), bad.status);
            try expectEqualStrings(std.fmt.comptimePrint("bytes */{d}", .{content.len}), bad.header("content-range").?);

            const stale = try h.fetch(arena, .{ .path = "/assets/site.css", .headers = &.{
                .{ .name = "Range", .value = "bytes=0-3" },
                .{ .name = "If-Range", .value = "\"stale\"" },
            } });
            try expectEqual(@as(u16, 200), stale.status);
            try expectEqualStrings(content, stale.body);
        }
    }.run);
}

test "static: refuses traversal and dotfiles" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_][]const u8{ "/.env", "/assets/%2e%2e/.env", "/assets/../.env" }) |path| {
                const res = try h.fetch(arena, .{ .path = path });
                try expectEqual(@as(u16, 404), res.status);
            }
            const decoded = try h.fetch(arena, .{ .path = "/assets/a%20b.txt" });
            try expectEqual(@as(u16, 200), decoded.status);
            try expectEqualStrings("spaced", decoded.body);
        }
    }.run);
}

test "static: other methods get 405 with Allow" {
    try runOn(.default, struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .method = .DELETE, .path = "/assets/site.css" });
            try expectEqual(@as(u16, 405), res.status);
            try expectEqualStrings("GET, HEAD", res.header("allow").?);
        }
    }.run);
}

test "Static.parseRange" {
    const R = Static.Range;
    try expectEqual(R{ .ok = .{ .start = 0, .end = 4 } }, Static.parseRange("bytes=0-4", 10));
    try expectEqual(R{ .ok = .{ .start = 5, .end = 9 } }, Static.parseRange("bytes=5-", 10));
    try expectEqual(R{ .ok = .{ .start = 7, .end = 9 } }, Static.parseRange("bytes=-3", 10));
    try expectEqual(R{ .ok = .{ .start = 0, .end = 9 } }, Static.parseRange("bytes=-30", 10));
    try expectEqual(R{ .ok = .{ .start = 2, .end = 9 } }, Static.parseRange("bytes=2-99", 10));
    try expectEqual(R.unsatisfiable, Static.parseRange("bytes=10-", 10));
    try expectEqual(R.none, Static.parseRange("bytes=0-1,3-4", 10));
    try expectEqual(R.none, Static.parseRange("bytes=5-2", 10));
    try expectEqual(R.none, Static.parseRange("items=0-1", 10));
}

test "Static.accepts" {
    try expect(Static.accepts("gzip, deflate, br", .gzip));
    try expect(Static.accepts("br;q=1.0, GZIP;q=0.5", .gzip));
    try expect(Static.accepts("*", .gzip));
    try expect(!Static.accepts("gzip;q=0", .gzip));
    try expect(!Static.accepts("*, gzip;q=0", .gzip));
    try expect(!Static.accepts("br", .gzip));
    try expect(!Static.accepts(null, .gzip));
}

test "Static.etagMatches" {
    try expect(Static.etagMatches("\"abc\"", "\"abc\""));
    try expect(Static.etagMatches("W/\"abc\"", "\"abc\""));
    try expect(Static.etagMatches("\"x\", \"abc\"", "\"abc\""));
    try expect(Static.etagMatches("*", "\"abc\""));
    try expect(!Static.etagMatches("\"abcd\"", "\"abc\""));
}

test "Static.clean" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("/assets/a b.png", (try Static.clean(arena, "/assets/a%20b.png")).?);
    try expectEqualStrings("/.well-known/x", (try Static.clean(arena, "/.well-known/x")).?);
    try expectEqual(null, try Static.clean(arena, "/assets/../secret"));
    try expectEqual(null, try Static.clean(arena, "/assets/%2e%2e/secret"));
    try expectEqual(null, try Static.clean(arena, "/.env"));
    try expectEqual(null, try Static.clean(arena, "/a%5cb"));
    try expectEqual(null, try Static.clean(arena, "/a%00b"));
}

test "ContentType.fromPath and Static.mime" {
    try expectEqual(zx.http.ContentType.@"image/png", zx.http.ContentType.fromPath("/a/b.PNG").?);
    try expectEqual(null, zx.http.ContentType.fromPath("/a/b.unknown"));
    try expectEqual(null, zx.http.ContentType.fromPath("/a/noext"));
    try expectEqualStrings("text/javascript; charset=utf-8", Static.mime("/assets/app.mjs"));
    try expectEqualStrings("image/svg+xml; charset=utf-8", Static.mime("/logo.svg"));
    try expectEqualStrings("application/wasm", Static.mime("/assets/_/app.wasm"));
    try expectEqualStrings("application/octet-stream", Static.mime("/file.bin"));
}

test "ContentType > reads a Content-Type header" {
    const ContentType = zx.http.ContentType;
    try expectEqualStrings("text/html", ContentType.essence(" text/html ; charset=utf-8"));
    try expectEqualStrings("", ContentType.essence(" ; charset=utf-8"));
    try expectEqual(ContentType.@"multipart/form-data", ContentType.fromHeader("Multipart/Form-Data; boundary=x").?);
    try expectEqual(null, ContentType.fromHeader("application/x-www-form-urlencodedfoo"));
    try expectEqual(null, ContentType.fromHeader(""));
    for ([_][]const u8{ "application/json", "Text/JSON; charset=utf-8", "model/gltf+json" }) |h| try expect(ContentType.isJson(h));
    for ([_][]const u8{ "", "json", "/x+json", "application/jsonp", "text/plain; a=b+json" }) |h| try expect(!ContentType.isJson(h));
}

test "ContentType > picks how a form body is read" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const parts = "--x\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--x--\r\n";
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "Multipart/Form-Data; boundary=x", parts, "1" },
        .{ "text/plain; note=multipart/form-data; boundary=x", parts, null },
        .{ "Application/X-WWW-Form-Urlencoded; charset=utf-8", "a=1", "1" },
        .{ "application/x-www-form-urlencodedfoo", "a=1", null },
    }) |case| {
        var conn: zx.http.Conn = .init(arena_state.allocator());
        conn.headers = &.{.{ .name = "Content-Type", .value = case[0] }};
        conn.content_type = case[0];
        conn.body = case[1];
        const value = conn.request(.POST, "/", "/").form().get("a");
        try std.testing.expectEqualDeep(case[2], value);
    }
}

test "Static.httpDate" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try expectEqualStrings("Mon, 12 Oct 2009 17:50:00 GMT", try Static.httpDate(arena_state.allocator(), 1255369800));
    try expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", try Static.httpDate(arena_state.allocator(), 0));
    try expectEqualStrings("Thu, 17 Dec 2026 11:08:11 GMT", try Static.httpDate(arena_state.allocator(), 1797505691));
}

fn forEachBackend(comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    inline for (backends) |backend| try runOn(backend, body);
}

fn runOn(comptime backend: Backend, comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "static/assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "static/assets/site.css", .data = content });
    try tmp.dir.writeFile(io, .{ .sub_path = "static/assets/a b.txt", .data = "spaced" });
    try tmp.dir.writeFile(io, .{ .sub_path = "static/.env", .data = "SECRET=1" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "SECRET=1" });
    const static_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/static", .{tmp.sub_path});
    defer allocator.free(static_dir);

    run(backend, static_dir, body) catch |err| {
        std.debug.print("backend={s} failed: {s}\n", .{ backend.name, @errorName(err) });
        return err;
    };
}

fn run(backend: Backend, static_dir: []const u8, comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    var harness = try Harness.start(backend, allocator, io, .{
        .workers = .{ .count = 1, .min_connections = 1, .max_connections = 2 },
        .thread_pool = .{ .count = 1 },
        .static_dir = static_dir,
    });
    defer harness.stop();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try body(&harness, arena_state.allocator());
}
