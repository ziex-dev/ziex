const std = @import("std");
const zx = @import("zx");

const io = std.testing.io;
const allocator = std.testing.allocator;
const Allocator = std.mem.Allocator;
const Backend = zx.testing.Backend;
const Harness = zx.testing.Harness;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const backends = @import("../backends.zig").tcp;
const streamed = @import("app").routes_streamed;

test "pipeline: a page with caching is rendered once" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const first = try h.fetch(arena, .{ .path = "/pipeline/cached" });
            try expectEqual(@as(u16, 200), first.status);
            try expectEqualStrings("ziex; fwd=uri-miss; stored", first.header("cache-status").?);

            const second = try h.fetch(arena, .{ .path = "/pipeline/cached" });
            try expectEqual(@as(u16, 200), second.status);
            try expectEqualStrings(first.body, second.body);
            try expectEqualStrings(first.header("content-type").?, second.header("content-type").?);
            try expect(std.mem.startsWith(u8, second.header("cache-status").?, "ziex; hit"));

            const etag = first.header("etag").?;
            const third = try h.fetch(arena, .{ .path = "/pipeline/cached", .headers = &.{.{ .name = "If-None-Match", .value = etag }} });
            try expectEqual(@as(u16, 304), third.status);
            try expectEqualStrings("", third.body);
        }
    }.run);
}

test "pipeline: a cached page is kept per query, and deleted by key" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const a = try h.fetch(arena, .{ .path = "/pipeline/cached?q=a" });
            const b = try h.fetch(arena, .{ .path = "/pipeline/cached?q=b" });
            try expect(!std.mem.eql(u8, a.body, b.body));
            try expectEqualStrings(a.body, (try h.fetch(arena, .{ .path = "/pipeline/cached?q=a" })).body);

            try expect(try zx.cache.pages().delete("/pipeline/cached?q=a"));
            const again = try h.fetch(arena, .{ .path = "/pipeline/cached?q=a" });
            try expect(!std.mem.eql(u8, a.body, again.body));
        }
    }.run);
}

test "pipeline: pages inherit the layout's caching" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_][]const u8{ "inherited", "uncached", "dynamic" }, [_]bool{ true, false, false }) |name, kept| {
                const path = try arena.print("/pipeline/below/{s}", .{name});
                const first = try h.fetch(arena, .{ .path = path });
                try expectEqual(@as(u16, 200), first.status);
                const second = try h.fetch(arena, .{ .path = path });
                try expectEqual(kept, std.mem.eql(u8, first.body, second.body));
            }
        }
    }.run);
}

test "pipeline: a page that depends on the visitor is not cached" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_][]const u8{ "nobody", "alice", "bob", "nobody" }) |user| {
                const cookie: zx.testing.Header = .{ .name = "Cookie", .value = try arena.print("user={s}", .{user}) };
                const res = try h.fetch(arena, .{ .path = "/pipeline/below/account", .headers = if (std.mem.eql(u8, user, "nobody")) &.{} else &.{cookie} });
                try expect(std.mem.find(u8, res.body, user) != null);
                try expectEqual(null, res.header("cache-status"));
                try expectEqualStrings("private, no-cache", res.header("cache-control").?);
            }

            const member = try h.fetch(arena, .{ .path = "/pipeline/below/members", .headers = &.{.{ .name = "Authorization", .value = "x" }} });
            try expectEqual(@as(u16, 200), member.status);
            const stranger = try h.fetch(arena, .{ .path = "/pipeline/below/members" });
            try expectEqual(@as(u16, 401), stranger.status);

            for (0..2) |_| {
                const res = try h.fetch(arena, .{ .path = "/pipeline/below/set-cookie" });
                try expect(res.header("set-cookie") != null);
                try expectEqual(null, res.header("cache-status"));
            }
        }
    }.run);
}

test "pipeline: shared caches are told to keep only what is public" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_][]const u8{ "/pipeline/broken", "/pipeline/missing", "/pipeline/streamed", "/pipeline/referrer", "/streamed?cut=1", "/streamed?whole=1", "/none", "/redirect" }) |path| {
                const res = try h.fetch(arena, .{ .path = path });
                errdefer std.debug.print("{s}: {?s}\n", .{ path, res.header("cache-control") });
                try expectEqualStrings("private, no-cache", res.header("cache-control").?);
            }
            const file = try h.fetch(arena, .{ .path = "/assets/routed/file.txt" });
            try expect(std.mem.find(u8, file.header("cache-control").?, "private") == null);
        }
    }.run);
}

test "pipeline: an error while rendering sets the status" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const broken = try h.fetch(arena, .{ .path = "/pipeline/broken" });
            try expectEqual(@as(u16, 500), broken.status);
            const missing = try h.fetch(arena, .{ .path = "/pipeline/missing" });
            try expectEqual(@as(u16, 404), missing.status);
        }
    }.run);
}

test "pipeline: a file under /assets/ wins over a catch-all route" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const file = try h.fetch(arena, .{ .path = "/assets/routed/file.txt" });
            try expectEqual(@as(u16, 200), file.status);
            try expectEqualStrings("file", file.body);
            const route = try h.fetch(arena, .{ .path = "/assets/routed/other.txt" });
            try expectEqualStrings("route", route.body);
        }
    }.run);
}

test "pipeline: a partial reply lists the layout's current links" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const full = try h.fetch(arena, .{ .path = "/nav/a" });
            const marker = "<?start name=\"";
            const start = std.mem.find(u8, full.body, marker ++ "o").? + marker.len;
            const outlet = full.body[start..][0..9];

            const prefer = try arena.print("return=minimal; outlets=\"{s}\"", .{outlet});
            const partial = try h.fetch(arena, .{ .path = "/nav/b", .headers = &.{.{ .name = "Prefer", .value = prefer }} });
            try expectEqualStrings("return=minimal", partial.header("preference-applied").?);
            // Links in the page itself arrive with it.
            try expect(std.mem.find(u8, partial.body, "<template for=\"c\">" ++
                "<a href=\"/nav/a\" aria-current=\"true\" data-nth=\"0\"></a>" ++
                "<a href=\"/nav/b\" aria-current=\"page\" data-nth=\"0\"></a></template>") != null);

            const back = try h.fetch(arena, .{ .path = "/nav/a", .headers = &.{.{ .name = "Prefer", .value = prefer }} });
            try expect(std.mem.find(u8, back.body, "<a href=\"/nav/a\" aria-current=\"page\" data-nth=\"1\"></a></template>") != null);
        }
    }.run);
}

test "pipeline: a prerendered page is sent again only when it changed" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const Header = zx.testing.Header;
            const path = "/nav/prerendered";
            const full = try h.fetch(arena, .{ .path = path });
            const marker = "<?start name=\"";
            const start = std.mem.find(u8, full.body, marker ++ "o").? + marker.len;
            const prefer: Header = .{ .name = "Prefer", .value = try arena.print("return=minimal; outlets=\"{s}\"", .{full.body[start..][0..9]}) };
            const partial = try h.fetch(arena, .{ .path = path, .headers = &.{prefer} });
            try expectEqualStrings("no-cache", full.header("cache-control").?);
            try expectEqualStrings("private, no-cache", partial.header("cache-control").?);
            try expectEqualStrings("return=minimal", partial.header("preference-applied").?);

            const full_etag: Header = .{ .name = "If-None-Match", .value = full.header("etag").? };
            const partial_etag: Header = .{ .name = "If-None-Match", .value = partial.header("etag").? };
            for ([_][]const Header{ &.{full_etag}, &.{ prefer, partial_etag } }) |headers| {
                const again = try h.fetch(arena, .{ .path = path, .headers = headers });
                try expectEqual(@as(u16, 304), again.status);
                try expectEqualStrings("", again.body);
                try expectEqualStrings(headers[headers.len - 1].value, again.header("etag").?);
            }
            // One's tag must not answer for the other.
            const other = try h.fetch(arena, .{ .path = path, .headers = &.{ prefer, full_etag } });
            try expectEqual(@as(u16, 200), other.status);
            try expectEqualStrings(partial.body, other.body);

            const head = try h.fetch(arena, .{ .method = .HEAD, .path = path });
            try expectEqualStrings(full.header("etag").?, head.header("etag").?);
            try expectEqualStrings("", head.body);

            const cached = try h.fetch(arena, .{ .path = "/nav/cached", .headers = &.{prefer} });
            try expectEqualStrings("private, max-age=60", cached.header("cache-control").?);
            const plain = try h.fetch(arena, .{ .path = "/nav/b" });
            try expect(plain.header("etag") == null);
        }
    }.run);
}

test "pipeline: referrer comes from the Referer header" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .path = "/pipeline/referrer", .headers = &.{.{ .name = "Referer", .value = "http://localhost/from" }} });
            try expectEqualStrings("http://localhost/from", res.body);
        }
    }.run);
}

test "pipeline: HEAD answers like GET without a body" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_][]const u8{ "/nav/a", "/pipeline/referrer", "/pipeline/streamed" }) |path| {
                const headers: []const zx.testing.Header = &.{.{ .name = "Referer", .value = "http://localhost/from" }};
                const get = try h.fetch(arena, .{ .path = path, .headers = headers });
                try expect(get.body.len > 0);
                const head = try h.fetch(arena, .{ .method = .HEAD, .path = path, .headers = headers });
                try expectEqual(@as(u16, 200), head.status);
                try expectEqualStrings("", head.body);
                try expectEqualStrings(get.header("content-type") orelse "", head.header("content-type") orelse "");
                if (get.header("content-length")) |length| try expectEqualStrings(length, head.header("content-length").?);
            }
            const missing = try h.fetch(arena, .{ .method = .HEAD, .path = "/no-such-page" });
            try expectEqual(@as(u16, 404), missing.status);
            try expectEqualStrings("", missing.body);
            // Only POST here: nothing for HEAD to run.
            const post_only = try h.fetch(arena, .{ .method = .HEAD, .path = "/pipeline/post" });
            try expectEqual(@as(u16, 404), post_only.status);
        }
    }.run);
}

test "pipeline: a HEAD handler declares its own length" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .method = .HEAD, .path = "/pipeline/declared" });
            try expectEqual(@as(u16, 200), res.status);
            var lengths: usize = 0;
            for (res.headers) |header| {
                if (!std.ascii.eqlIgnoreCase(header.name, "content-length")) continue;
                lengths += 1;
                try expectEqualStrings("1234", header.value);
            }
            try expectEqual(@as(usize, 1), lengths);
        }
    }.run);
}

test "pipeline: the connection serves another request after HEAD" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const keep: []const zx.testing.Header = &.{.{ .name = "Connection", .value = "keep-alive" }};
            for ([_][]const u8{ "/nav/a", "/pipeline/streamed" }) |path| {
                var stream = try h.connect();
                defer stream.close(io);
                // A body sent after these headers would be read as the next response.
                const head = try arena.print("HEAD {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{path});
                var writer = stream.writer(io, &.{});
                try writer.interface.writeAll(head);
                try writer.interface.flush();
                var buf: [4096]u8 = undefined;
                var reader = stream.reader(io, &buf);
                while (true) {
                    const line = try reader.interface.takeDelimiterInclusive('\n');
                    if (std.mem.eql(u8, line, "\r\n")) break;
                }
                const next = try h.fetch(arena, .{ .path = "/assets/routed/other.txt", .headers = keep, .stream = &stream });
                try expectEqual(@as(u16, 200), next.status);
                try expectEqualStrings("route", next.body);
            }
        }
    }.run);
}

test "pipeline: a streamed route sends each write right away" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            var stream = try h.connect();
            defer stream.close(io);
            var writer = stream.writer(io, &.{});
            try writer.interface.writeAll("GET /streamed HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
            try writer.interface.flush();
            var buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &buffer);
            var seen: std.ArrayList(u8) = .empty;
            for ([_][]const u8{ "one", "two", "three" }) |part| {
                while (std.mem.find(u8, seen.items, part) == null) {
                    const byte = try reader.interface.takeByte();
                    try seen.append(arena, std.ascii.toLower(byte));
                }
                streamed.gate.post(io);
            }
            // The third post is one more than the route takes.
            streamed.gate.waitUncancelable(io);
            try expect(std.mem.find(u8, seen.items, "content-type: text/event-stream") != null);
            try expect(std.mem.find(u8, seen.items, "content-length") == null);
        }
    }.run);
}

test "pipeline: a streamed route that fails" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            // Nothing was sent yet, so there is still time for an error page.
            const failed = try h.fetch(arena, .{ .path = "/streamed?fail=1" });
            try expectEqual(@as(u16, 500), failed.status);
            try expect(std.mem.find(u8, failed.body, "never sent") == null);
            const cut = try h.fetch(arena, .{ .path = "/streamed?cut=1" });
            try expectEqual(@as(u16, 200), cut.status);
            try expect(std.mem.find(u8, cut.raw, "one") != null);
            try expect(!std.mem.endsWith(u8, cut.raw, "0\r\n\r\n"));
            const whole = try h.fetch(arena, .{ .path = "/streamed?whole=1" });
            try expect(std.mem.find(u8, whole.body, "whole") != null);
        }
    }.run);
}

fn forEachBackend(comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "static/assets/routed");
    try tmp.dir.writeFile(io, .{ .sub_path = "static/assets/routed/file.txt", .data = "file" });
    const static_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/static", .{tmp.sub_path});
    defer allocator.free(static_dir);

    inline for (backends) |backend| {
        run(backend, static_dir, body) catch |err| {
            std.debug.print("backend={s} failed: {s}\n", .{ backend.name, @errorName(err) });
            return err;
        };
    }
}

fn run(backend: Backend, static_dir: []const u8, comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    var harness = try Harness.start(backend, allocator, io, .{ .static_dir = static_dir });
    defer harness.stop();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try body(&harness, arena_state.allocator());
}
