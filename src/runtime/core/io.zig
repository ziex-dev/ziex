//! `std.Io` implementations for Ziex, and the default one for each platform.
const std = @import("std");
const builtin = @import("builtin");

pub const Web = @import("io/Web.zig");

/// Browser roots' `std_options_debug_io`: in Debug, `std.debug` output (prints,
/// panics, leak reports) goes to the console; std's default otherwise.
pub const web_debug = if (builtin.optimize == .debug) Web.io() else std.options.debug_threaded_io.?.io();

const is_browser = builtin.os.tag == .freestanding and builtin.cpu.arch.isWasm();
const no_os = builtin.os.tag == .freestanding and !is_browser;
// A plain-WASI (stdio) server has no JS host, so it keeps Threaded's waits.
const is_edge = builtin.os.tag == .wasi and !@import("../wasm/imports.zig").stdio;
const Threaded = if (is_browser or no_os) void else std.Io.Threaded;

var threaded: Threaded = if (is_browser or no_os) {} else undefined;
var threaded_initialized = false;
// The app's `Io`, set by `App.init`.
var app_io: ?std.Io = null;

/// The platform's `Io` for `main`'s `init`: `init.io` natively and on plain WASI, with
/// host tasks on the edge, `Web` in the browser. Bare metal has none: pass `Config.io`.
pub fn of(init: @import("../../root.zig").Init) std.Io {
    if (comptime is_browser) return Web.io();
    if (comptime no_os) return std.Io.failing;
    if (comptime is_edge) return withHostTasks(init.io);
    return init.io;
}

/// Makes `io` what `default()` returns. `App.init` sets the app's.
pub fn setDefault(io: ?std.Io) void {
    app_io = io;
}

/// The app's `Io` once `App.init` has run. Before that, `Web` in the browser and a
/// shared `std.Io.Threaded` elsewhere. Prefer `ctx.io` where a context has one.
pub fn default() std.Io {
    if (app_io) |io| return io;
    if (comptime is_browser) return Web.io();
    if (comptime no_os) return std.Io.failing;

    if (!threaded_initialized) {
        threaded = .init(allocator(), .{});
        threaded_initialized = true;
    }
    return threaded.io();
}

/// `base` with `Web`'s tasks, futexes, clocks and sleep, which run on the JS host.
/// For the edge, whose `std.Io.Threaded` can't run tasks concurrently. One `base` per process.
pub fn withHostTasks(base: std.Io) std.Io {
    const S = struct {
        var vtable: std.Io.VTable = undefined;
        var from: ?*const std.Io.VTable = null;
    };
    if (S.from != base.vtable) {
        std.debug.assert(S.from == null);
        S.vtable = base.vtable.*;
        Web.installTasks(&S.vtable);
        S.from = base.vtable;
    }
    return .{ .userdata = base.userdata, .vtable = &S.vtable };
}

/// Forgets the app's `Io` and tears down the shared `std.Io.Threaded`; `default()`
/// creates a new one afterwards.
pub fn deinitDefault() void {
    app_io = null;
    if (comptime is_browser or no_os) return;
    if (!threaded_initialized) return;
    threaded.deinit();
    threaded_initialized = false;
}

fn allocator() std.mem.Allocator {
    return @import("App.zig").allocator;
}
