const User = struct {
    id: u32,
};

/// HTTP GET handler - upgrades the connection to WebSocket
pub fn GET(route: zx.Route) !void {
    try route.socket.upgrade(User{
        .id = 123,
    });
}

/// Called for each message received from the client
pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message, user: User) !void {
    try socket.send(.{ .text = try socket.arena.print(
        "Echo: {s} (user_id: {d}, type: {s})",
        .{ message.bytes(), user.id, @tagName(message) },
    ) });
}

/// Optional: Called once when the WebSocket connection opens
pub fn SocketOpen(socket: zx.Route.Socket, user: User) !void {
    try socket.send(.{ .text = try socket.arena.print(
        "Welcome! user_id: {d}",
        .{user.id},
    ) });
}

/// Optional: Called once when the WebSocket connection closes
pub fn SocketClose(_: zx.Route.Socket, user: User) void {
    std.log.info("WebSocket closed for user_id: {d}", .{user.id});
}

const zx = @import("zx");
const std = @import("std");
