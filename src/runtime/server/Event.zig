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
