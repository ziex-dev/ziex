const std = @import("std");
const zx = @import("zx");

const Services = zx.App.Server.Devtool.Services;
const PubSub = zx.App.Server.PubSub;
const protocol = zx.util.devtool.services;

const io = std.testing.io;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn send(arena: std.mem.Allocator, request: protocol.Request) !protocol.Response {
    const body = try std.json.Stringify.valueAlloc(arena, request, .{});
    const json = try Services.handle(arena, io, body, null);
    return std.json.parseFromSliceLeaky(protocol.Response, arena, json, .{});
}

test "services > email is caught, kept across restarts and delivered on request" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path});

    var provider: zx.Email.Memory = .init(gpa, io);
    defer provider.deinit();
    const before = zx.email;
    zx.email = provider.email();
    defer zx.email = before;
    Services.start(io, .{ .data_dir = data_dir, .email = true });
    defer Services.stop();

    const sent = try zx.email.send(arena, .{
        .from = .{ .email = "a@example.com", .name = "A" },
        .to = &.{.{ .email = "b@example.com" }},
        .subject = "Hi",
        .html = "<img src=\"cid:logo\">",
        .attachments = &.{.{ .filename = "logo.png", .content = "png", .content_type = "image/png", .content_id = "logo" }},
    });
    try expect(std.mem.startsWith(u8, sent.id.?, "dev-"));
    try expectEqual(0, provider.sent().len);

    const listed = (try send(arena, .{})).state.?;
    try expectEqual(1, listed.emails.len);
    try expectEqualStrings("Hi", listed.emails[0].subject);
    try expectEqual(null, listed.emails[0].html);
    const full = (try send(arena, .{ .op = .email, .id = listed.emails[0].id })).email.?;
    try expectEqualStrings("<img src=\"data:image/png;base64,cG5n\">", full.html.?);
    try expectEqualStrings("\"A\" <a@example.com>", full.from);
    try expect(!full.delivered);

    try expect((try send(arena, .{ .op = .deliver, .on = true })).state.?.deliver);
    _ = try zx.email.send(arena, .{ .from = .{ .email = "a@example.com" }, .to = &.{.{ .email = "b@example.com" }}, .subject = "Real", .text = "x" });
    try expectEqual(1, provider.sent().len);

    Services.start(io, .{ .data_dir = data_dir, .email = true });
    const again = (try send(arena, .{})).state.?;
    try expect(again.deliver);
    try expectEqual(2, again.emails.len);
    try expectEqualStrings("Real", again.emails[0].subject);
    try expect(again.emails[0].delivered);
    try expectEqual(0, (try send(arena, .{ .op = .clear_emails })).state.?.emails.len);
}

test "services > flags can be overridden" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const before = zx.flag;
    zx.flag = .failing;
    defer zx.flag = before;
    Services.start(io, .{ .flag = true });
    defer Services.stop();

    try expect(!zx.flag.value(bool, arena, "new", false, .{}));
    const seen = (try send(arena, .{})).state.?.flags[0];
    try expectEqualStrings("new", seen.key);
    try expectEqualStrings("ProviderNotReady", seen.err.?);

    try expectEqual(null, (try send(arena, .{ .op = .set_flag, .name = "new", .value = "true" })).err);
    try expect(zx.flag.value(bool, arena, "new", false, .{}));
    try expectEqual(2, (try send(arena, .{})).state.?.flags[0].evaluations);

    // Not a boolean, not JSON.
    for ([_][]const u8{ "1", "yes" }) |bad| try expect((try send(arena, .{ .op = .set_flag, .name = "new", .value = bad })).err != null);

    _ = try send(arena, .{ .op = .set_flag, .name = "new" });
    try expect(!zx.flag.value(bool, arena, "new", false, .{}));

    // Set before the app ever asks.
    _ = try send(arena, .{ .op = .set_flag, .name = "ratio", .value = "2" });
    try expectEqual(2.0, zx.flag.value(f64, arena, "ratio", 1, .{}));
}

test "services > cache accesses are counted and entries invalidated" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var fs: zx.Kv.Fs = .{ .io = io, .subdir = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    const before = zx.cache;
    zx.cache = try .init(gpa, io, fs.kv(), .{});
    defer {
        zx.cache.deinit();
        zx.cache = before;
    }
    Services.start(io, .{});
    defer Services.stop();

    const users = zx.cache.scoped(.users);
    try expectEqual(null, try users.get(arena, "1"));
    try users.put("1", "a", .{});
    try expectEqualStrings("a", (try users.get(arena, "1")).?);

    const entry = (try send(arena, .{})).state.?.cache[0];
    try expectEqualStrings("users", entry.namespace);
    try expectEqual(1, entry.hits);
    try expectEqual(1, entry.misses);
    try expectEqual(1, entry.writes);

    try expect((try send(arena, .{ .op = .invalidate, .namespace = "../x", .name = "1" })).err != null);
    try expectEqual(1, (try send(arena, .{ .op = .invalidate, .namespace = "users", .name = "1" })).count.?);
    try expectEqual(null, try users.get(arena, "1"));
    try users.put("2", "b", .{});
    try expectEqual(1, (try send(arena, .{ .op = .invalidate_all })).count.?);
    try expectEqual(null, try users.get(arena, "2"));
}

const Peer = struct {
    last: [64]u8 = undefined,
    len: usize = 0,

    fn write(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *Peer = @ptrCast(@alignCast(ctx));
        @memcpy(self.last[0..text.len], text);
        self.len = text.len;
    }
};

test "services > connections are listed and can be sent to" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    Services.start(io, .{});
    defer Services.stop();

    var peer: Peer = .{};
    var subscriber: PubSub.Subscriber = try .init(gpa, io, &peer, Peer.write);
    Services.opened(&subscriber, "/chat");
    subscriber.subscribe("services-test");
    Services.exchanged(&subscriber, .in, .{ .text = "hello" });
    Services.exchanged(&subscriber, .in, .{ .binary = "\xff\x00" });

    const state = (try send(arena, .{})).state.?;
    try expectEqual(1, state.connections.len);
    try expectEqualStrings("/chat", state.connections[0].path);
    try expectEqualStrings("services-test", state.connections[0].topics[0]);
    try expectEqual(2, state.connections[0].received);
    try expectEqualStrings("hello", state.messages[0].data);
    try expect(state.messages[1].binary);

    try expectEqual(1, (try send(arena, .{ .op = .send, .id = state.connections[0].id, .value = "one" })).count.?);
    try expectEqualStrings("one", peer.last[0..peer.len]);
    try expectEqual(1, (try send(arena, .{ .op = .publish, .name = "services-test", .value = "all" })).count.?);
    try expectEqualStrings("all", peer.last[0..peer.len]);

    Services.closed(&subscriber);
    subscriber.unsubscribeAll();
    try expect((try send(arena, .{ .op = .send, .id = state.connections[0].id, .value = "x" })).err != null);
    try expectEqual(0, (try send(arena, .{})).state.?.connections.len);
}
