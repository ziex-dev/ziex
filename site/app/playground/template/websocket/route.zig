const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    try route.socket.upgrade({});
}

pub fn SocketOpen(socket: zx.Route.Socket) !void {
    socket.subscribe("room");
    try socket.send(.{ .text = "Welcome!" });
}

pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
    // To everyone else in the room, then back to the sender.
    _ = socket.publish("room", message.bytes());
    try socket.send(message);
}
