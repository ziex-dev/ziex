pub fn GET(route: zx.Route) !void {
    try route.socket.upgrade({});
}

pub fn SocketOpen(socket: zx.Route.Socket) !void {
    socket.subscribe("room");
    try socket.send(.{ .text = "ready" });
}

pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
    _ = socket.publish("room", message.bytes());
}

const zx = @import("zx");
