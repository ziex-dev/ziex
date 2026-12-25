/// `std.Io` for the browser. Clocks, entropy, sleep and concurrent tasks go to the
/// page's JS, files to OPFS (see `Web/fs.zig`); everything else fails like
/// `std.Io.failing`.
///
/// `sleep` suspends the calling handler through JSPI, like a blocking `Client.fetch`.
/// Without JSPI it busy-waits. `concurrent` runs a task on its own JSPI stack, so it
/// can sleep and wait while the page keeps going; `cancel` interrupts its sleep or
/// futex wait with `error.Canceled`. Without JSPI it fails with
/// `error.ConcurrencyUnavailable`, and `async` runs the function inline. `Group` tasks
/// are `concurrent` tasks too. Batched operations run synchronously, in order.
///
/// Futexes back `Io.Mutex`, `Condition`, `Event` and `Queue` between tasks; the page
/// is single-threaded, so a wait can't miss a wake.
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
    installTasks(&vt);
    vt.batchAwaitAsync = &batchAwaitAsync;
    vt.batchAwaitConcurrent = &batchAwaitConcurrent;
    vt.batchCancel = &batchCancel;
    vt.random = &random;
    // `failing` traps on these; std asks them before printing to a file.
    vt.fileIsTty = &noTerminal;
    vt.fileSupportsAnsiEscapeCodes = &noTerminal;
    vt.fileEnableAnsiEscapeCodes = &noAnsiEscapeCodes;
    vt.randomSecure = &randomSecure;
    if (has_fs) fs.install(&vt);
    if (host.bindings) vt.operate = &hostOperate;
    if (console_stderr) {
        vt.lockStderr = &lockStderr;
        vt.tryLockStderr = &tryLockStderr;
        vt.unlockStderr = &unlockStderr;
        vt.fileWritePositional = &fileWritePositional;
    }
    break :blk vt;
};

// Tasks, cancelation, futexes, clocks and sleep through the host.
fn installTasks(vt: *Io.VTable) void {
    vt.async = &async;
    vt.concurrent = &concurrent;
    vt.await = &await;
    vt.cancel = &cancel;
    vt.groupAsync = &groupAsync;
    vt.groupConcurrent = &groupConcurrent;
    vt.groupAwait = &groupAwait;
    vt.groupCancel = &groupCancel;
    vt.recancel = &recancel;
    vt.swapCancelProtection = &swapCancelProtection;
    vt.checkCancel = &checkCancel;
    vt.futexWait = &futexWait;
    vt.futexWaitUncancelable = &futexWaitUncancelable;
    vt.futexWake = &futexWake;
    vt.now = &now;
    vt.clockResolution = &clockResolution;
    vt.sleep = &sleep;
}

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

const gpa = host.allocator;

/// A `concurrent` call. Its address is its id with the host.
const Task = struct {
    start: Start,
    context: []u8,
    context_alignment: std.mem.Alignment,
    result: []u8,
    result_alignment: std.mem.Alignment,
    done: bool = false,
    canceled: bool = false,
    protection: Io.CancelProtection = .unblocked,
    /// Next task of the same `Group`.
    next: ?*Task = null,

    const Start = union(enum) {
        future: *const fn (context: *const anyopaque, result: *anyopaque) void,
        group: struct { start: *const fn (context: *const anyopaque) void, group: *Io.Group },
    };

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
    const task = try create(.{ .future = start }, result_len, result_alignment, context, context_alignment);
    errdefer task.destroy();
    try spawn(task);
    return @ptrCast(task);
}

fn create(
    start: Task.Start,
    result_len: usize,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
) Io.ConcurrentError!*Task {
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
    return task;
}

fn spawn(task: *Task) Io.ConcurrentError!void {
    if (host.call(.task_spawn, .{task.id()}) < 0) return error.ConcurrencyUnavailable;
}

// Concurrent when possible; inline otherwise, which `async` allows.
fn async(
    userdata: ?*anyopaque,
    result: []u8,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) ?*Io.AnyFuture {
    return concurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
        start(context.ptr, result.ptr);
        return null;
    };
}

/// Runs a spawned task (`__zx_cb`), on its own JSPI stack.
pub fn runTask(id: u64) void {
    const task: *Task = @ptrFromInt(@as(usize, @intCast(id)));
    const prev = host.task;
    host.task = task;
    switch (task.start) {
        .future => |start| start(task.context.ptr, task.result.ptr),
        .group => |g| g.start(task.context.ptr),
    }
    host.task = prev;
    task.done = true;
    _ = host.call(.task_done, .{task.id()});
    // After `task_done`, so the awaiter can join it at once.
    if (task.start == .group) {
        const pending = groupPending(task.start.group.group);
        if (@atomicRmw(u32, pending, .Sub, 1, .acq_rel) == 1) futexWake(null, pending, std.math.maxInt(u32));
    }
}

// `Group.state` counts the group's unfinished tasks; `Group.token` is its newest task.
fn groupPending(group: *Io.Group) *u32 {
    return @ptrCast(&group.state);
}

fn groupConcurrent(
    _: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    const task = try create(.{ .group = .{ .start = start, .group = group } }, 0, .@"1", context, context_alignment);
    errdefer task.destroy();
    try spawn(task);
    task.next = @ptrCast(@alignCast(group.token.raw));
    _ = @atomicRmw(u32, groupPending(group), .Add, 1, .acq_rel);
    group.token.store(task, .release);
}

// Concurrent when possible; inline otherwise.
fn groupAsync(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) void {
    groupConcurrent(userdata, group, context, context_alignment, start) catch start(context.ptr);
}

fn groupAwait(_: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
    const pending = groupPending(group);
    while (true) {
        const n = @atomicLoad(u32, pending, .acquire);
        if (n == 0) break;
        futexWait(null, pending, n, .none) catch |err| {
            groupCancel(null, group, token);
            return err;
        };
    }
    groupRelease(group, token);
}

fn groupCancel(_: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
    var next: ?*Task = @ptrCast(@alignCast(token));
    while (next) |task| : (next = task.next) {
        if (task.done) continue;
        task.canceled = true;
        _ = host.call(.task_wake, .{task.id()});
    }
    const pending = groupPending(group);
    while (true) {
        const n = @atomicLoad(u32, pending, .acquire);
        if (n == 0) break;
        futexWaitUncancelable(null, pending, n);
    }
    groupRelease(group, token);
}

// Every task is done: join them so the host forgets them, then free them.
fn groupRelease(group: *Io.Group, token: *anyopaque) void {
    var next: ?*Task = @ptrCast(@alignCast(token));
    while (next) |task| {
        next = task.next;
        _ = host.wait(.task_join, .{task.id()});
        task.destroy();
    }
    group.token.store(null, .release);
}

// Operations finish as they run, so nothing is ever left pending.
fn batchAwaitAsync(_: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
    try checkCancel(null);
    var index = batch.submitted.head;
    while (index != .none) {
        const storage = &batch.storage[index.toIndex()];
        const submission = storage.submission;
        const result = try io().vtable.operate(null, submission.operation);
        batch.submitted.head = submission.node.next;
        if (submission.node.next == .none) batch.submitted.tail = .none;
        storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
        switch (batch.completed.tail) {
            .none => batch.completed.head = index,
            else => |tail| batch.storage[tail.toIndex()].completion.node.next = index,
        }
        batch.completed.tail = index;
        index = submission.node.next;
    }
}

fn batchAwaitConcurrent(userdata: ?*anyopaque, batch: *Io.Batch, _: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    return batchAwaitAsync(userdata, batch);
}

fn batchCancel(_: ?*anyopaque, _: *Io.Batch) void {}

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

// A task's cancel request is never consumed, so it's still pending.
fn recancel(_: ?*anyopaque) void {
    if (Task.current()) |task| task.canceled = true;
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

fn futexWait(_: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
    try checkCancel(null);
    if (@atomicLoad(u32, ptr, .acquire) != expected) return;
    const ns: i64 = if (timeout.toDurationFromNow(io())) |d| @intCast(@max(0, d.raw.nanoseconds)) else -1;
    if (ns == 0) return;
    const task = Task.current();
    const id: u32 = if (task) |t| (if (t.protection == .unblocked) t.id() else 0) else 0;
    // Without JSPI there's nothing to wait for: return as a spurious wake.
    _ = host.wait(.futex_wait, .{ @as(u32, @truncate(@intFromPtr(ptr))), id, ns });
    return checkCancel(null);
}

fn futexWaitUncancelable(_: ?*anyopaque, ptr: *const u32, expected: u32) void {
    if (@atomicLoad(u32, ptr, .acquire) != expected) return;
    _ = host.wait(.futex_wait, .{ @as(u32, @truncate(@intFromPtr(ptr))), @as(u32, 0), @as(i64, -1) });
}

fn futexWake(_: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    if (max_waiters == 0) return;
    _ = host.call(.futex_wake, .{ @as(u32, @truncate(@intFromPtr(ptr))), max_waiters });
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

// Edge and debug browser builds: stderr to the console, one entry per flush.
const console_stderr = host.bindings or (@import("builtin").os.tag == .freestanding and @import("builtin").optimize == .debug);
const has_handles = std.posix.fd_t != void;
const stderr_handle = if (has_handles) std.posix.STDERR_FILENO else {};

// Without file handles, stderr is all there is to write to.
fn isStderr(file: Io.File) bool {
    return if (has_handles) file.handle == stderr_handle else true;
}

var stderr_buf: [4096]u8 = undefined;
var stderr_writer: ?Io.File.Writer = null;

fn lockStderr(_: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
    if (stderr_writer == null) stderr_writer = .init(.{ .handle = stderr_handle, .flags = .{ .nonblocking = false } }, io(), &stderr_buf);
    return .{ .file_writer = &stderr_writer.?, .terminal_mode = mode orelse .no_color };
}

fn tryLockStderr(userdata: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!?Io.LockedStderr {
    return try lockStderr(userdata, mode);
}

fn unlockStderr(_: ?*anyopaque) void {
    if (stderr_writer) |*w| w.interface.flush() catch {};
}

fn fileWritePositional(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
    if (has_fs and !isStderr(file)) return fs.fileWritePositional(userdata, file, header, data, splat, offset);
    if (host.bindings and !isStderr(file)) return Io.failingFileWritePositional(userdata, file, header, data, splat, offset);
    return writeConsole(header, data, splat);
}

fn hostOperate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    switch (operation) {
        .file_write_streaming => |op| if (isStderr(op.file))
            return .{ .file_write_streaming = writeConsole(op.header, op.data, op.splat) },
        else => {},
    }
    return Io.failingOperate(userdata, operation);
}

fn writeConsole(header: []const u8, data: []const []const u8, splat: usize) usize {
    var n = console(header);
    for (data, 0..) |bytes, i| {
        for (0..if (i == data.len - 1) splat else 1) |_| n += console(bytes);
    }
    return n;
}

fn console(bytes: []const u8) usize {
    const line = std.mem.trimEnd(u8, bytes, "\n");
    if (line.len > 0) @import("../../wasm/browser.zig").log(0, line.ptr, line.len);
    return bytes.len;
}

fn noTerminal(_: ?*anyopaque, _: Io.File) Io.Cancelable!bool {
    return false;
}

fn noAnsiEscapeCodes(_: ?*anyopaque, _: Io.File) Io.File.EnableAnsiEscapeCodesError!void {
    return error.NotTerminalDevice;
}

fn random(_: ?*anyopaque, buffer: []u8) void {
    _ = host.call(.io_random, .{buffer});
}

fn randomSecure(_: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    if (host.call(.io_random, .{buffer}) == 0) return error.EntropyUnavailable;
}
