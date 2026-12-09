//! Root of the client fixture's wasm, like the one `ziex.init` generates for an app.
const std = @import("std");
const zx = @import("zx");

pub fn main(init: zx.Init) !void {
    var app = try zx.App.init(init, zx.allocator, .{}, {});
    defer app.deinit();
    try app.start();
}

// Analyzing `main` reaches the client's `@export`s; it is never called.
comptime {
    _ = &main;
}

pub const std_options = zx.std_options;
pub const panic = std.debug.FullPanic(std.debug.defaultPanic);
pub const std_options_cwd = zx.io.Web.cwd;
pub const std_options_debug_io = zx.io.web_debug;
