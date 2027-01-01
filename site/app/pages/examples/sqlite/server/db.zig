const std = @import("std");
const zx = @import("zx");
const DbStudio = @import("kit").studio.Db;
const backend = @import("../../DbStudio/backend.zig");

pub const title = "SQLite Studio (server)";
pub const subtitle = "zx.Db.Wasm (Cloudflare D1) on wasi, zx.Db.Sqlite natively, over server events.";
pub const input_id = "sqlite-server-input";
pub const studio: DbStudio = .{ .engine = if (zx.platform.isWasmServer()) .d1 else .sqlite };
pub const highlighter = backend.highlighter;

var mu: std.Io.Mutex = .init;
var cached: ?zx.Db = null;
var next_check: i64 = 0;

const reset_key = "examples:d1:reset";
const reset_every: std.Io.Duration = .fromSeconds(60 * 60);
const check_every_s = 60;

const persistent = backend.persistent;

pub fn open(io: std.Io) !zx.Db {
    if (comptime !zx.platform.isServer()) return error.Unsupported;

    try mu.lock(io);
    defer mu.unlock(io);

    var database = cached orelse blk: {
        var database: zx.Db = if (comptime zx.platform.isWasmServer())
            try zx.Db.open(persistent, io, try .parse("binding://DB_STUDIO"), .{ .telemetry = zx.telemetry })
        else
            try zx.Db.open(persistent, io, try .parse("sqlite::memory:"), .{ .telemetry = zx.telemetry });
        try backend.seed(studio.engine, &database);
        cached = database;
        break :blk database;
    };

    const now: i64 = @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
    if (now >= next_check) {
        next_check = now + check_every_s;
        maybeReset(persistent, &database) catch |err| std.log.warn("d1 studio reset failed: {t}", .{err});
    }
    return database;
}

/// The reset marker lives in KV (unreachable from SQL) with a TTL; once it
/// expires the next request wipes and re-seeds the db.
fn maybeReset(gpa: std.mem.Allocator, database: *zx.Db) !void {
    if (try zx.kv.get(gpa, reset_key)) |v| return gpa.free(v);
    try zx.kv.put(reset_key, "1", .{ .ttl = reset_every });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const objects = try database.all(arena,
        \\SELECT type, name FROM sqlite_master
        \\WHERE type IN ('view', 'table')
        \\  AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '\_cf\_%' ESCAPE '\'
        \\ORDER BY type = 'table'
    , .empty);
    // Second pass catches tables whose drop failed on a foreign key.
    for (0..2) |_| for (objects) |obj| {
        const name = try std.mem.replaceOwned(u8, arena, obj.text("name"), "\"", "\"\"");
        const sql = try arena.print("DROP {s} IF EXISTS \"{s}\"", .{ obj.text("type"), name });
        _ = database.run(sql, .empty) catch {};
    };
    try backend.seed(studio.engine, database);
}
