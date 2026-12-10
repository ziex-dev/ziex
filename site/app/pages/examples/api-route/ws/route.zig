const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    // Upgrade HTTP connection to WebSocket
    try route.socket.upgrade({});
}

pub fn Socket(ctx: zx.SocketMessage(void)) !void {
    // Echo back the received message
    try ctx.socket.send(.{
        .text = try ctx.arena.print("You said: {s}", .{ctx.message.bytes()}),
    });
}

pub fn SocketOpen(ctx: zx.SocketOpen(void)) !void {
    try ctx.socket.send(.{ .text = "Welcome to the WebSocket!" });
}
