//! `std.Io` implementations for Ziex, and the default one for each platform.
const std = @import("std");
const zx = @import("../../root.zig");
const builtin = @import("builtin");

pub const Web = @import("io/Web.zig");

/// Browser roots' `std_options_debug_io`: in Debug, `std.debug` output (prints,
/// panics, leak reports) goes to the console; std's default otherwise.
pub const web_debug = if (builtin.optimize == .debug) Web.io() else std.options.debug_threaded_io.?.io();

// The browser, and an edge server on the ziex JS host.
const is_web = zx.platform.isClient() or @import("../wasm/imports.zig").bindings;
const Threaded = if (is_web or zx.platform.isBareMetal()) void else std.Io.Threaded;

var threaded: Threaded = if (Threaded == void) {} else undefined;
var threaded_initialized = false;
// The app's `Io`, set by `App.init`.
var app_io: ?std.Io = null;

/// The platform's `Io` for `main`'s `init`: `init.io` natively and on plain WASI, `Web`
/// in the browser and on the edge. Bare metal has none: pass `Config.io`.
pub fn of(init: @import("../../root.zig").Init) std.Io {
    if (comptime is_web) return Web.io();
    if (comptime zx.platform.isBareMetal()) return std.Io.failing;
    return init.io;
}

/// Makes `io` what `default()` returns. `App.init` sets the app's.
pub fn setDefault(io: ?std.Io) void {
    app_io = io;
}

/// The app's `Io` once `App.init` has run. Before that, `Web` in the browser and
/// on the edge, and a shared `std.Io.Threaded` elsewhere. Prefer `ctx.io` where a context has one.
pub fn default() std.Io {
    if (app_io) |io| return io;
    if (comptime is_web) return Web.io();
    if (comptime zx.platform.isBareMetal()) return std.Io.failing;

    if (!threaded_initialized) {
        threaded = .init(allocator(), .{});
        threaded_initialized = true;
    }
    return threaded.io();
}

/// Forgets the app's `Io` and tears down the shared `std.Io.Threaded`; `default()`
/// creates a new one afterwards.
pub fn deinitDefault() void {
    app_io = null;
    if (comptime Threaded == void) return;
    if (!threaded_initialized) return;
    threaded.deinit();
    threaded_initialized = false;
}

fn allocator() std.mem.Allocator {
    return @import("App.zig").allocator;
}
