const Postgres = postgres.Backend(Db);

const std = @import("std");
const postgres = @import("db_postgres");
const Db = @import("../Db.zig");

pub const OpenOptions = Postgres.OpenOptions;
pub const deserialize = Postgres.deserialize;

pub fn open(allocator: std.mem.Allocator, io: std.Io, location: std.Uri, options: OpenOptions) !Db {
    const database = try Postgres.open(allocator, io, location, options);
    return if (options.telemetry) |t| database.traced(t.trace(io)) else database;
}

pub const db = Postgres.db;
pub const from = Postgres.from;
pub const uri = postgres.uri;
