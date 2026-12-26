const std = @import("std");
const zx = @import("zx");

const io = std.testing.io;
const gpa = std.testing.allocator;
const Allocator = std.mem.Allocator;
const Backend = zx.testing.Backend;
const Harness = zx.testing.Harness;
const ServerApp = zx.server.App;
const Schema = zx.Route.Schema;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const json_type = [_]zx.testing.Header{.{ .name = "Content-Type", .value = "application/json" }};

const backends = @import("backends.zig").all;

test "schema > body is typed and the value's type picks the status" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .method = .POST, .path = "/schema", .headers = &json_type, .payload = "{\"name\":\"ada\"}" });
            try expectEqual(201, res.status);
            try expectEqualStrings("{\"id\":18,\"name\":\"ada\"}", res.body);
            try expect(std.mem.find(u8, res.header("content-type").?, "application/json") != null);
            try expectEqualStrings("plain", res.header("x-route").?);
        }
    }.run);
}

test "schema > a named response picks between statuses sharing a type" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            var res = try h.fetch(arena, .{ .method = .POST, .path = "/schema", .headers = &json_type, .payload = "{\"name\":\"taken\"}" });
            try expectEqual(409, res.status);
            try expectEqualStrings("{\"message\":\"name taken\"}", res.body);

            res = try h.fetch(arena, .{ .method = .DELETE, .path = "/schema?missing" });
            try expectEqual(404, res.status);
            try expectEqualStrings("{\"message\":\"no such user\"}", res.body);
        }
    }.run);
}

test "schema > a single response type is sent as 200" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .method = .PATCH, .path = "/schema" });
            try expectEqual(200, res.status);
            try expectEqualStrings("[{\"id\":1,\"name\":\"ada\"}]", res.body);
        }
    }.run);
}

test "schema > a void response has no body" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .method = .DELETE, .path = "/schema" });
            try expectEqual(204, res.status);
            try expectEqualStrings("", res.body);
        }
    }.run);
}

test "schema > a bad body is passed to the handler" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_]struct { []const u8, []const u8, u16 }{
                .{ "", "MissingBody", 400 },
                .{ " ", "MalformedBody", 400 },
                .{ "{\"name\":", "MalformedBody", 400 },
                .{ "{name:1}", "MalformedBody", 400 },
                .{ "{}", "InvalidBody", 422 },
                .{ "{\"name\":1}", "InvalidBody", 422 },
                .{ "{\"name\":\"ada\",\"extra\":1}", "InvalidBody", 422 },
                .{ "{\"name\":\"ada\",\"age\":300}", "InvalidBody", 422 },
            }) |case| {
                const res = try h.fetch(arena, .{ .method = .POST, .path = "/schema", .headers = &json_type, .payload = case[0] });
                try expectEqual(case[2], res.status);
                try expectEqualStrings(case[1], res.body);
            }
        }
    }.run);
}

test "schema > an uncaught request error is sent with its status" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const text_type = [_]zx.testing.Header{.{ .name = "Content-Type", .value = "text/plain" }};
            for ([_]struct { []const zx.testing.Header, []const u8, u16 }{
                .{ &json_type, "", 400 },
                .{ &json_type, "{", 400 },
                .{ &json_type, "{}", 422 },
                .{ &text_type, "{}", 415 },
                .{ &.{}, "{}", 415 },
            }) |case| {
                const res = try h.fetch(arena, .{ .method = .PUT, .path = "/schema", .headers = case[0], .payload = case[1] });
                try expectEqual(case[2], res.status);
            }
        }
    }.run);
    try expectEqual(.bad_request, zx.http.errorStatus(error.MissingQueryParam));
    try expectEqual(.internal_server_error, zx.http.errorStatus(error.MissingField));
}

test "schema > body takes the JSON parse options" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .method = .PUT, .path = "/schema", .headers = &json_type, .payload = "{\"name\":\"ada\",\"extra\":1}" });
            try expectEqual(200, res.status);
            try expectEqualStrings("{\"name\":\"ada\",\"age\":18}", res.body);
        }
    }.run);
}

test "schema > response takes the JSON stringify options" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .path = "/schema?upsert=true" });
            try expectEqual(200, res.status);
            try expect(std.mem.find(u8, res.body, "\"tag\"") == null);
        }
    }.run);
}

test "schema > body needs a JSON content type" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const payload = "{\"name\":\"ada\"}";
            for ([_]struct { []const u8, u16, []const u8 }{
                .{ "application/json; charset=utf-8", 201, "" },
                .{ "Application/JSON", 201, "" },
                .{ "application/merge-patch+json", 201, "" },
                .{ "model/gltf+json", 201, "" },
                .{ "text/json", 201, "" },
                .{ "text/plain", 415, "UnsupportedMediaType" },
                .{ "application/jsonp", 415, "UnsupportedMediaType" },
                .{ "", 415, "MissingContentType" },
            }) |case| {
                const res = try h.fetch(arena, .{ .method = .POST, .path = "/schema", .headers = &.{.{ .name = "Content-Type", .value = case[0] }}, .payload = payload });
                try expectEqual(case[1], res.status);
                if (case[1] == 415) try expectEqualStrings(case[2], res.body);
            }

            var res = try h.fetch(arena, .{ .method = .POST, .path = "/schema", .payload = payload });
            try expectEqual(415, res.status);
            try expectEqualStrings("MissingContentType", res.body);

            res = try h.fetch(arena, .{ .method = .POST, .path = "/schema" });
            try expectEqual(400, res.status);
            try expectEqualStrings("MissingBody", res.body);
        }
    }.run);
}

test "schema > query parses types, defaults and optionals" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_]struct { []const u8, u16, []const u8 }{
                .{ "/schema?upsert=true", 200, "{\"upsert\":true,\"page\":1,\"sort\":\"name\"}" },
                .{ "/schema?upsert=0&page=7&tag=a%20b&sort=id", 200, "{\"upsert\":false,\"page\":7,\"tag\":\"a b\",\"sort\":\"id\"}" },
                .{ "/schema", 400, "MissingQueryParam" },
                .{ "/schema?upsert=true&page=abc", 400, "InvalidQueryParam" },
            }) |case| {
                const res = try h.fetch(arena, .{ .path = case[0] });
                try expectEqual(case[1], res.status);
                try expectEqualStrings(case[2], res.body);
            }
        }
    }.run);
}

const App = struct { port: u16 };
const State = struct { count: i32 };
const Empty = Schema(.{});
var seen: struct { port: u16, count: i32, method: zx.server.Request.Method } = undefined;

test "schema > found in any slot; app and state keep their order" {
    const Shapes = struct {
        pub fn GET(_: zx.Route, app: *const App) void {
            seen.port = app.port;
        }
        pub fn POST(_: zx.Route, schema: Empty, app: App, state: State) void {
            seen = .{ .port = app.port, .count = state.count, .method = schema.route.request.method };
        }
        pub fn PUT(_: zx.Route, app: App, schema: Empty, state: State) !void {
            seen = .{ .port = app.port, .count = state.count, .method = schema.route.request.method };
        }
        pub fn PATCH(_: zx.Route, app: App, state: State, schema: Empty) void {
            seen = .{ .port = app.port, .count = state.count, .method = schema.route.request.method };
        }
        pub fn DELETE(schema: Empty, app: App, state: State) void {
            seen = .{ .port = app.port, .count = state.count, .method = schema.route.request.method };
        }
    };
    const handlers = comptime ServerApp.route(Shapes, null);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const req: zx.server.Request = .init(.{ .url = "/", .method = .PATCH, .arena = arena.allocator() });
    const res: zx.server.Response = .init(.{ .arena = arena.allocator() });
    const route: zx.Route = .init(req, res, arena.allocator(), io);
    const app: App = .{ .port = 5588 };
    const state: State = .{ .count = 42 };

    for ([_]ServerApp.RouteHandler{ handlers.post.?, handlers.put.?, handlers.patch.?, handlers.delete.? }) |handler| {
        seen = .{ .port = 0, .count = 0, .method = .GET };
        try handler(route, &app, &state);
        try expectEqual(5588, seen.port);
        try expectEqual(42, seen.count);
        try expectEqual(.PATCH, seen.method);
    }

    seen.port = 0;
    try handlers.get.?(route, &app, null);
    try expectEqual(5588, seen.port);
}

fn forEachBackend(comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    inline for (backends) |backend| {
        run(backend, body) catch |err| {
            std.debug.print("backend={s} failed: {s}\n", .{ backend.name, @errorName(err) });
            return err;
        };
    }
}

fn run(backend: Backend, comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    var harness = try Harness.start(backend, gpa, io, .{
        .workers = .{ .count = 1, .min_connections = 1, .max_connections = 2 },
        .thread_pool = .{ .count = 1 },
    });
    defer harness.stop();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try body(&harness, arena_state.allocator());
}
