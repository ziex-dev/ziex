const std = @import("std");
const zx = @import("zx");

pub const options: zx.Route.Options = .{ .rendering = .streamed };

// Each part waits until the client has read the one before, so a buffered reply would never end.
pub var gate: std.Io.Semaphore = .{};

pub fn GET(route: zx.Route) !void {
    const query = route.request.query;
    if (query.get("fail") != null) {
        try (route.response.writer() orelse return error.NoWriter).writeAll("never sent");
        return error.Boom;
    }
    if (query.get("whole") != null) return route.response.text("whole");
    route.response.headers.set("Content-Type", "text/event-stream");
    // Dropped, as the length isn't known.
    route.response.headers.set("Content-Length", "1");
    try route.response.write("one");
    if (query.get("cut") != null) return error.Boom;
    try gate.wait(route.io);
    const w = route.response.writer() orelse return error.NoWriter;
    try w.print("t{s}", .{"wo"});
    try w.flush();
    try gate.wait(route.io);
    try w.writeAll("three");
}
