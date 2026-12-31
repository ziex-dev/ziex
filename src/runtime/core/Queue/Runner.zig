const Runner = @This();

const std = @import("std");
const Queue = @import("../Queue.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zx_queue);

gpa: Allocator,
io: Io,
// The one that `send` goes through.
queue: *Queue,
execute: *const fn (gpa: Allocator, io: Io, id: []const u8, attempt: u32, body: []const u8) Queue.jobs.Outcome,
wake: Io.Event = .unset,
// Guards `slots`.
mutex: Io.Mutex = .init,
slots: [max_running]?Queue.Claimed = @splat(null),
running: Io.Group = .init,
task: ?Io.Future(void) = null,
// Whether the store's last failure was logged.
failing: bool = false,

const max_running = 8;
const lease_ms = 60_000;
const renew_ms = 20_000;
// Finds jobs other servers left behind; this one's own sends wake it.
const poll_ms = 5_000;

fn now(r: *const Runner) i64 {
    return Queue.dueAt(r.io, .zero);
}

// Before anything sends: it isn't synchronized with `send`.
pub fn start(r: *Runner) void {
    if (r.queue.vtable.store == null) return;
    r.queue.wake = &r.wake;
    r.task = r.io.concurrent(loop, .{r}) catch |err| {
        log.err("jobs won't run: {t}", .{err});
        return;
    };
}

// After everything that sends has stopped. Jobs under way are canceled, and run again later.
pub fn stop(r: *Runner) void {
    if (r.task) |*task| task.cancel(r.io);
    r.task = null;
    r.queue.wake = null;
}

fn loop(r: *Runner) void {
    const io = r.io;
    defer r.running.cancel(io);
    while (true) {
        r.wake.reset();
        const wait = r.advance();
        r.wake.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(wait), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
        };
    }
}

// Starts what is due; returns the milliseconds until there is more to do.
fn advance(r: *Runner) i64 {
    // Only `loop`'s wait is to end on a cancelation.
    const protection = r.io.swapCancelProtection(.blocked);
    defer _ = r.io.swapCancelProtection(protection);

    const store = r.queue.vtable.store.?;
    r.renewLeases(store);
    while (r.freeSlot()) |slot| {
        const at = r.now();
        const claim = store.claim(r.queue.userdata, r.gpa, r.io, at, at + lease_ms) catch |err| {
            if (!r.failing) log.err("can't read the jobs: {t}", .{err});
            r.failing = true;
            return poll_ms;
        };
        r.failing = false;
        const job = switch (claim) {
            .job => |job| job,
            .none => |due| return if (due) |d| std.math.clamp(d - at, 1, poll_ms) else poll_ms,
        };
        {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            r.slots[slot] = job;
        }
        r.running.concurrent(r.io, run, .{ r, store, slot, job }) catch r.run(store, slot, job);
    }
    return poll_ms;
}

fn freeSlot(r: *Runner) ?usize {
    r.mutex.lockUncancelable(r.io);
    defer r.mutex.unlock(r.io);
    for (r.slots, 0..) |slot, i| if (slot == null) return i;
    return null;
}

fn renewLeases(r: *Runner, store: *const Queue.Store) void {
    r.mutex.lockUncancelable(r.io);
    defer r.mutex.unlock(r.io);
    const at = r.now();
    for (&r.slots) |*slot| if (slot.*) |*job| {
        if (job.lease - at > lease_ms - renew_ms) continue;
        const lease = at + lease_ms;
        if (store.renew(r.queue.userdata, r.io, job.*, lease) catch false) job.lease = lease;
    };
}

fn run(r: *Runner, store: *const Queue.Store, slot: usize, job: Queue.Claimed) void {
    defer job.deinit(r.gpa);
    const outcome = r.execute(r.gpa, r.io, job.id, job.attempt, job.body);

    const protection = r.io.swapCancelProtection(.blocked);
    defer _ = r.io.swapCancelProtection(protection);
    {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.settle(store, r.slots[slot].?, outcome) catch |err| {
            log.err("job {s} finished, but may run again: {t}", .{ job.id, err });
        };
        r.slots[slot] = null;
    }
    r.wake.set(r.io);
}

fn settle(r: *Runner, store: *const Queue.Store, job: Queue.Claimed, outcome: Queue.jobs.Outcome) anyerror!void {
    const userdata = r.queue.userdata;
    switch (outcome) {
        .done => try store.remove(userdata, r.io, job),
        .canceled => try store.release(userdata, r.io, job, .{ .run_at = r.now(), .attempts = job.attempt - 1 }),
        .failed => |failed| if (failed.last)
            try store.bury(userdata, r.io, job, failed.err)
        else
            try store.release(userdata, r.io, job, .{
                .run_at = Queue.dueAt(r.io, failed.retry_after),
                .attempts = job.attempt,
                .err = failed.err,
            }),
    }
}
