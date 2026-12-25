//! Compile check: the playground builds `zx` alone, with no `app` module and only
//! the default options, so rendering must not reach them.
const std = @import("std");
const zx = @import("zx");

pub fn main() !void {
    var aw: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer aw.deinit();
    const page: zx.Component = .{ .text = "hi" };
    try page.render(&aw.writer, .{});
}
