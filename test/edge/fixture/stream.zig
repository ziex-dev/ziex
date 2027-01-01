const zx = @import("zx");

pub const options: zx.Route.Options = .{ .rendering = .streamed };

// Without `n` it never ends.
pub fn GET(route: zx.Route) !void {
    route.response.headers.set("Content-Type", "text/event-stream");
    const last = route.request.query.get("n") != null;
    var i: u32 = 0;
    while (!last or i < 3) : (i += 1) {
        try route.response.write(try route.arena.print("data: {d}\n\n", .{i}));
        try route.io.sleep(.fromMilliseconds(20), .awake);
    }
}
