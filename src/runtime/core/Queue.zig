/// Runs functions after the request that asked for them, and again when they fail. Jobs are
/// stored first: in a database table, in Cloudflare Queues, or in memory.
const Queue = @This();

const std = @import("std");
const zx = @import("../../root.zig");
const Telemetry = @import("Telemetry.zig");

pub const jobs = @import("Queue/jobs.zig");
pub const Runner = @import("Queue/Runner.zig");
pub const Db = @import("Queue/Db.zig");
pub const Wasm = @import("Queue/Wasm.zig");
pub const Memory = @import("Queue/Memory.zig");

const Io = std.Io;

userdata: ?*anyopaque = null,
vtable: *const VTable,
// Set by a running `Runner`, so a job starts as soon as it is sent.
wake: ?*Io.Event = null,

// Opens the queues of one URL scheme. A store of your own declares one too, and the app takes it
// in `App.Config.queue.drivers`.
pub const Driver = struct {
    scheme: []const u8,
    // `uri` is gone after the call.
    open: *const fn (gpa: std.mem.Allocator, io: Io, uri: std.Uri) anyerror!Queue,
};

pub const drivers: []const Driver = if (zx.platform.isWasmServer()) &.{Wasm.driver} else &.{ Memory.driver, Db.driver };

pub const Error = error{
    Unavailable,
    TooLarge,
    // Cloudflare delays a job for a day at most.
    DelayTooLong,
    TransactionUnsupported,
    SendFailed,
} || std.mem.Allocator.Error || Io.Cancelable;

// Cloudflare's limit, kept everywhere so that a job that works in dev works there too.
pub const max_body_len = 128_000;

pub const VTable = struct {
    send: *const fn (userdata: ?*anyopaque, io: Io, message: Message) Error!void,
    transactional: bool = false,
    // Null where the platform keeps the jobs and delivers them itself, as Cloudflare does.
    store: ?*const Store = null,
    // Frees what the driver's `open` made.
    close: ?*const fn (userdata: ?*anyopaque) void = null,
};

// How `Runner` takes jobs out. Times are Unix milliseconds. A claim is a lease: past its end the
// job can be claimed again, and calls with the old claim must then do nothing.
pub const Store = struct {
    claim: *const fn (userdata: ?*anyopaque, gpa: std.mem.Allocator, io: Io, now: i64, lease: i64, into: []Claimed) anyerror!Claim,
    // False when the claim was lost.
    renew: *const fn (userdata: ?*anyopaque, io: Io, job: Claimed, lease: i64) anyerror!bool,
    remove: *const fn (userdata: ?*anyopaque, io: Io, job: Claimed) anyerror!void,
    release: *const fn (userdata: ?*anyopaque, io: Io, job: Claimed, next: Release) anyerror!void,
    // It failed for the last time.
    bury: *const fn (userdata: ?*anyopaque, io: Io, job: Claimed, err: anyerror) anyerror!void,
};

pub const Claim = struct {
    len: usize = 0,
    // When the next job is due; unused when `into` is full.
    next: ?i64 = null,
};

pub const Claimed = struct {
    id: []const u8,
    body: []const u8,
    attempt: u32,
    lease: i64,

    pub fn init(gpa: std.mem.Allocator, job: Claimed) std.mem.Allocator.Error!Claimed {
        var copy = job;
        copy.id = try gpa.dupe(u8, job.id);
        errdefer gpa.free(copy.id);
        copy.body = try gpa.dupe(u8, job.body);
        return copy;
    }

    pub fn deinit(job: Claimed, gpa: std.mem.Allocator) void {
        gpa.free(job.id);
        gpa.free(job.body);
    }
};

pub const Release = struct {
    run_at: i64,
    attempts: u32,
    err: ?anyerror = null,
};

pub const Message = struct {
    body: []const u8,
    delay: Io.Duration = .zero,
    binding: ?[]const u8 = null,
    tx: ?zx.Db = null,
};

pub const Options = struct {
    // On Cloudflare the consumer's `max_retries` and `dead_letter_queue` decide instead.
    retries: u32 = 3,
    // Before the first retry; doubles each time, up to an hour.
    backoff: Io.Duration = .fromSeconds(10),
    // The Cloudflare queue binding to send to, instead of the one in `QUEUE_URL`.
    binding: ?[]const u8 = null,

    const max_backoff: Io.Duration = .fromSeconds(60 * 60);

    pub fn delayAfter(options: Options, attempt: u32) Io.Duration {
        const doublings: u6 = @intCast(@min(attempt -| 1, 32));
        const wait = options.backoff.nanoseconds *| (@as(i96, 1) << doublings);
        return .{ .nanoseconds = std.math.clamp(wait, 0, max_backoff.nanoseconds) };
    }
};

pub const SendOptions = struct {
    delay: Io.Duration = .zero,
    // In a transaction, its handle: the job is sent if it commits.
    db: ?zx.Db = null,
};

pub const Job = struct {
    // The same on every attempt.
    id: []const u8,
    // 1 on the first.
    attempt: u32,
    trace: Telemetry.Trace,
};

pub const failing: Queue = .{ .vtable = &.{ .send = &failingSend } };

// Opens the queue named by the URI scheme, trying `own` before the built-in drivers:
//   memory:           Memory
//   db:jobs           Db, in the `jobs` table of `zx.db`
//   binding://JOBS    Wasm (host-provided, edge only)
pub fn open(gpa: std.mem.Allocator, io: Io, uri: std.Uri, own: []const Driver) !Queue {
    for ([_][]const Driver{ own, drivers }) |list| {
        for (list) |driver| if (std.mem.eql(u8, driver.scheme, uri.scheme)) return driver.open(gpa, io, uri);
    }
    return error.UnsupportedScheme;
}

pub fn deinit(q: Queue) void {
    if (q.vtable.close) |close| close(q.userdata);
}

pub fn send(q: Queue, io: Io, message: Message) Error!void {
    if (message.body.len > max_body_len) return error.TooLarge;
    if (message.tx) |tx| {
        if (!q.vtable.transactional or !tx.in_transaction) return error.TransactionUnsupported;
    }
    try q.vtable.send(q.userdata, io, message);
    const wake = q.wake orelse return;
    if (message.tx) |tx| {
        if (tx.after_commit) |after| after.wake = .{ .event = wake, .io = io };
    } else wake.set(io);
}

pub const Id = [32]u8;

pub fn newId(io: Io) Id {
    var bytes: [@sizeOf(Id) / 2]u8 = undefined;
    io.random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

pub fn dueAt(io: Io, delay: Io.Duration) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds() +| @max(delay.toMilliseconds(), 0);
}

pub fn of(comptime M: type) type {
    comptime jobs.checkRegistered(M);
    return struct {
        pub fn send(io: Io, comptime job: anytype, args: jobs.Args(M, job), options: SendOptions) Error!void {
            const gpa = zx.allocator;
            const body = try jobs.encode(gpa, M, job, args);
            defer gpa.free(body);
            const tx = if (options.db) |db| (if (db.in_transaction) db else null) else null;
            return zx.queue.send(io, .{
                .body = body,
                .delay = options.delay,
                .binding = jobs.optionsOf(M).binding,
                .tx = tx,
            });
        }
    };
}

fn failingSend(_: ?*anyopaque, _: Io, _: Message) Error!void {
    return error.Unavailable;
}
