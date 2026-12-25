pub fn GET(route: zx.Route) !void {
    try route.socket.upgrade({});
}

pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
    var count: usize = 0;

    while (count < 10) : (count += 1) {
        socket.io.sleep(.fromMilliseconds(1000), .awake) catch {};
        try socket.send(.{
            .text = try socket.arena.print("You said: {s}, count {d}", .{
                message.bytes(),
                count,
            }),
        });
    }
}

const zx = @import("zx");
const std = @import("std");
