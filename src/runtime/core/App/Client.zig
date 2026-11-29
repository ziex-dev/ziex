const App = @import("../App.zig");

// The host drives the client through `__zx_main` (see `wasm/exports.zig`).
pub fn server() App.Server {
    return .{ .userdata = null, .vtable = &vtable };
}

fn start(_: ?*anyopaque) anyerror!void {}

const vtable = App.Server.VTable{
    .start = &start,
    .stop = App.Server.failing_vtable.stop,
    .deinit = App.Server.failing_vtable.deinit,
    .info = App.Server.failing_vtable.info,
};
