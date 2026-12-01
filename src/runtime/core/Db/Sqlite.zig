const Sqlite = sqlite.Backend(Db);

const std = @import("std");
const sqlite = @import("db_sqlite");
const Db = @import("../Db.zig");

pub const OpenOptions = Sqlite.OpenOptions;
pub const FileControlValue = Sqlite.FileControlValue;

pub fn open(allocator: std.mem.Allocator, io: std.Io, location: std.Uri, options: OpenOptions) !Db {
    const database = try Sqlite.open(allocator, io, location, options);
    return if (options.telemetry) |t| database.traced(t.trace(io)) else database;
}

pub fn deserialize(allocator: std.mem.Allocator, io: std.Io, bytes: []const u8, options: OpenOptions) !Db {
    const database = try Sqlite.deserialize(allocator, io, bytes, options);
    return if (options.telemetry) |t| database.traced(t.trace(io)) else database;
}

pub const db = Sqlite.db;
pub const uri = sqlite.uri;
pub const from = Sqlite.from;
pub const serialize = Sqlite.serialize;
pub const loadExtension = Sqlite.loadExtension;
pub const fileControl = Sqlite.fileControl;
pub const nativeHandle = Sqlite.nativeHandle;
pub const declaredTypes = Sqlite.declaredTypes;
pub const nativeStatement = Sqlite.nativeStatement;
