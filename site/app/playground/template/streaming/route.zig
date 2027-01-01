const zx = @import("zx");

pub const options: zx.Route.Options = .{ .rendering = .streamed };

pub fn GET(route: zx.Route) !void {
    route.response.headers.set("Content-Type", "text/event-stream");
    for (1..61) |tick| {
        try route.response.write(try route.arena.print("data: tick {d}\n\n", .{tick}));
        try route.io.sleep(.fromSeconds(1), .awake);
    }
}
