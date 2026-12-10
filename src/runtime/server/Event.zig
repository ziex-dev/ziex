const Event = @This();

const std = @import("std");
const zx = @import("../../root.zig");

const Allocator = zx.Allocator;

allocator: Allocator = undefined,
arena: Allocator = undefined,
io: std.Io = undefined,

// The event call being served, managed by the dispatcher.
dispatch: Dispatch = .{},

pub const Dispatch = struct {
    ref: u64 = 0,
    payload: zx.EventHandler.Payload = .{},
    // Changed bound states, set by the handler wrapper.
    reply: ?[]u8 = null,
};

pub fn init(action_ref: u64) Event {
    return .{ .dispatch = .{ .ref = action_ref } };
}

pub fn value(self: Event) ?[]const u8 {
    return self.dispatch.payload.value;
}

// `Event{ ref: 3, value: "hi", states: [1, "a"] }`.
pub fn format(self: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("Event{{ ref: {d}", .{self.dispatch.ref});
    if (self.value()) |v| try w.print(", value: \"{s}\"", .{v});
    try w.writeAll(", states: [");
    for (self.dispatch.payload.states, 0..) |s, i| try w.print("{s}{f}", .{ if (i > 0) ", " else "", s });
    try w.writeAll("] }");
}
