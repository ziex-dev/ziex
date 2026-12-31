const Sql = @This();

const std = @import("std");
const zx = @import("../../../../root.zig");

const Allocator = std.mem.Allocator;

create: []const []const u8,
insert: []const u8,
next: []const u8,
take: []const u8,
renew: []const u8,
release: []const u8,
remove: []const u8,
bury: []const u8,

pub const max_error_len = 255;
// Postgres allows 63 bytes, and the index adds `_due`.
const max_table_len = 59;

pub fn init(arena: Allocator, backend: zx.Db.Backend, table: []const u8) !Sql {
    if (!isTableName(table)) return error.InvalidTableName;
    return switch (backend) {
        // @sql()
        .sqlite => build(arena, table, &.{
            \\CREATE TABLE IF NOT EXISTS {[table]s} (
            \\  id       TEXT PRIMARY KEY,
            \\  body     TEXT NOT NULL,
            \\  attempts INTEGER NOT NULL DEFAULT 0,
            \\  run_at   INTEGER NOT NULL,
            \\  dead     INTEGER NOT NULL DEFAULT 0,
            \\  error    TEXT
            \\)
            ,
            \\CREATE INDEX IF NOT EXISTS {[table]s}_due ON {[table]s} (dead, run_at)
        }),
        .postgres => build(arena, table, &.{
            \\CREATE TABLE IF NOT EXISTS {[table]s} (
            \\  id       TEXT PRIMARY KEY,
            \\  body     TEXT NOT NULL,
            \\  attempts BIGINT NOT NULL DEFAULT 0,
            \\  run_at   BIGINT NOT NULL,
            \\  dead     INTEGER NOT NULL DEFAULT 0,
            \\  error    TEXT
            \\)
            ,
            \\CREATE INDEX IF NOT EXISTS {[table]s}_due ON {[table]s} (dead, run_at)
        }),
        // It has no `CREATE INDEX IF NOT EXISTS`, and its TEXT ends at 64 KB.
        .mysql => build(arena, table, &.{
            \\CREATE TABLE IF NOT EXISTS {[table]s} (
            \\  id       CHAR(32) PRIMARY KEY,
            \\  body     MEDIUMTEXT NOT NULL,
            \\  attempts BIGINT NOT NULL DEFAULT 0,
            \\  run_at   BIGINT NOT NULL,
            \\  dead     INTEGER NOT NULL DEFAULT 0,
            \\  error    VARCHAR(255),
            \\  INDEX {[table]s}_due (dead, run_at)
            \\)
        }),
        // Nothing on edge stays up to run its jobs.
        .binding => error.Unsupported,
    };
}

fn build(arena: Allocator, table: []const u8, comptime create: []const []const u8) Allocator.Error!Sql {
    const statements = try arena.alloc([]const u8, create.len);
    inline for (statements, create) |*statement, template| statement.* = try named(arena, table, template);
    return .{
        .create = statements,
        // @sql()
        .insert = try named(arena, table,
            \\INSERT INTO {[table]s} (id, body, run_at)
            \\VALUES (?, ?, ?)
        ),
        .next = try named(arena, table,
            \\SELECT id, body, attempts, run_at
            \\FROM {[table]s}
            \\WHERE dead = 0
            \\ORDER BY run_at
            \\LIMIT 1
        ),
        .take = try named(arena, table,
            \\UPDATE {[table]s}
            \\SET run_at = ?, attempts = ?
            \\WHERE id = ? AND run_at = ? AND dead = 0
        ),
        .renew = try named(arena, table,
            \\UPDATE {[table]s}
            \\SET run_at = ?
            \\WHERE id = ? AND run_at = ?
        ),
        .release = try named(arena, table,
            \\UPDATE {[table]s}
            \\SET run_at = ?, attempts = ?, error = ?
            \\WHERE id = ? AND run_at = ?
        ),
        .remove = try named(arena, table,
            \\DELETE FROM {[table]s}
            \\WHERE id = ? AND run_at = ?
        ),
        .bury = try named(arena, table,
            \\UPDATE {[table]s}
            \\SET dead = 1, error = ?
            \\WHERE id = ? AND run_at = ?
        ),
    };
}

fn named(arena: Allocator, table: []const u8, comptime template: []const u8) Allocator.Error![]const u8 {
    return arena.print(template, .{ .table = table });
}

fn isTableName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_table_len or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}
