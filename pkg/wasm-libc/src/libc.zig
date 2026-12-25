//! What Zig's own libc doesn't have yet for C and C++ code in a freestanding wasm. A function
//! that needs an OS is left out, so that using it fails the build, unless C has a way to say
//! it isn't there (`fopen` returns NULL). Symbols are weak, so an app can define its own.
const std = @import("std");

pub const panic = std.debug.no_panic;

pub fn symbols(comptime from: type, comptime names: []const []const u8) void {
    for (names) |name| @export(&@field(from, name), .{ .name = name, .linkage = .weak, .visibility = .hidden });
}

comptime {
    symbols(@This(), &.{ "__errno_location", "abort", "exit", "_Exit", "__assert_fail", "getenv", "__cxa_atexit", "__cxa_guard_acquire", "__cxa_guard_release", "__cxa_guard_abort" });
    _ = @import("stdio.zig");
    _ = @import("scan.zig");
    _ = @import("math.zig");
    _ = @import("time.zig");
    _ = @import("wctype.zig");
}

pub var errno: c_int = 0;

pub fn __errno_location() callconv(.c) *c_int {
    return &errno;
}

pub fn abort() callconv(.c) noreturn {
    @trap();
}

pub fn exit(_: c_int) callconv(.c) noreturn {
    @trap();
}

pub const _Exit = exit;

pub fn __assert_fail(expr: [*:0]const u8, file: [*:0]const u8, line: c_uint, func: ?[*:0]const u8) callconv(.c) noreturn {
    const stdio = @import("stdio.zig");
    stdio.print("Assertion failed: {s} ({s}: {s}: {d})\n", .{ expr, file, func orelse "?", line });
    @trap();
}

pub fn getenv(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return null;
}

// Static destructors: a wasm instance is dropped, never exited.
pub fn __cxa_atexit(_: ?*const anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}

// C++ `static` locals, initialized once. There are no threads to wait for.
pub fn __cxa_guard_acquire(done: *u8) callconv(.c) c_int {
    return @intFromBool(done.* == 0);
}

pub fn __cxa_guard_release(done: *u8) callconv(.c) void {
    done.* = 1;
}

pub fn __cxa_guard_abort(_: *u8) callconv(.c) void {}
