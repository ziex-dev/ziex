const Db = @This();

const std = @import("std");
const zx = @import("../../../root.zig");
const Queue = @import("../Queue.zig");
const Sql = @import("Db/Sql.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zx_queue);

db: zx.Db,
arena: std.heap.ArenaAllocator,
sql: Sql,
created: std.atomic.Value(bool) = .init(false),

pub const driver: Queue.Driver = .{ .scheme = "db", .open = &open };

// `db:<table>`, in `zx.db`.
fn open(gpa: Allocator, _: Io, uri: std.Uri) !Queue {
    if (uri.host != null or uri.query != null or uri.fragment != null) return error.InvalidUrl;
    const table = try gpa.print("{f}", .{std.fmt.alt(uri.path, .formatRaw)});
    defer gpa.free(table);
    const d = try gpa.create(Db);
    errdefer gpa.destroy(d);
    d.* = try .init(gpa, zx.db, table);
    return d.queue();
}

fn close(userdata: ?*anyopaque) void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    const gpa = d.arena.child_allocator;
    d.deinit();
    gpa.destroy(d);
}

// `db` stays the caller's, and comes from `zx.Db.open`.
pub fn init(gpa: Allocator, db: zx.Db, table: []const u8) !Db {
    const backend = db.backend orelse return error.DatabaseNotEnabled;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const sql: Sql = try .init(arena.allocator(), backend, table);
    return .{ .db = db, .arena = arena, .sql = sql };
}

pub fn deinit(d: *Db) void {
    d.arena.deinit();
    d.* = undefined;
}

pub fn queue(d: *Db) Queue {
    return .{ .userdata = d, .vtable = &.{ .send = &send, .store = &.{
        .claim = &claim,
        .renew = &renew,
        .remove = &remove,
        .release = &release,
        .bury = &bury,
    }, .close = &close } };
}

fn send(userdata: ?*anyopaque, io: Io, message: Queue.Message) Queue.Error!void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    d.insert(io, message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {
            log.err("couldn't store a job: {t}", .{err});
            return error.SendFailed;
        },
    };
}

fn insert(d: *Db, io: Io, message: Queue.Message) !void {
    try d.ensureTable();
    const id = Queue.newId(io);
    _ = try d.db.run(d.sql.insert, .{ @as([]const u8, &id), message.body, Queue.dueAt(io, message.delay) });
}

fn ensureTable(d: *Db) !void {
    if (d.created.load(.acquire)) return;
    for (d.sql.create) |statement| _ = try d.db.run(statement, .{});
    d.created.store(true, .release);
}

// `run_at` is also the lease: claiming a job moves it ahead, so a job whose server died comes
// back once it passes. Each write names the `run_at` it expects, so one server wins.
fn claim(userdata: ?*anyopaque, gpa: Allocator, _: Io, now: i64, lease: i64) !Queue.Claim {
    const d: *Db = @ptrCast(@alignCast(userdata));
    try d.ensureTable();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    while (true) : (_ = arena_state.reset(.retain_capacity)) {
        const row = try d.db.get(arena, d.sql.next, .{}) orelse return .{ .none = null };
        const run_at = row.int("run_at");
        if (run_at > now) return .{ .none = run_at };

        const attempt: u32 = std.math.lossyCast(u32, row.int("attempts") +| 1);
        const id = row.text("id");
        const taken = try d.db.run(d.sql.take, .{ lease, attempt, id, run_at });
        if (taken.changes == 0) continue;
        return .{ .job = try .init(gpa, .{ .id = id, .body = row.text("body"), .attempt = attempt, .lease = lease }) };
    }
}

fn renew(userdata: ?*anyopaque, _: Io, job: Queue.Claimed, lease: i64) !bool {
    const d: *Db = @ptrCast(@alignCast(userdata));
    const result = try d.db.run(d.sql.renew, .{ lease, job.id, job.lease });
    return result.changes > 0;
}

fn release(userdata: ?*anyopaque, _: Io, job: Queue.Claimed, next: Queue.Release) !void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    _ = try d.db.run(d.sql.release, .{ next.run_at, next.attempts, errorName(next.err), job.id, job.lease });
}

fn remove(userdata: ?*anyopaque, _: Io, job: Queue.Claimed) !void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    _ = try d.db.run(d.sql.remove, .{ job.id, job.lease });
}

fn bury(userdata: ?*anyopaque, _: Io, job: Queue.Claimed, err: anyerror) !void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    _ = try d.db.run(d.sql.bury, .{ errorName(err), job.id, job.lease });
}

fn errorName(err: ?anyerror) ?[]const u8 {
    const name = @errorName(err orelse return null);
    return name[0..@min(name.len, Sql.max_error_len)];
}
