// Benchmark WebSocket route - mirrors the Bun benchmark server
// See benches/realtime.mjs for the benchmark client
const clients_to_wait_for: u32 = 32;

var remaining_clients = std.atomic.Value(u32).init(clients_to_wait_for);

pub fn GET(ctx: zx.RouteContext) !void {
    const current = remaining_clients.load(.monotonic);
    const name = ctx.request.query.get("name") orelse
        (ctx.arena.print("Client #{d}", .{clients_to_wait_for - current}) catch "Client");

    try ctx.socket.upgrade(SocketData{
        .name = name,
    });
}

pub fn SocketOpen(ctx: zx.SocketOpenContext(SocketData)) !void {
    ctx.socket.configure(.{ .publish_to_self = true });
    ctx.socket.subscribe(room_topic);

    const prev = remaining_clients.fetchSub(1, .monotonic);
    const current = prev -| 1;
    std.debug.print("{s} connected ({d} remain)\n", .{ ctx.data.name, current });
    ctx.socket.send(.{ .text = "connected" }) catch {};

    if (current == 0) {
        std.debug.print("All clients connected\n", .{});
        remaining_clients.store(clients_to_wait_for, .monotonic);
        _ = ctx.socket.publish(room_topic, "ready");
    }
}

pub fn Socket(ctx: zx.SocketContext(SocketData)) !void {
    var buf: [4096]u8 = undefined;
    const out = std.mem.print(&buf, "{s}: {s}", .{ ctx.data.name, ctx.message.bytes() }) catch {
        const allocated = try ctx.fmt("{s}: {s}", .{ ctx.data.name, ctx.message.bytes() });
        _ = ctx.socket.publish(room_topic, allocated);
        return;
    };
    _ = ctx.socket.publish(room_topic, out);
}

pub fn SocketClose(ctx: zx.SocketCloseContext(SocketData)) void {
    _ = ctx;
    _ = remaining_clients.fetchAdd(1, .monotonic);
}

const room_topic = "room";
const SocketData = struct { name: []const u8 };

const std = @import("std");
const zx = @import("zx");
