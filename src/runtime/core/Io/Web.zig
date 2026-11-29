//! `std.Io` for the browser. Clocks, entropy, sleep and concurrent tasks go to the
//! page's JS, files to OPFS (see `Web/fs.zig`); everything else fails like
//! `std.Io.failing`.
//!
//! `sleep` suspends the calling handler through JSPI, like a blocking `Client.fetch`.
//! Without JSPI it busy-waits. `concurrent` runs a task on its own JSPI stack, so it
//! can sleep and wait while the page keeps going; `cancel` interrupts its sleep with
//! `error.Canceled`. Without JSPI it fails with `error.ConcurrencyUnavailable`.
const Web = @This();

const std = @import("std");
const Io = std.Io;
const host = @import("../../wasm/imports.zig");
const fs = @import("Web/fs.zig");

pub const cwd = fs.cwd;

// Freestanding has a real `File.Handle` only with libc linked (see `withFdHandles`).
pub const has_fs = @import("builtin").os.tag == .freestanding and std.posix.fd_t != void;

/// Exported as `__zx_fs` when `has_fs`: tells the host to mount the file system.
pub var fs_marker: u8 = 0;

pub fn io() Io {
    return .{ .userdata = null, .vtable = &vtable };
}

const vtable: Io.VTable = blk: {
    var vt = Io.failing.vtable.*;
    vt.concurrent = &concurrent;
    vt.await = &await;
    vt.cancel = &cancel;
    vt.swapCancelProtection = &swapCancelProtection;
    vt.checkCancel = &checkCancel;
    vt.now = &now;
    vt.clockResolution = &clockResolution;
    vt.sleep = &sleep;
    vt.random = &random;
    vt.randomSecure = &randomSecure;
    if (has_fs) fs.install(&vt);
    break :blk vt;
};

/// Which JS clock backs an `Io.Clock`.
const Source = enum(u32) {
    /// `performance.timeOrigin + performance.now()`: Unix time with sub-millisecond precision.
    unix = 0,
    /// `performance.now()`: monotonic since page load.
    monotonic = 1,
};

fn source(clock: Io.Clock) ?Source {
    return switch (clock) {
        .real => .unix,
        .awake, .boot => .monotonic,
        // The page can't measure CPU time.
        .cpu_process, .cpu_thread => null,
    };
}

// Native builds only compile this.
const gpa = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.page_allocator;

/// A `concurrent` call. Its address is its id with the host.
const Task = struct {
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    context: []u8,
    context_alignment: std.mem.Alignment,
    result: []u8,
    result_alignment: std.mem.Alignment,
    done: bool = false,
    canceled: bool = false,
    protection: Io.CancelProtection = .unblocked,

    // wasm32 pointers fit; native builds never spawn.
    fn id(task: *const Task) u32 {
        return @truncate(@intFromPtr(task));
    }

    fn current() ?*Task {
        return @ptrCast(@alignCast(host.task));
    }

    fn destroy(task: *Task) void {
        if (task.context.len > 0) gpa.rawFree(task.context, task.context_alignment, @returnAddress());
        if (task.result.len > 0) gpa.rawFree(task.result, task.result_alignment, @returnAddress());
        gpa.destroy(task);
    }
};

fn alignedAlloc(len: usize, alignment: std.mem.Alignment) ?[]u8 {
    if (len == 0) return &.{};
    const ptr = gpa.rawAlloc(len, alignment, @returnAddress()) orelse return null;
    return ptr[0..len];
}

fn concurrent(
    _: ?*anyopaque,
    result_len: usize,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) Io.ConcurrentError!*Io.AnyFuture {
    const task = gpa.create(Task) catch return error.ConcurrencyUnavailable;
    task.* = .{
        .start = start,
        .context = &.{},
        .context_alignment = context_alignment,
        .result = &.{},
        .result_alignment = result_alignment,
    };
    errdefer task.destroy();
    task.context = alignedAlloc(context.len, context_alignment) orelse return error.ConcurrencyUnavailable;
    task.result = alignedAlloc(result_len, result_alignment) orelse return error.ConcurrencyUnavailable;
    @memcpy(task.context, context);
    if (host.call(.task_spawn, .{task.id()}) < 0) return error.ConcurrencyUnavailable;
    return @ptrCast(task);
}

/// Runs a spawned task (`__zx_cb`), on its own JSPI stack.
pub fn runTask(id: u64) void {
    const task: *Task = @ptrFromInt(@as(usize, @intCast(id)));
    const prev = host.task;
    host.task = task;
    task.start(task.context.ptr, task.result.ptr);
    host.task = prev;
    task.done = true;
    _ = host.call(.task_done, .{task.id()});
}

fn await(_: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: std.mem.Alignment) void {
    const task: *Task = @ptrCast(@alignCast(any_future));
    // Returns at once when the task is done.
    _ = host.wait(.task_join, .{task.id()});
    @memcpy(result, task.result);
    task.destroy();
}

fn cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
    const task: *Task = @ptrCast(@alignCast(any_future));
    task.canceled = true;
    if (!task.done) _ = host.call(.task_wake, .{task.id()});
    await(userdata, any_future, result, result_alignment);
}

// Outside a task nothing cancels, but std code still saves and restores the protection.
var cancel_protection: Io.CancelProtection = .unblocked;

fn swapCancelProtection(_: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
    const slot = if (Task.current()) |task| &task.protection else &cancel_protection;
    defer slot.* = new;
    return slot.*;
}

fn checkCancel(_: ?*anyopaque) Io.Cancelable!void {
    const task = Task.current() orelse return;
    if (task.canceled and task.protection == .unblocked) return error.Canceled;
}

fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
    const src = source(clock) orelse return .zero;
    var ns: i64 = 0;
    _ = host.call(.io_now, .{ src, &ns });
    return .{ .nanoseconds = ns };
}

fn clockResolution(_: ?*anyopaque, clock: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
    _ = source(clock) orelse return error.ClockUnavailable;
    var ns: i64 = 0;
    _ = host.call(.io_resolution, .{&ns});
    return .{ .nanoseconds = ns };
}

fn sleep(_: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    try checkCancel(null);
    // -1 waits forever; a deadline already past doesn't wait.
    const ns: i64 = if (timeout.toDurationFromNow(io())) |d| @intCast(@max(0, d.raw.nanoseconds)) else -1;
    if (ns == 0) return;
    const task = Task.current() orelse {
        _ = host.wait(.io_sleep, .{ns});
        return;
    };
    // `cancel` ends it early.
    _ = host.wait(.task_sleep, .{ task.id(), ns });
    return checkCancel(null);
}

fn random(_: ?*anyopaque, buffer: []u8) void {
    _ = host.call(.io_random, .{buffer});
}

fn randomSecure(_: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    if (host.call(.io_random, .{buffer}) == 0) return error.EntropyUnavailable;
}
