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

// `Action{ POST /todos }`.
pub fn format(self: Action, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("Action{{ {f} }}", .{self.request});
}

/// The submitted form as `T`; see `zx.http.Form.parse`.
pub fn form(self: Action, comptime T: type) T {
    return self.request.form().parse(T);
}
