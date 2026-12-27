const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    // Upgrade HTTP connection to WebSocket
    try route.socket.upgrade({});
}

pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
    // Echo back the received message
    try socket.send(.{
        .text = try socket.arena.print("You said: {s}", .{message.bytes()}),
    });
}

pub fn SocketOpen(socket: zx.Route.Socket) !void {
    try socket.send(.{ .text = "Welcome to the WebSocket!" });
}
