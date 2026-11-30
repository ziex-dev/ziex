const Postgres = postgres.Backend(Db);

const std = @import("std");
const postgres = @import("db_postgres");
const Db = @import("../Db.zig");

pub const OpenOptions = Postgres.OpenOptions;
pub const deserialize = Postgres.deserialize;

pub fn open(allocator: std.mem.Allocator, io: std.Io, location: []const u8, options: OpenOptions) !Db {
    const database = try Postgres.open(allocator, io, location, options);
    return if (options.log) |l| database.withLog(io, l) else database;
}

pub const db = Postgres.db;
pub const from = Postgres.from;
pub const uri = postgres.uri;
