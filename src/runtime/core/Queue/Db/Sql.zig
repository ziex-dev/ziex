// `:name` is the placeholder that every database takes.
const Sql = @This();

const std = @import("std");
const zx = @import("../../../../root.zig");

const Allocator = std.mem.Allocator;

create: []const []const u8,
insert: []const u8,
next: []const u8,
claim: []const u8,
take: ?[]const u8,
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
        .sqlite => build(arena, table, .{ .claim =
            \\UPDATE {[table]s}
            \\SET run_at = :lease, attempts = attempts + 1
            \\WHERE id IN (
            \\  SELECT id
            \\  FROM {[table]s}
            \\  WHERE dead = 0 AND run_at <= :now
            \\  ORDER BY run_at
            \\  LIMIT :max
            \\)
            \\RETURNING id, body, attempts
        }, &.{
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
        .postgres => build(arena, table, .{ .claim =
            \\WITH due AS (
            \\  SELECT id
            \\  FROM {[table]s}
            \\  WHERE dead = 0 AND run_at <= :now
            \\  ORDER BY run_at
            \\  LIMIT :max
            \\  FOR UPDATE SKIP LOCKED
            \\)
            \\UPDATE {[table]s} AS job
            \\SET run_at = :lease, attempts = job.attempts + 1
            \\FROM due
            \\WHERE job.id = due.id
            \\RETURNING job.id, job.body, job.attempts
        }, &.{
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
        .mysql => build(arena, table, .{
            .claim =
            \\SELECT id, body, attempts + 1 AS attempts, run_at
            \\FROM {[table]s}
            \\WHERE dead = 0 AND run_at <= :now
            \\ORDER BY run_at
            \\LIMIT :max
            ,
            .take =
            \\UPDATE {[table]s}
            \\SET run_at = :lease, attempts = attempts + 1
            \\WHERE id = :id AND run_at = :run_at AND dead = 0
            ,
        }, &.{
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

const Claiming = struct { claim: []const u8, take: ?[]const u8 = null };

fn build(arena: Allocator, table: []const u8, comptime claiming: Claiming, comptime create: []const []const u8) Allocator.Error!Sql {
    const statements = try arena.alloc([]const u8, create.len);
    inline for (statements, create) |*statement, template| statement.* = try named(arena, table, template);
    return .{
        .create = statements,
        // @sql()
        .insert = try named(arena, table,
            \\INSERT INTO {[table]s} (id, body, run_at)
            \\VALUES (:id, :body, :run_at)
        ),
        .next = try named(arena, table,
            \\SELECT run_at
            \\FROM {[table]s}
            \\WHERE dead = 0
            \\ORDER BY run_at
            \\LIMIT 1
        ),
        .claim = try named(arena, table, claiming.claim),
        .take = if (claiming.take) |take| try named(arena, table, take) else null,
        .renew = try named(arena, table,
            \\UPDATE {[table]s}
            \\SET run_at = :run_at
            \\WHERE id = :id AND run_at = :lease
        ),
        .release = try named(arena, table,
            \\UPDATE {[table]s}
            \\SET run_at = :run_at, attempts = :attempts, error = :error
            \\WHERE id = :id AND run_at = :lease
        ),
        .remove = try named(arena, table,
            \\DELETE FROM {[table]s}
            \\WHERE id = :id AND run_at = :lease
        ),
        .bury = try named(arena, table,
            \\UPDATE {[table]s}
            \\SET dead = 1, error = :error
            \\WHERE id = :id AND run_at = :lease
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
