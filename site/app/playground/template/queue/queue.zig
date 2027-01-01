const std = @import("std");
const zx = @import("zx");

// The playground prints emails to the Output.
pub fn welcome(arena: std.mem.Allocator, name: []const u8) !void {
    std.log.info("welcoming {s}", .{name});
    _ = try zx.email.send(arena, .{
        .from = .{ .email = "hello@example.com" },
        .to = &.{.{ .email = "new@example.com" }},
        .subject = try arena.print("Welcome, {s}", .{name}),
        .text = "Glad you're here.",
    });
}
