const std = @import("std");
const zx = @import("zx");
const app = @import("app");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Allocator = std.mem.Allocator;
const Backend = zx.testing.Backend;
const Harness = zx.testing.Harness;
const Header = zx.testing.Header;
const FetchResult = zx.testing.FetchResult;
const zxon = zx.util.zxon;
const handlers = zx.server.handlers;

const events = app.pages.events;
const actions = app.pages.actions;

const backends = @import("../backends.zig").all;

// ----- Events ----- //

test "event > stateless handler" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/events", idStr(arena, events.onPing), try eventBody(arena, "hello", &.{}));
            try expectEqual(@as(u16, 204), res.status);
            try expectEqualStrings("", res.body);
            try expectEqual(@as(u32, 1), events.calls.ping);
            try expectEqualStrings("hello", events.calls.lastValue().?);
        }
    }.run);
}

test "event > null value" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/events", idStr(arena, events.onPing), try eventBody(arena, null, &.{}));
            try expectEqual(@as(u16, 204), res.status);
            try expectEqual(@as(u32, 1), events.calls.ping);
            try expectEqual(@as(?[]const u8, null), events.calls.lastValue());
        }
    }.run);
}

test "event > typed data" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const key: zx.event.Keyboard = .{ .key = "Enter" };
            const res = try postJson(h, arena, "/events", idStr(arena, events.onKey), try domBody(arena, .keydown, key, &.{}));
            try expectEqual(@as(u16, 204), res.status);
            try expectEqualStrings("Enter", events.calls.lastValue().?);
            try expect(events.calls.last_kind.? == .keydown);

            // Any other event name arrives as `custom`.
            _ = try postJson(h, arena, "/events", idStr(arena, events.onKey), try domBody(arena, .{ .custom = "my-key" }, key, &.{}));
            try expect(events.calls.last_kind.? == .custom);

            const moved = try postJson(h, arena, "/events", idStr(arena, events.onMove), try domBody(arena, .pointermove, struct { x: i32, y: i32 }{ .x = 2, .y = 3 }, &.{"0"}));
            try expectEqual(@as(u16, 200), moved.status);
            try expectChanges(arena, moved.body, &.{.{ 0, "5" }});
        }
    }.run);
}

test "event > stateful round-trip" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/events", idStr(arena, events.onInc), try eventBody(arena, null, &.{ "41", "\"initial\"" }));
            try expectEqual(@as(u16, 200), res.status);
            try expectContentType(res, "application/json");
            try expectChanges(arena, res.body, &.{.{ 0, "42" }});
            try expectEqual(@as(u32, 1), events.calls.inc);
        }
    }.run);
}

test "event > header id selects sibling" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const states = &.{ "41", "\"initial\"" };

            const dec = try postJson(h, arena, "/events", idStr(arena, events.onDec), try eventBody(arena, null, states));
            try expectEqual(@as(u16, 200), dec.status);
            try expectChanges(arena, dec.body, &.{.{ 0, "40" }});
            try expectEqual(@as(u32, 0), events.calls.inc);
            try expectEqual(@as(u32, 1), events.calls.dec);

            const inc = try postJson(h, arena, "/events", idStr(arena, events.onInc), try eventBody(arena, null, states));
            try expectEqual(@as(u16, 200), inc.status);
            try expectChanges(arena, inc.body, &.{.{ 0, "42" }});
            try expectEqual(@as(u32, 1), events.calls.inc);
            try expectEqual(@as(u32, 1), events.calls.dec);
        }
    }.run);
}

test "event > replies with changed states only" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/events", idStr(arena, events.onLabel), try eventBody(arena, "typed", &.{ "7", "\"initial\"" }));
            try expectEqual(@as(u16, 200), res.status);
            try expectChanges(arena, res.body, &.{.{ 1, "\"typed\"" }});
            try expectEqual(@as(u32, 1), events.calls.label);
            try expectEqualStrings("typed", events.calls.lastValue().?);
        }
    }.run);
}

test "event > setting the same value is no change" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/events", idStr(arena, events.onLabel), try eventBody(arena, "initial", &.{ "7", "\"initial\"" }));
            try expectEqual(@as(u16, 204), res.status);
            try expectEqualStrings("", res.body);
            try expectEqual(@as(u32, 1), events.calls.label);
        }
    }.run);
}

test "event > a setter replies without being sent the value" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const id = idStr(arena, events.onSetter);
            const set = try postJson(h, arena, "/events", id, try eventBody(arena, "new", &.{ "4", "null", "0" }));
            try expectChanges(arena, set.body, &.{ .{ 1, "\"new\"" }, .{ 2, "5" } });
            const kept = try postJson(h, arena, "/events", id, try eventBody(arena, "none", &.{ "4", "null", "0" }));
            try expectChanges(arena, kept.body, &.{.{ 2, "5" }});
        }
    }.run);
}

test "event > repeated dispatch" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            var count: i32 = 0;
            for (1..4) |expected| {
                const states = &.{ try arena.print("{d}", .{count}), "\"initial\"" };
                const res = try postJson(h, arena, "/events", idStr(arena, events.onInc), try eventBody(arena, null, states));
                try expectEqual(@as(u16, 200), res.status);
                const changes = try zxon.parse([]const zx.EventHandler.StateChange, arena, res.body, .{});
                count = try zxon.parse(i32, arena, changes[0].value.bytes, .{});
                try expectEqual(@as(i32, @intCast(expected)), count);
            }
            try expectEqual(@as(u32, 3), events.calls.inc);
        }
    }.run);
}

test "event > unknown id 404" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/events", &handlers.idString(thisBuild(0x123)), try eventBody(arena, null, &.{}));
            try expectEqual(@as(u16, 404), res.status);
            try expectEqualStrings("No server action or event registered under this id", res.body);
            try expectNoEventCalls();
        }
    }.run);
}

test "event > id of another build or format is stale" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_][]const u8{ try otherBuildId(arena, events.onPing), "1234567", "not-a-number", "" }) |id| {
                const res = try postJson(h, arena, "/events", id, try eventBody(arena, null, &.{}));
                try expectEqual(@as(u16, 409), res.status);
                try expectEqualStrings("", res.body);
            }
            try expectNoEventCalls();
        }
    }.run);
}

test "event > bad body 404" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const id = idStr(arena, events.onPing);

            const empty = try postJson(h, arena, "/events", id, "");
            try expectEqual(@as(u16, 404), empty.status);

            const garbage = try postJson(h, arena, "/events", id, "{not zxon");
            try expectEqual(@as(u16, 404), garbage.status);

            try expectNoEventCalls();
        }
    }.run);
}

test "event > ids dispatch from any page route" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const id = idStr(arena, events.onPing);

            const other_page = try postJson(h, arena, "/actions", id, try eventBody(arena, null, &.{}));
            try expectEqual(@as(u16, 204), other_page.status);
            try expectEqual(@as(u32, 1), events.calls.ping);

            const other_route = try postJson(h, arena, "/events/other", id, try eventBody(arena, null, &.{}));
            try expectEqual(@as(u16, 204), other_route.status);
            try expectEqual(@as(u32, 2), events.calls.ping);
        }
    }.run);
}

test "event > request and response" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const headers: []const Header = &.{.{ .name = "Cookie", .value = "visitor=ada" }};
            const body = try eventBody(arena, null, &.{"\"\""});
            const res = try postWith(h, arena, "/events/other", idStr(arena, events.onVisitor), headers, body);
            try expectEqual(@as(u16, 200), res.status);
            try expectChanges(arena, res.body, &.{.{ 0, "\"ada\"" }});
            try expectEqualStrings("/events/other", res.header("x-path").?);

            const key: zx.event.Keyboard = .{ .key = "a" };
            const typed = try postWith(h, arena, "/events", idStr(arena, events.onVisitorKey), headers, try domBody(arena, .keydown, key, &.{"\"\""}));
            try expectChanges(arena, typed.body, &.{.{ 0, "\"ada\"" }});
        }
    }.run);
}

test "event > handler re-exported from a .zig file" {
    // Bound through its original module, it resolves to the re-export's id.
    comptime std.debug.assert(zx.server.handlers.id(events.shared.onShared) == zx.server.handlers.id(events.onShared));

    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/events", idStr(arena, events.shared.onShared), try eventBody(arena, null, &.{}));
            try expectEqual(@as(u16, 204), res.status);
            try expectEqual(@as(u32, 1), events.shared.calls);
        }
    }.run);
}

test "id > wire format" {
    const id = handlers.idString(thisBuild(0xdeadbeef));
    try expectEqualStrings(handlers.build_hex ++ "-deadbeef", &id);
    try expectEqual(@as(?u32, 0xdeadbeef), handlers.parseId(&id));
    const malformed = [_][]const u8{
        "",
        "3735928559",
        handlers.build_hex ++ "-DEADBEEF",
        handlers.build_hex ++ "_deadbeef",
        handlers.build_hex ++ "-deadbee",
        handlers.build_hex ++ "-+eadbeef",
        handlers.build_hex ++ "-deadbeef0",
    };
    for (malformed) |wire| try expectEqual(@as(?u32, null), handlers.parseId(wire));
}

test "registry > kind by signature" {
    const Upload = struct { name: []const u8, subscribe: bool, age: ?i32 };
    const Ctx = struct { io: std.Io, allocator: Allocator };

    try expectEqual(handlers.Kind.event, handlers.kind(fn (*zx.server.Event) void).?);
    try expectEqual(handlers.Kind.event, handlers.kind(fn (*zx.server.Event, *zx.State(i32)) void).?);
    try expectEqual(handlers.Kind.event, handlers.kind(fn (zx.server.Event, u32) void).?);
    try expectEqual(handlers.Kind.event, handlers.kind(fn (zx.server.Event.Keyboard) void).?);
    try expectEqual(handlers.Kind.event, handlers.kind(fn (*zx.server.Event.Of(struct { x: i32 }), *zx.State(i32)) void).?);
    try expectEqual(handlers.Kind.action, handlers.kind(fn (*zx.server.Action) void).?);
    try expectEqual(handlers.Kind.action, handlers.kind(fn (Upload) void).?);
    try expectEqual(handlers.Kind.action, handlers.kind(fn (Upload, *zx.State(i32)) void).?);
    try expectEqual(handlers.Kind.action, handlers.kind(fn (Upload, zx.States(struct { n: i32 = 0 })) void).?);

    // Client handlers, components and non-form structs are not endpoints.
    try expectEqual(@as(?handlers.Kind, null), handlers.kind(fn (*zx.client.Event) void));
    try expectEqual(@as(?handlers.Kind, null), handlers.kind(fn (zx.client.Event.Keyboard) void));
    try expectEqual(@as(?handlers.Kind, null), handlers.kind(fn (*zx.server.Action) zx.Component));
    try expectEqual(@as(?handlers.Kind, null), handlers.kind(fn (zx.Page) void));
    try expectEqual(@as(?handlers.Kind, null), handlers.kind(fn (Ctx) void));
    try expectEqual(@as(?handlers.Kind, null), handlers.kind(fn (struct {}) void));
    // Only states may follow form data: a plain value there is a client handler.
    try expectEqual(@as(?handlers.Kind, null), handlers.kind(fn (Upload, u32) void));
}

test "registry > lookup by kind and id" {
    try expect(handlers.action(handlers.key(actions.onProfile)) != null);
    try expect(handlers.event(handlers.key(actions.onProfile)) == null);
    try expect(handlers.event(handlers.key(events.onInc)) != null);
    try expect(handlers.action(0) == null and handlers.event(0) == null);
}

test "registry > ids follow the shape of args, not their type names" {
    const a = struct {
        const Kind = enum { search, page };
        const Control = struct { kind: Kind, column: usize = 0 };
    };
    const b = struct {
        const Other = enum { search, page };
        const Named = struct { kind: Other, column: usize = 1 };
        const Fewer = struct { kind: enum { search }, column: usize };
        const Node = struct { label: []const u8, children: []const @This() };
    };
    try expectEqualStrings(handlers.shape(a.Control), handlers.shape(b.Named));
    try expectEqualStrings(handlers.shape(zx.States(struct { c: ?a.Control = null })), handlers.shape(zx.States(struct { c: ?b.Named = null })));
    try expect(!std.mem.eql(u8, handlers.shape(a.Control), handlers.shape(b.Fewer)));
    try expect(!std.mem.eql(u8, handlers.shape(*zx.State(u32)), handlers.shape(u32)));
    try expect(!std.mem.eql(u8, handlers.shape(*zx.State(u32)), handlers.shape(zx.State(u32).Setter)));
    // A type inside itself ends there.
    try expectEqualStrings("struct{label:[]u8,children:[]^0,}", handlers.shape(b.Node));
}

test "event > no header renders page" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const get = try h.fetch(arena, .{ .path = "/events" });
            try expectEqual(@as(u16, 200), get.status);
            try expect(std.mem.find(u8, get.body, "<button") != null);

            const post = try h.fetch(arena, .{
                .method = .POST,
                .path = "/events",
                .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
                .payload = try eventBody(arena, "ignored", &.{}),
            });
            try expectEqual(@as(u16, 200), post.status);
            try expect(std.mem.find(u8, post.body, "<button") != null);

            try expectNoEventCalls();
        }
    }.run);
}

// ----- Actions ----- //

test "action > forms carry id" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try h.fetch(arena, .{ .path = "/actions" });
            try expectEqual(@as(u16, 200), res.status);
            try expect(std.mem.find(u8, res.body, "method=\"post\" enctype=\"multipart/form-data\"") != null);
            inline for (.{ actions.onProfile, actions.onGreet, actions.onAdd, actions.onDirect }) |s| {
                const needle = try arena.print("name=\"__$handler-id\" value=\"{s}\"", .{idStr(arena, s)});
                if (std.mem.find(u8, res.body, needle) == null) {
                    std.debug.print("missing `{s}` in:\n{s}\n", .{ needle, res.body });
                    return error.MissingActionId;
                }
            }
            try expectNoActionCalls();
        }
    }.run);
}

test "action > native multipart" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postMultipart(h, arena, "/actions", null, &.{
                .{ "__$handler-id", idStr(arena, actions.onProfile) },
                .{ "name", "Ada Lovelace" },
                .{ "age", "36" },
                .{ "subscribe", "on" },
                .{ "nickname", "ada" },
            });
            try expectEqual(@as(u16, 200), res.status);
            try expect(std.mem.find(u8, res.body, "<form") != null);
            try expectEqual(@as(u32, 1), actions.calls.profile);
            try expectEqualStrings("Ada Lovelace", actions.calls.name());
            try expectEqual(@as(i32, 36), actions.calls.age);
            try expect(actions.calls.subscribe);
            try expectEqualStrings("ada", actions.calls.nickname().?);
        }
    }.run);
}

test "action > native urlencoded" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const body = try arena.print("__%24handler-id={s}&name=Grace+Hopper&age=85", .{idStr(arena, actions.onProfile)});
            const res = try h.fetch(arena, .{
                .method = .POST,
                .path = "/actions",
                .headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
                .payload = body,
            });
            try expectEqual(@as(u16, 200), res.status);
            try expect(std.mem.find(u8, res.body, "<form") != null);
            try expectEqual(@as(u32, 1), actions.calls.profile);
            try expectEqualStrings("Grace Hopper", actions.calls.name());
            try expectEqual(@as(i32, 85), actions.calls.age);
            try expect(!actions.calls.subscribe);
            try expectEqual(@as(?[]const u8, null), actions.calls.nickname());
        }
    }.run);
}

test "action > direct typed attribute" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postMultipart(h, arena, "/actions", null, &.{
                .{ "__$handler-id", idStr(arena, actions.onDirect) },
                .{ "name", "Linus" },
                .{ "age", "21" },
            });
            try expectEqual(@as(u16, 200), res.status);
            try expectEqual(@as(u32, 1), actions.calls.direct);
            try expectEqual(@as(u32, 0), actions.calls.profile);
            try expectEqualStrings("Linus", actions.calls.name());
            try expectEqual(@as(i32, 21), actions.calls.age);
        }
    }.run);
}

test "action > progressive form data with a bound state" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postMultipart(h, arena, "/actions", idStr(arena, actions.onGreet), &.{
                .{ "name", "Ada" },
                .{ "__$states", try statesJson(arena, &.{"\"Please log in\""}) },
            });
            try expectEqual(@as(u16, 200), res.status);
            try expectContentType(res, "application/json");
            try expectChanges(arena, res.body, &.{.{ 0, "\"Hello, Ada!\"" }});
            try expectEqual(@as(u32, 1), actions.calls.greet);
        }
    }.run);
}

test "action > progressive bound state" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postMultipart(h, arena, "/actions", idStr(arena, actions.onAdd), &.{
                .{ "amount", "5" },
                .{ "__$states", try statesJson(arena, &.{"10"}) },
            });
            try expectEqual(@as(u16, 200), res.status);
            try expectChanges(arena, res.body, &.{.{ 0, "15" }});
            try expectEqual(@as(u32, 1), actions.calls.add);
        }
    }.run);
}

test "action > progressive stateless" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postMultipart(h, arena, "/actions", idStr(arena, actions.onProfile), &.{
                .{ "name", "Ada" },
                .{ "age", "36" },
            });
            try expectEqual(@as(u16, 204), res.status);
            try expectEqualStrings("", res.body);
            try expectEqual(@as(u32, 1), actions.calls.profile);
            try expectEqualStrings("Ada", actions.calls.name());
        }
    }.run);
}

test "action > header beats a stale form field" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postMultipart(h, arena, "/actions", idStr(arena, actions.onProfile), &.{
                .{ "__$handler-id", idStr(arena, actions.onGreet) },
                .{ "name", "Ada" },
            });
            try expectEqual(@as(u16, 204), res.status);
            try expectEqual(@as(u32, 1), actions.calls.profile);
            try expectEqual(@as(u32, 0), actions.calls.greet);
        }
    }.run);
}

test "action > unknown id 404" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const unknown = &handlers.idString(thisBuild(0x123));
            const native = try postMultipart(h, arena, "/actions", null, &.{.{ "__$handler-id", unknown }});
            try expectEqual(@as(u16, 404), native.status);
            try expectEqualStrings("No server action or event registered under this id", native.body);

            const progressive = try postMultipart(h, arena, "/actions", unknown, &.{.{ "name", "x" }});
            try expectEqual(@as(u16, 404), progressive.status);

            try expectNoActionCalls();
        }
    }.run);
}

test "action > states in a JSON body" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postJson(h, arena, "/actions", idStr(arena, actions.onDouble), "[21]");
            try expectEqual(@as(u16, 200), res.status);
            try expectChanges(arena, res.body, &.{.{ 0, "42" }});
            try expectEqual(@as(u32, 1), actions.calls.double);
        }
    }.run);
}

test "action > no POST in the page's methods" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            // A post that names no handler is still not the page's.
            const plain = try postMultipart(h, arena, "/actions", null, &.{.{ "name", "Ada" }});
            try expectEqual(@as(u16, 404), plain.status);
            try expectNoActionCalls();

            const event = try postJson(h, arena, "/actions", idStr(arena, events.onPing), try eventBody(arena, null, &.{}));
            try expectEqual(@as(u16, 204), event.status);
        }
    }.run);
}

test "action > runs behind the page's proxies" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const path = "/actions/guarded";
            const id = idStr(arena, actions.onProfile);
            const native = try postMultipart(h, arena, path, null, &.{ .{ "__$handler-id", id }, .{ "name", "Ada" } });
            try expectEqual(@as(u16, 401), native.status);
            const progressive = try postMultipart(h, arena, path, id, &.{.{ "name", "Ada" }});
            try expectEqual(@as(u16, 401), progressive.status);
            try expectNoActionCalls();

            const cookie: []const Header = &.{.{ .name = "Cookie", .value = "visitor=ada" }};
            const event = try postWith(h, arena, path, idStr(arena, events.onPing), cookie, try eventBody(arena, null, &.{}));
            try expectEqual(@as(u16, 204), event.status);

            const route = try postMultipart(h, arena, path, null, &.{.{ "name", "Ada" }});
            try expectEqualStrings("route", route.body);
        }
    }.run);
}

test "action > stale native post redirects to the page" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            for ([_][]const u8{ try otherBuildId(arena, actions.onProfile), "abc" }) |id| {
                const res = try postMultipart(h, arena, "/actions", null, &.{ .{ "__$handler-id", id }, .{ "name", "Ada" } });
                try expectEqual(@as(u16, 303), res.status);
                try expectEqualStrings("/actions", res.header("location").?);
            }
            try expectNoActionCalls();
        }
    }.run);
}

test "action > stale progressive post is a conflict" {
    try forEachBackend(struct {
        fn run(h: *Harness, arena: Allocator) !void {
            const res = try postMultipart(h, arena, "/actions", try otherBuildId(arena, actions.onGreet), &.{.{ "name", "Ada" }});
            try expectEqual(@as(u16, 409), res.status);
            try expectNoActionCalls();
        }
    }.run);
}

// ----- Helpers ----- //

fn forEachBackend(comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    inline for (backends) |backend| {
        runOn(backend, body) catch |err| {
            std.debug.print("backend={s} failed: {s}\n", .{ backend.name, @errorName(err) });
            return err;
        };
    }
}

fn runOn(backend: Backend, comptime body: *const fn (*Harness, Allocator) anyerror!void) !void {
    var harness = try Harness.start(backend, allocator, io, .{
        .workers = .{ .count = 1, .min_connections = 1, .max_connections = 2 },
        .thread_pool = .{ .count = 1 },
    });
    defer harness.stop();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    events.calls.reset();
    actions.calls.reset();
    events.shared.calls = 0;
    try body(&harness, arena_state.allocator());
}

/// The wire id the runtime sends for `handler`.
fn idStr(arena: Allocator, comptime handler: anytype) []const u8 {
    return arena.dupe(u8, &handlers.idString(comptime handlers.id(handler))) catch @panic("OOM");
}

/// An id of this build for `key`.
fn thisBuild(key: u32) u64 {
    return (@as(u64, handlers.build_id) << 32) | key;
}

/// `handler`'s id as a page from another build sends it.
fn otherBuildId(arena: Allocator, comptime handler: anytype) ![]const u8 {
    return arena.print("{x:0>8}-{x:0>8}", .{ handlers.build_id +% 1, comptime handlers.key(handler) });
}

fn raws(arena: Allocator, states: []const []const u8) ![]const zxon.Raw {
    const out = try arena.alloc(zxon.Raw, states.len);
    for (states, out) |s, *raw| raw.* = .{ .bytes = s };
    return out;
}

fn eventBody(arena: Allocator, value: ?[]const u8, states: []const []const u8) ![]const u8 {
    return domBody(arena, .click, zx.server.Event.Dom{ .value = value }, states);
}

// `dom` as the browser encodes an event's properties: positionally, so any same-shaped struct works.
fn domBody(arena: Allocator, kind: zx.event.Kind, dom: anytype, states: []const []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try zxon.serialize(zx.EventHandler.Payload(@TypeOf(dom)){ .kind = kind, .dom = dom, .states = try raws(arena, states) }, &aw.writer, .{});
    return aw.written();
}

fn statesJson(arena: Allocator, states: []const []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try zxon.serialize(try raws(arena, states), &aw.writer, .{});
    return aw.written();
}

fn postJson(h: *Harness, arena: Allocator, path: []const u8, handler_id: []const u8, body: []const u8) !FetchResult {
    return postWith(h, arena, path, handler_id, &.{}, body);
}

fn postWith(h: *Harness, arena: Allocator, path: []const u8, handler_id: []const u8, headers: []const Header, body: []const u8) !FetchResult {
    const own: []const Header = &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "handler-id", .value = handler_id },
    };
    return h.fetch(arena, .{
        .method = .POST,
        .path = path,
        .headers = try std.mem.concat(arena, Header, &.{ own, headers }),
        .payload = body,
    });
}

const boundary = "----ziex-test-boundary";

/// POSTs a multipart form; `action_header` mirrors the browser's `handler-id` header.
fn postMultipart(h: *Harness, arena: Allocator, path: []const u8, action_header: ?[]const u8, fields: []const [2][]const u8) !FetchResult {
    var aw: std.Io.Writer.Allocating = .init(arena);
    for (fields) |f| {
        try aw.writer.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ boundary, f[0], f[1] });
    }
    try aw.writer.print("--{s}--\r\n", .{boundary});

    var headers: std.ArrayList(Header) = .empty;
    try headers.append(arena, .{ .name = "Content-Type", .value = "multipart/form-data; boundary=" ++ boundary });
    if (action_header) |id| try headers.append(arena, .{ .name = "handler-id", .value = id });

    return h.fetch(arena, .{
        .method = .POST,
        .path = path,
        .headers = headers.items,
        .payload = aw.written(),
    });
}

/// Expects a reply of `[index, value]` state changes.
fn expectChanges(arena: Allocator, body: []const u8, expected: []const struct { u32, []const u8 }) !void {
    const actual = zxon.parse([]const zx.EventHandler.StateChange, arena, body, .{}) catch |err| {
        std.debug.print("unparsable changes body: `{s}`\n", .{body});
        return err;
    };
    try expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| {
        try expectEqual(e[0], a.index);
        try expectEqualStrings(e[1], a.value.bytes);
    }
}

fn expectContentType(res: FetchResult, expected: []const u8) !void {
    const ct = res.header("content-type") orelse return error.MissingContentType;
    try expect(std.mem.find(u8, ct, expected) != null);
}

fn expectNoEventCalls() !void {
    try expectEqual(@as(u32, 0), events.calls.ping);
    try expectEqual(@as(u32, 0), events.calls.inc);
    try expectEqual(@as(u32, 0), events.calls.dec);
    try expectEqual(@as(u32, 0), events.calls.label);
}

fn expectNoActionCalls() !void {
    try expectEqual(@as(u32, 0), actions.calls.profile);
    try expectEqual(@as(u32, 0), actions.calls.greet);
    try expectEqual(@as(u32, 0), actions.calls.add);
    try expectEqual(@as(u32, 0), actions.calls.direct);
    try expectEqual(@as(u32, 0), actions.calls.double);
}

test "event kind > names parse to tags, others to custom" {
    const Kind = zx.event.Kind;
    try expect(Kind.parse("keydown") == .keydown);
    try expectEqualStrings("my-event", Kind.parse("my-event").custom);
    try expectEqualStrings("keydown", Kind.parse("keydown").name());
    try expectEqualStrings("my-event", Kind.parse("my-event").name());
    try expect(zx.event.Interface(.keydown) == zx.event.Keyboard);
    try expect(zx.event.Interface(.custom) == zx.event.Base);
}

test "event property name > camelCase, acronyms from the map" {
    try expectEqualStrings("clientX", zx.event.propertyName("client_x"));
    try expectEqualStrings("hasUAVisualTransition", zx.event.propertyName("has_ua_visual_transition"));
    try expectEqualStrings("newURL", zx.event.propertyName("new_url"));
    // Fields of a custom `Event.Of(T)` work too.
    try expectEqualStrings("offsetLeft", zx.event.propertyName("offset_left"));
    try expectEqualStrings("key", zx.event.propertyName("key"));
}
