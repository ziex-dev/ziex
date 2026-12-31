const std = @import("std");
const zx = @import("zx");

pub const options: zx.Queue.Options = .{ .retries = 5 };

pub fn welcome(job: zx.Queue.Job, arena: std.mem.Allocator, email: []const u8) !void {
    _ = try zx.email.send(arena, .{
        .from = .{ .email = "hi@example.com" },
        .to = &.{.{ .email = email }},
        .subject = "Welcome",
        .text = "Thanks for signing up.",
        .idempotency_key = job.id,
    });
}
