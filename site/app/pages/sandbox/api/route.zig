// Benchmark WebSocket route - mirrors the Bun benchmark server
// See benches/realtime.mjs for the benchmark client
const clients_to_wait_for: u32 = 32;

var remaining_clients = std.atomic.Value(u32).init(clients_to_wait_for);

pub fn GET(route: zx.Route) !void {
    const current = remaining_clients.load(.monotonic);
    const name = route.request.query.get("name") orelse
        (route.arena.print("Client #{d}", .{clients_to_wait_for - current}) catch "Client");

    try route.socket.upgrade(Client{
        .name = name,
    });
}

pub fn SocketOpen(socket: zx.Route.Socket, client: Client) !void {
    socket.configure(.{ .publish_to_self = true });
    socket.subscribe(room_topic);

    const prev = remaining_clients.fetchSub(1, .monotonic);
    const current = prev -| 1;
    std.debug.print("{s} connected ({d} remain)\n", .{ client.name, current });
    socket.send(.{ .text = "connected" }) catch {};

    if (current == 0) {
        std.debug.print("All clients connected\n", .{});
        remaining_clients.store(clients_to_wait_for, .monotonic);
        _ = socket.publish(room_topic, "ready");
    }
}

pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message, client: Client) !void {
    var buf: [4096]u8 = undefined;
    const out = std.mem.print(&buf, "{s}: {s}", .{ client.name, message.bytes() }) catch {
        const allocated = try socket.arena.print("{s}: {s}", .{ client.name, message.bytes() });
        _ = socket.publish(room_topic, allocated);
        return;
    };
    _ = socket.publish(room_topic, out);
}

pub fn SocketClose(_: zx.Route.Socket) void {
    _ = remaining_clients.fetchAdd(1, .monotonic);
}

const room_topic = "room";
const Client = struct { name: []const u8 };

const std = @import("std");
const zx = @import("zx");
