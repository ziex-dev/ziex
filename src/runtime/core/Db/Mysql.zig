const Mysql = mysql.Backend(Db);

const std = @import("std");
const mysql = @import("db_mysql");
const Db = @import("../Db.zig");

pub const OpenOptions = Mysql.OpenOptions;
pub const deserialize = Mysql.deserialize;

pub fn open(allocator: std.mem.Allocator, io: std.Io, location: std.Uri, options: OpenOptions) !Db {
    const database = try Mysql.open(allocator, io, location, options);
    return if (options.telemetry) |t| database.traced(t.trace(io)) else database;
}

pub const db = Mysql.db;
pub const from = Mysql.from;
pub const uri = mysql.uri;
