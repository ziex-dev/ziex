const std = @import("std");
const zx = @import("zx");

const Data = struct { ticket: u32, name: [12]u8 };
const Command = enum { count, data, wait, locked, publish, close, trap, store, rollback };

var count: u32 = 0;
var lock: std.Io.Mutex = .init;
var inside: u32 = 0;
var overlaps: u32 = 0;

pub fn GET(route: zx.Route) !void {
    if (route.request.query.get("refuse") != null) {
        route.response.setStatus(.forbidden);
        return route.response.text("not you");
    }
    if (route.request.query.get("db") != null) {
        const row = zx.db.get(route.arena, "SELECT name FROM source", .empty) catch |err| return route.response.text(@errorName(err));
        return route.response.text(row.?.text("name"));
    }
    if (route.request.query.get("open")) |url| {
        var db = zx.Db.open(route.arena, route.io, try .parse(url), .{}) catch |err| return route.response.text(@errorName(err));
        defer db.deinit();
        return route.response.text("opened");
    }
    const ticket = try std.fmt.parseInt(u32, route.request.query.get("ticket") orelse "0", 10);
    try route.socket.upgrade(Data{ .ticket = ticket, .name = "twelve bytes".* });
}

pub fn POST(route: zx.Route) !void {
    const reached = zx.websocket.broadcast(route.io, route.request.pathname, "room", "from a request");
    route.response.text(try route.arena.print("{d}", .{reached}));
}

pub fn SocketOpen(ctx: zx.SocketOpen(Data)) !void {
    ctx.socket.subscribe("room");
    try ctx.socket.send(.{ .text = "open" });
}

pub fn Socket(ctx: zx.SocketMessage(Data)) !void {
    const message = ctx.message.bytes();
    const command = std.meta.stringToEnum(Command, message) orelse
        return reply(ctx, "{t} {d} {x}", .{ ctx.message, message.len, std.hash.Crc32.hash(message) });
    switch (command) {
        .count => {
            count += 1;
            try reply(ctx, "{d}", .{count});
        },
        .data => try reply(ctx, "{d} {s}", .{ ctx.data.ticket, &ctx.data.name }),
        .wait => {
            const fill: u8 = @truncate(ctx.data.ticket);
            var stack: [512]u8 = @splat(fill);
            std.mem.doNotOptimizeAway(&stack);
            try ctx.io.sleep(.fromMilliseconds(ctx.data.ticket), .awake);
            std.mem.doNotOptimizeAway(&stack);
            try reply(ctx, "waited {}", .{std.mem.allEqual(u8, &stack, fill)});
        },
        .locked => {
            try lock.lock(ctx.io);
            defer lock.unlock(ctx.io);
            inside += 1;
            if (inside > 1) overlaps += 1;
            try ctx.io.sleep(.fromMilliseconds(1), .awake);
            inside -= 1;
            try reply(ctx, "overlaps {d}", .{overlaps});
        },
        .publish => _ = ctx.socket.publish("room", "published"),
        .close => ctx.socket.close(),
        .trap => @trap(),
        .store => {
            var db = try openObject(ctx);
            defer db.deinit();
            const stored = try db.run("INSERT INTO entries (vip, name) VALUES (?1, ?2)", .{ true, zx.Db.Value{ .blob = &ctx.data.name } });
            const Entry = struct { vip: i64, name: []const u8 };
            const entry = (try db.row(ctx.arena, Entry, "SELECT vip, name FROM entries WHERE id = ?1", .{stored.last_insert_id})).?;
            try reply(ctx, "{d} {d} {d} {s}", .{ stored.last_insert_id, stored.changes, entry.vip, entry.name });
        },
        .rollback => {
            var db = try openObject(ctx);
            defer db.deinit();
            var batch: zx.Db.Batch = .init(ctx.arena);
            defer batch.deinit();
            _ = try batch.run("INSERT INTO entries (vip) VALUES (0)", .empty);
            _ = try batch.run("INSERT INTO missing VALUES (0)", .empty);
            const outcome = if (batch.exec(db)) "stored" else |err| @errorName(err);
            const left = (try db.get(ctx.arena, "SELECT count(*) AS n FROM entries", .empty)).?.int("n");
            try reply(ctx, "{s} {d}", .{ outcome, left });
        },
    }
}

pub fn SocketClose(ctx: zx.SocketClose(Data)) void {
    const left = ctx.arena.print("{d} left", .{ctx.data.ticket}) catch return;
    _ = ctx.socket.publish("room", left);
}

fn openObject(ctx: zx.SocketMessage(Data)) !zx.Db {
    const db = try zx.Db.open(ctx.arena, ctx.io, try .parse("binding://CHAT_ROOM"), .{});
    _ = try db.run("CREATE TABLE IF NOT EXISTS entries (id INTEGER PRIMARY KEY, vip, name BLOB)", .empty);
    return db;
}

fn reply(ctx: zx.SocketMessage(Data), comptime fmt: []const u8, args: anytype) !void {
    try ctx.socket.send(.{ .text = try ctx.arena.print(fmt, args) });
}
