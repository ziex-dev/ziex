const std = @import("std");
const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    try route.socket.upgrade({});
}

// Echoes, except `big` replies with `big_len` patterned bytes and then `done`.
pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
    if (message == .text and std.mem.eql(u8, message.text, "big")) {
        const bytes = try socket.allocator.alloc(u8, big_len);
        defer socket.allocator.free(bytes);
        for (bytes, 0..) |*b, i| b.* = @truncate(i *% 31);
        try socket.send(.{ .binary = bytes });
        return socket.send(.{ .text = "done" });
    }
    try socket.send(message);
}

const big_len = 8 * 1024 * 1024;
