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
    return .{ .userdata = d, .vtable = &.{ .send = &send, .transactional = true, .store = &.{
        .claim = &claim,
        .renew = &renew,
        .remove = &remove,
        .release = &release,
        .bury = &bury,
    }, .close = &close } };
}

fn send(userdata: ?*anyopaque, io: Io, message: Queue.Message) Queue.Error!void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    if (message.tx) |tx| if (tx.backend != d.db.backend) return error.TransactionUnsupported;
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
    const db = message.tx orelse d.db;
    try d.ensureTable(db);
    const id = Queue.newId(io);
    _ = try db.run(d.sql.insert, .{
        .id = @as([]const u8, &id),
        .body = message.body,
        .run_at = Queue.dueAt(io, message.delay),
    });
}

fn ensureTable(d: *Db, db: zx.Db) !void {
    if (d.created.load(.acquire)) return;
    // MySQL commits the transaction on DDL.
    const on = if (d.db.backend == .mysql) d.db else db;
    for (d.sql.create) |statement| _ = try on.run(statement, .{});
    if (!on.in_transaction) d.created.store(true, .release);
}

// `run_at` is also the lease: claiming a job moves it ahead, so a job whose server died comes
// back once it passes.
fn claim(userdata: ?*anyopaque, gpa: Allocator, _: Io, now: i64, lease: i64, into: []Queue.Claimed) !Queue.Claim {
    const d: *Db = @ptrCast(@alignCast(userdata));
    try d.ensureTable(d.db);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const due = try d.nextDue(arena) orelse return .{};
    if (due > now) return .{ .next = due };

    const max: i64 = @intCast(into.len);
    const rows = if (d.sql.take == null)
        try d.db.all(arena, d.sql.claim, .{ .now = now, .lease = lease, .max = max })
    else
        try d.db.all(arena, d.sql.claim, .{ .now = now, .max = max });

    var len: usize = 0;
    errdefer for (into[0..len]) |job| job.deinit(gpa);
    for (rows) |row| {
        const id = row.text("id");
        if (d.sql.take) |take| {
            const taken = try d.db.run(take, .{ .lease = lease, .id = id, .run_at = row.int("run_at") });
            if (taken.changes == 0) continue;
        }
        into[len] = try .init(gpa, .{
            .id = id,
            .body = row.text("body"),
            .attempt = std.math.lossyCast(u32, row.int("attempts")),
            .lease = lease,
        });
        len += 1;
    }
    return .{ .len = len, .next = if (len < into.len) try d.nextDue(arena) else null };
}

fn nextDue(d: *Db, arena: Allocator) !?i64 {
    const row = try d.db.get(arena, d.sql.next, .{}) orelse return null;
    return row.int("run_at");
}

fn renew(userdata: ?*anyopaque, _: Io, job: Queue.Claimed, lease: i64) !bool {
    const d: *Db = @ptrCast(@alignCast(userdata));
    const result = try d.db.run(d.sql.renew, .{ .run_at = lease, .id = job.id, .lease = job.lease });
    return result.changes > 0;
}

fn release(userdata: ?*anyopaque, _: Io, job: Queue.Claimed, next: Queue.Release) !void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    _ = try d.db.run(d.sql.release, .{
        .run_at = next.run_at,
        .attempts = next.attempts,
        .@"error" = errorName(next.err),
        .id = job.id,
        .lease = job.lease,
    });
}

fn remove(userdata: ?*anyopaque, _: Io, job: Queue.Claimed) !void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    _ = try d.db.run(d.sql.remove, .{ .id = job.id, .lease = job.lease });
}

fn bury(userdata: ?*anyopaque, _: Io, job: Queue.Claimed, err: anyerror) !void {
    const d: *Db = @ptrCast(@alignCast(userdata));
    _ = try d.db.run(d.sql.bury, .{ .@"error" = errorName(err), .id = job.id, .lease = job.lease });
}

fn errorName(err: ?anyerror) ?[]const u8 {
    const name = @errorName(err orelse return null);
    return name[0..@min(name.len, Sql.max_error_len)];
}
