const Action = @This();

const std = @import("std");
const zx = @import("../../root.zig");

const Request = @import("../core/http/Request.zig");
const Response = @import("../core/http/Response.zig");

const Allocator = std.mem.Allocator;

request: Request = undefined,
response: Response = undefined,
allocator: Allocator = undefined,
arena: Allocator = undefined,
io: std.Io = undefined,

// The action call being served, managed by the dispatcher.
dispatch: Dispatch = .{},

pub const Dispatch = struct {
    ref: u64 = 0,
    inputs: ?[]const zx.util.zxon.Raw = null,
    // Changed bound states, set by the handler wrapper.
    reply: ?[]u8 = null,
};

pub fn init(action_ref: u64) Action {
    return .{ .dispatch = .{ .ref = action_ref } };
}

// `Action{ ref: 3, POST /todos, inputs: [1, "a"] }`.
pub fn format(self: Action, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("Action{{ ref: {d}, {f}", .{ self.dispatch.ref, self.request });
    if (self.dispatch.inputs) |inputs| {
        try w.writeAll(", inputs: [");
        for (inputs, 0..) |s, i| try w.print("{s}{f}", .{ if (i > 0) ", " else "", s });
        try w.writeAll("]");
    }
    try w.writeAll(" }");
}

/// The submitted form as `T`; see `zx.http.Form.parse`.
pub fn form(self: Action, comptime T: type) T {
    return self.request.form().parse(T);
}
