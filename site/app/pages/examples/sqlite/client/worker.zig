// SQLite REPL backend, run in its own Web Worker (see `zx.worker`).
// The database lives in OPFS, so it survives reloads.
const std = @import("std");
const zx = @import("zx");
const DbStudio = @import("../../DbStudio.zig");
const studio: DbStudio = .{ .engine = .sqlite };

var db: zx.Db = undefined;

pub fn init() !void {
    db = try zx.Db.open(zx.allocator, zx.io.Web.io(), try .parse("sqlite:db/repl.db"), .{});
    try studio.seed(&db);
}

pub fn run(gpa: std.mem.Allocator, src: []const u8) ![]const DbStudio.Result {
    return DbStudio.execAll(&db, gpa, zx.io.Web.io(), src);
}

pub fn schema(gpa: std.mem.Allocator) ![]const DbStudio.Table {
    return studio.schema(&db, gpa);
}

pub fn check(gpa: std.mem.Allocator, src: []const u8) !?DbStudio.Diagnostic {
    return studio.diagnose(&db, gpa, src);
}
