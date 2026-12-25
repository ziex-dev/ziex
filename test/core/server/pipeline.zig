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

test "pipeline: referrer comes from the Referer header" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .path = "/pipeline/referrer", .headers = &.{.{ .name = "Referer", .value = "http://localhost/from" }} });
            try expectEqualStrings("http://localhost/from", res.body);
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
