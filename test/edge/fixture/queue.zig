const std = @import("std");
const zx = @import("zx");

pub const options: zx.Queue.Options = .{ .backoff = .fromSeconds(30) };

const Order = struct { id: u64, items: []const []const u8 };

var running: u32 = 0;
var most_running: u32 = 0;

pub fn ship(job: zx.Queue.Job, io: std.Io, arena: std.mem.Allocator, order: Order, note: ?[]const u8) !void {
    running += 1;
    most_running = @max(most_running, running);
    try io.sleep(.fromMilliseconds(20), .awake);
    running -= 1;
    const line = try arena.print("{s}#{d} {d} {s} {?s} {d}", .{ job.id, job.attempt, order.id, order.items[0], note, most_running });
    _ = try zx.db.run("CREATE TABLE IF NOT EXISTS shipped (line TEXT)", .{});
    _ = try zx.db.run("INSERT INTO shipped (line) VALUES (?)", .{line});
}

pub fn fails() !void {
    return error.Nope;
}

pub fn traps() void {
    @trap();
}
