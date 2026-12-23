// Runs in its own Web Worker (see `zx.worker`), so SQLite stays out of the page's wasm
// and its database lives in OPFS behind sync access handles.
const std = @import("std");
const zx = @import("zx");

// OPFS lets one tab at a time open the database, so every tab shares one worker.
pub const options: zx.Worker.Options = .{ .instances = .one };

var db: zx.Db = undefined;

pub fn init() !void {
    db = try zx.Db.open(zx.allocator, zx.io.Web.io(), try .parse("sqlite:db/notes.db"), .{});
    _ = try db.run("CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)", .empty);
}

pub fn add(body: []const u8) !i64 {
    _ = try db.run("INSERT INTO notes (body) VALUES (?1)", .{body});
    return try count();
}

pub fn count() !i64 {
    var arena: std.heap.ArenaAllocator = .init(zx.allocator);
    defer arena.deinit();
    const row = (try db.get(arena.allocator(), "SELECT count(*) AS n FROM notes", .empty)) orelse return 0;
    return row.int("n");
}
