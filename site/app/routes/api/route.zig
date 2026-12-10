pub fn GET(route: zx.Route) !void {
    try route.socket.upgrade({});
}

pub fn Socket(ctx: zx.SocketMessage(void)) !void {
    var count: usize = 0;

    while (count < 10) : (count += 1) {
        ctx.io.sleep(.fromMilliseconds(1000), .awake) catch {};
        try ctx.socket.send(.{
            .text = try ctx.arena.print("You said: {s}, count {d}", .{
                ctx.message.bytes(),
                count,
            }),
        });
    }
}

const zx = @import("zx");
const std = @import("std");
