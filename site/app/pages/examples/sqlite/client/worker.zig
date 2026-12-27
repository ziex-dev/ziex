// SQLite REPL backend, run in its own Web Worker (see `zx.worker`).
// The database lives in OPFS, so it survives reloads.
const std = @import("std");
const zx = @import("zx");
const backend = @import("../../DbStudio/backend.zig");
const storage = zx.util.devtool.storage;

var db: zx.Db = undefined;

pub fn init() !void {
    db = try zx.Db.open(zx.allocator, zx.io.Web.io(), try .parse("sqlite:db/repl.db"), .{});
    try backend.seed(.sqlite, &db);
}

// Answers one of the studio's requests, JSON both ways.
pub fn call(gpa: std.mem.Allocator, json: []const u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return gpa.dupe(u8, storage.answer(&db, arena.allocator(), zx.io.Web.io(), .sqlite, json));
}
