const std = @import("std");
const builtin = @import("builtin");

const context = @import("shared/context.zig");
const cli_args = @import("root.zig");
const Session = @import("dap/Session.zig");

const Invocation = context.Invocation;
pub const command = cli_args.dap;

pub fn run(ctx: Invocation, args: anytype) !void {
    if (comptime builtin.os.tag == .windows) {
        std.log.err("`zx dap` doesn't support Windows yet", .{});
        return error.Unsupported;
    }
    var session: Session = .init(ctx, args.@"lldb-dap");
    while (try Session.readMessage(ctx.allocator, ctx.reader)) |message| {
        defer ctx.allocator.free(message);
        try session.fromClient(message);
    }
    session.close();
}
