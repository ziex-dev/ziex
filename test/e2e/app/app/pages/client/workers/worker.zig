// Runs in its own Web Worker, so SQLite stays out of the page's wasm.
const Notes = @This();

const std = @import("std");
const zx = @import("zx");

// OPFS lets one tab at a time open the database, so every tab shares one worker.
pub const options: zx.client.Worker.Options = .{ .instances = .one };

pub const Error = error{ SaveFailed, CountFailed };

db: zx.Db,

pub fn init(gpa: std.mem.Allocator, io: std.Io) !Notes {
    const db: zx.Db = try .open(gpa, io, try .parse("sqlite:db/notes.db"), .{});
    _ = try db.run("CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)", .empty);
    return .{ .db = db };
}

pub fn add(self: *Notes, io: std.Io, body: []const u8) Error!i64 {
    _ = self.db.run("INSERT INTO notes (body) VALUES (?1)", .{body}) catch |err| {
        std.log.err("add note: {t}", .{err});
        return error.SaveFailed;
    };
    return self.count(io);
}

pub fn count(self: *Notes, _: std.Io) Error!i64 {
    var arena: std.heap.ArenaAllocator = .init(zx.allocator);
    defer arena.deinit();
    const row = self.db.get(arena.allocator(), "SELECT count(*) AS n FROM notes", .empty) catch |err| {
        std.log.err("count notes: {t}", .{err});
        return error.CountFailed;
    };
    return (row orelse return 0).int("n");
}
