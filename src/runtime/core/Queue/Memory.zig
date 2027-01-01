const Memory = @This();

const std = @import("std");
const Queue = @import("../Queue.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

// Forgets its jobs when the app stops.
gpa: Allocator,
mutex: Io.Mutex = .init,
jobs: std.ArrayList(Stored) = .empty,

const Stored = struct {
    id: Queue.Id,
    body: []u8,
    attempts: u32 = 0,
    run_at: i64,
};

pub const driver: Queue.Driver = .{ .scheme = "memory", .open = &open };

// `memory:`
fn open(gpa: Allocator, _: Io, uri: std.Uri) !Queue {
    if (uri.host != null or !uri.path.isEmpty() or uri.query != null or uri.fragment != null) return error.InvalidUrl;
    const m = try gpa.create(Memory);
    m.* = .init(gpa);
    return m.queue();
}

fn close(userdata: ?*anyopaque) void {
    const m: *Memory = @ptrCast(@alignCast(userdata));
    const gpa = m.gpa;
    m.deinit();
    gpa.destroy(m);
}

pub fn init(gpa: Allocator) Memory {
    return .{ .gpa = gpa };
}

pub fn deinit(m: *Memory) void {
    for (m.jobs.items) |job| m.gpa.free(job.body);
    m.jobs.deinit(m.gpa);
    m.* = undefined;
}

pub fn queue(m: *Memory) Queue {
    return .{ .userdata = m, .vtable = &.{ .send = &send, .store = &.{
        .claim = &claim,
        .renew = &renew,
        .remove = &remove,
        .release = &release,
        .bury = &bury,
    }, .close = &close } };
}

pub fn count(m: *Memory, io: Io) usize {
    m.mutex.lockUncancelable(io);
    defer m.mutex.unlock(io);
    return m.jobs.items.len;
}

// For tests: runs the jobs waiting now, whatever their delay, and returns the first error.
// `queues` has a declaration for each queue file: `struct { pub const jobs = @import("queue.zig"); }`.
pub fn run(m: *Memory, comptime queues: type, io: Io) !void {
    var left = m.count(io);
    while (left > 0) : (left -= 1) {
        var claimed: [1]Queue.Claimed = undefined;
        if ((try claim(m, m.gpa, io, std.math.maxInt(i64) - 1, std.math.maxInt(i64), &claimed)).len == 0) return;
        const job = claimed[0];
        defer job.deinit(m.gpa);
        try remove(m, io, job);
        switch (Queue.jobs.execute(queues, m.gpa, io, job.id, job.attempt, job.body)) {
            .done => {},
            .canceled => return error.Canceled,
            .failed => |failed| return failed.err,
        }
    }
}

fn send(userdata: ?*anyopaque, io: Io, message: Queue.Message) Queue.Error!void {
    const m: *Memory = @ptrCast(@alignCast(userdata));
    const body = try m.gpa.dupe(u8, message.body);
    errdefer m.gpa.free(body);
    try m.mutex.lock(io);
    defer m.mutex.unlock(io);
    try m.jobs.append(m.gpa, .{
        .id = Queue.newId(io),
        .body = body,
        .run_at = Queue.dueAt(io, message.delay),
    });
}

fn claim(userdata: ?*anyopaque, gpa: Allocator, io: Io, now: i64, lease: i64, into: []Queue.Claimed) !Queue.Claim {
    const m: *Memory = @ptrCast(@alignCast(userdata));
    try m.mutex.lock(io);
    defer m.mutex.unlock(io);
    var len: usize = 0;
    errdefer for (into[0..len]) |job| job.deinit(gpa);
    while (len < into.len) : (len += 1) {
        const job = m.first() orelse return .{ .len = len };
        if (job.run_at > now) return .{ .len = len, .next = job.run_at };
        into[len] = try .init(gpa, .{ .id = &job.id, .body = job.body, .attempt = job.attempts + 1, .lease = lease });
        job.attempts += 1;
        job.run_at = lease;
    }
    return .{ .len = len };
}

fn first(m: *Memory) ?*Stored {
    var found: ?*Stored = null;
    for (m.jobs.items) |*job| {
        if (found == null or job.run_at < found.?.run_at) found = job;
    }
    return found;
}

fn renew(userdata: ?*anyopaque, io: Io, job: Queue.Claimed, lease: i64) !bool {
    const m: *Memory = @ptrCast(@alignCast(userdata));
    try m.mutex.lock(io);
    defer m.mutex.unlock(io);
    const at = m.find(job) orelse return false;
    m.jobs.items[at].run_at = lease;
    return true;
}

fn release(userdata: ?*anyopaque, io: Io, job: Queue.Claimed, next: Queue.Release) !void {
    const m: *Memory = @ptrCast(@alignCast(userdata));
    try m.mutex.lock(io);
    defer m.mutex.unlock(io);
    const at = m.find(job) orelse return;
    m.jobs.items[at].attempts = next.attempts;
    m.jobs.items[at].run_at = next.run_at;
}

fn remove(userdata: ?*anyopaque, io: Io, job: Queue.Claimed) !void {
    const m: *Memory = @ptrCast(@alignCast(userdata));
    try m.mutex.lock(io);
    defer m.mutex.unlock(io);
    const at = m.find(job) orelse return;
    m.gpa.free(m.jobs.orderedRemove(at).body);
}

fn bury(userdata: ?*anyopaque, io: Io, job: Queue.Claimed, _: anyerror) !void {
    const m: *Memory = @ptrCast(@alignCast(userdata));
    return remove(m, io, job);
}

fn find(m: *Memory, job: Queue.Claimed) ?usize {
    for (m.jobs.items, 0..) |stored, i| {
        if (std.mem.eql(u8, &stored.id, job.id) and stored.run_at == job.lease) return i;
    }
    return null;
}
