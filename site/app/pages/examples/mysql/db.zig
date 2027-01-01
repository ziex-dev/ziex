//! MySQL backend for the shared studio UI. URL from `zx.secrets` (`MYSQL_URL`).
const std = @import("std");
const zx = @import("zx");
const DbStudio = @import("kit").studio.Db;
const backend = @import("../DbStudio/backend.zig");

pub const title = "MySQL Studio";
pub const subtitle = "zx.Db.Mysql over server events.";
pub const input_id = "mysql-input";
pub const studio: DbStudio = .{ .engine = .mysql };
pub const highlighter = backend.highlighter;

var mu: std.Io.Mutex = .init;
var cached: ?zx.Db = null;

const persistent = backend.persistent;

pub fn open(io: std.Io) !zx.Db {
    if (comptime !zx.platform.isServer()) return error.Unsupported;

    try mu.lock(io);
    defer mu.unlock(io);
    if (cached) |db| return db;

    const url = try zx.secrets.require(persistent, "MYSQL_URL");
    defer persistent.free(url);

    // One connection: concurrent check/run requests queue on it instead of opening more.
    var database = try zx.Db.open(persistent, io, try .parse(url), .{ .max_pool_size = 1, .telemetry = zx.telemetry });
    errdefer database.deinit();
    try backend.seed(studio.engine, &database);
    cached = database;
    return database;
}
