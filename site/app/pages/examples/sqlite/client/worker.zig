// SQLite REPL backend, run in its own Web Worker (see `zx.client.Worker`).
// The database lives in OPFS, so it survives reloads.
const Repl = @This();

const std = @import("std");
const zx = @import("zx");
const backend = @import("../../DbStudio/backend.zig");
const storage = zx.util.devtool.storage;

db: zx.Db,

pub fn init(gpa: std.mem.Allocator, io: std.Io) !Repl {
    var db: zx.Db = try .open(gpa, io, try .parse("sqlite:db/repl.db"), .{});
    try backend.seed(.sqlite, &db);
    return .{ .db = db };
}

// Answers one of the studio's requests, JSON both ways.
pub fn call(self: *Repl, gpa: std.mem.Allocator, io: std.Io, json: []const u8) error{OutOfMemory}![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return gpa.dupe(u8, storage.answer(&self.db, arena.allocator(), io, .sqlite, json));
}
