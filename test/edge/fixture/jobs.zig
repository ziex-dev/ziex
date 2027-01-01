const std = @import("std");
const zx = @import("zx");
const jobs = @import("queue.zig");

const queue = zx.Queue.of(jobs);

pub fn GET(route: zx.Route) !void {
    const row = try zx.db.get(route.arena, "SELECT group_concat(line, char(10)) AS lines FROM shipped", .{});
    route.response.text(row.?.text("lines"));
}

pub fn POST(route: zx.Route) !void {
    const query = route.request.query;
    const seconds = try std.fmt.parseInt(i64, query.get("delay") orelse "0", 10);
    const options: zx.Queue.SendOptions = .{ .delay = .fromSeconds(seconds) };
    const job = query.get("job") orelse "ship";
    const sent = if (std.mem.eql(u8, job, "fails"))
        queue.send(route.io, jobs.fails, .{}, options)
    else if (std.mem.eql(u8, job, "traps"))
        queue.send(route.io, jobs.traps, .{}, options)
    else
        queue.send(route.io, jobs.ship, .{ .{ .id = std.math.maxInt(u64), .items = &.{"tea ☕"} }, "fragile" }, options);
    sent catch |err| return route.response.text(@errorName(err));
    route.response.text("sent");
}
