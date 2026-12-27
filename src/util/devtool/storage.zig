// Protocol of the devtool's Storage panel: JSON requests, answered by the dev app for server
// storage (App/Server/Storage.zig) and by the inspected page for browser storage
// (ide/devtool's inspected.js). pkg/ui renders both.
const std = @import("std");
const zx = @import("../../root.zig");
const sqls = @import("sql.zig");

const Allocator = std.mem.Allocator;

pub const max_value_len = 1024 * 1024;
pub const max_rows = 1000;
// The most rows a page of a result can ask for.
pub const max_page_rows = 100_000;
pub const page_len = 500;

pub const Side = enum { server, browser };

pub const Kind = enum { db, kv, cache, bucket, fs, local_storage, session_storage, cookies, indexed_db, cache_storage };

pub const Engine = enum { sqlite, d1, postgres, mysql };

pub const Source = struct {
    // `<kind>` or `<kind>:<name>`.
    id: []const u8,
    kind: Kind,
    label: []const u8,
    writable: bool = false,
    deletable: bool = false,
    engine: ?Engine = null,
};

pub const Op = enum { sources, list, read, write, delete, query, check, apply };

pub const Encoding = enum { text, base64 };

pub const Request = struct {
    op: Op,
    source: []const u8 = "",
    // Directories end with `/`; the root is empty.
    path: []const u8 = "",
    // `list`: from the previous page's `Response.cursor`.
    cursor: []const u8 = "",
    // `write`
    value: []const u8 = "",
    // `query` and `check` go in order until one fails; `apply` is all or nothing.
    statements: []const Query = &.{},
    // `query` and `apply`: refuse statements that write.
    readonly: bool = false,
    // `query`: rows to send back per statement.
    limit: usize = max_rows,
};

pub const Query = struct {
    sql: []const u8,
    params: []const Cell = &.{},
    // `apply`: rows it must change, or everything is undone.
    expect: ?usize = null,
};

pub const Cell = zx.Db.Value;

pub const Entry = struct {
    name: []const u8,
    path: []const u8,
    dir: bool = false,
    size: ?u64 = null,
};

pub const Value = struct {
    // Empty for values that are too large or not text; see `encoding` and `size`.
    data: []const u8 = "",
    encoding: Encoding = .text,
    size: u64 = 0,
    truncated: bool = false,
    readonly: bool = false,
    type: ?[]const u8 = null,
    // Unix milliseconds.
    modified: ?i64 = null,

    pub fn of(arena: Allocator, bytes: []const u8) !Value {
        const cut = bytes[0..@min(bytes.len, max_value_len)];
        const end = textEnd(cut, cut.len < bytes.len);
        var value: Value = .{ .size = bytes.len, .truncated = cut.len < bytes.len };
        if (end) |n| {
            value.data = cut[0..n];
        } else {
            const encoder = std.base64.standard.Encoder;
            const buf = try arena.alloc(u8, encoder.calcSize(cut.len));
            value.data = encoder.encode(buf, cut);
            value.encoding = .base64;
        }
        return value;
    }

    // Length of the valid UTF-8, allowing a cut to split the last character.
    fn textEnd(bytes: []const u8, cut: bool) ?usize {
        if (std.mem.findScalar(u8, bytes, 0) != null) return null;
        if (std.unicode.utf8ValidateSlice(bytes)) return bytes.len;
        if (!cut) return null;
        for (1..@min(4, bytes.len + 1)) |n| {
            if (std.unicode.utf8ValidateSlice(bytes[0 .. bytes.len - n])) return bytes.len - n;
        }
        return null;
    }
};

pub const Statement = struct {
    columns: []const []const u8 = &.{},
    rows: []const []const Cell = &.{},
    // Rows the statement returned; `rows` stops at the limit.
    total: usize = 0,
    changes: usize = 0,
    micros: u64 = 0,
    err: ?Err = null,

    pub const Err = struct {
        message: []const u8,
        // Byte offset in the statement.
        offset: ?usize = null,
        // The database's own message, rather than an error name.
        detailed: bool = false,

        pub fn from(arena: Allocator, err: anyerror, diagnostics: *const zx.Db.Diagnostics) Err {
            const message = diagnostics.message() orelse return .{ .message = @errorName(err) };
            return .{ .message = arena.dupe(u8, message) catch @errorName(err), .offset = diagnostics.offset, .detailed = true };
        }
    };
};

pub const Response = struct {
    err: ?[]const u8 = null,
    sources: []const Source = &.{},
    entries: []const Entry = &.{},
    cursor: ?[]const u8 = null,
    value: ?Value = null,
    statements: []const Statement = &.{},

    pub fn stringify(self: Response, arena: Allocator) ![]const u8 {
        return std.json.Stringify.valueAlloc(arena, self, .{ .emit_null_optional_fields = false });
    }
};

// Answers `query`, `check` and `apply`.
pub fn database(db: *zx.Db, arena: Allocator, io: std.Io, engine: Engine, request: Request) !Response {
    if (request.readonly and request.op != .check) for (request.statements) |q| {
        if (!sqls.isRead(q.sql)) return .{ .statements = try arena.dupe(Statement, &.{.{ .err = .{ .message = "Read-only mode is on, so this statement didn't run." } }}) };
    };
    if (request.op == .apply) return .{ .statements = try arena.dupe(Statement, &.{apply(db, arena, io, engine, request.statements)}) };

    var out: std.ArrayList(Statement) = .empty;
    for (request.statements) |q| {
        const result: Statement = switch (request.op) {
            .query => exec(db, arena, io, q, @min(request.limit, max_page_rows)),
            .check => .{ .err = check(db, arena, engine, q.sql) },
            else => return error.UnsupportedOperation,
        };
        try out.append(arena, result);
        if (result.err != null) break;
    }
    return .{ .statements = out.items };
}

// `database` for a JSON request, always with a JSON response.
pub fn answer(db: *zx.Db, arena: Allocator, io: std.Io, engine: Engine, json: []const u8) []const u8 {
    const response = blk: {
        const request = std.json.parseFromSliceLeaky(Request, arena, json, .{ .ignore_unknown_fields = true }) catch break :blk Response{ .err = "Invalid request" };
        break :blk database(db, arena, io, engine, request) catch |err| Response{ .err = @errorName(err) };
    };
    return response.stringify(arena) catch "{\"err\":\"OutOfMemory\"}";
}

fn microsSince(io: std.Io, started: std.Io.Timestamp) u64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - started.nanoseconds, std.time.ns_per_us));
}

pub fn exec(db: *zx.Db, arena: Allocator, io: std.Io, query: Query, limit: usize) Statement {
    var diagnostics: zx.Db.Diagnostics = .{};
    const started = std.Io.Timestamp.now(io, .awake);
    var result = tryExec(db, arena, query, limit, &diagnostics) catch |err| Statement{ .err = .from(arena, err, &diagnostics) };
    result.micros = microsSince(io, started);
    return result;
}

fn bindings(query: Query) zx.Db.Bindings {
    return if (query.params.len == 0) .empty else .fromPositional(query.params);
}

fn tryExec(db: *zx.Db, arena: Allocator, query: Query, limit: usize, diagnostics: *zx.Db.Diagnostics) !Statement {
    var stmt = try db.prepare(query.sql, .{ .diagnostics = diagnostics });
    defer stmt.deinit();

    const names = try stmt.columnNames();
    if (names.len == 0) {
        // Backends without column metadata (e.g. D1 over wasm) report no columns for any statement.
        if (returnsRows(query.sql)) return execRows(&stmt, arena, bindings(query), limit);
        return .{ .changes = (try stmt.run(bindings(query))).changes };
    }
    const columns = try arena.alloc([]const u8, names.len);
    for (names, columns) |n, *c| c.* = try arena.dupe(u8, n);

    const values = try stmt.values(arena, bindings(query));
    const rows = try arena.alloc([]const Cell, @min(values.len, limit));
    for (values[0..rows.len], rows) |vals, *row| {
        const cells = try arena.alloc(Cell, vals.len);
        for (vals, cells) |v, *cell| cell.* = try portable(arena, v);
        row.* = cells;
    }
    return .{ .columns = columns, .rows = rows, .total = values.len };
}

fn execRows(stmt: *zx.Db.Statement, arena: Allocator, bound: zx.Db.Bindings, limit: usize) !Statement {
    const all = try stmt.all(arena, bound);
    if (all.len == 0) return .{ .columns = &.{"(no rows)"} };

    const columns = try arena.alloc([]const u8, all[0].fields.len);
    for (all[0].fields, columns) |f, *c| c.* = f.name;

    const rows = try arena.alloc([]const Cell, @min(all.len, limit));
    for (all[0..rows.len], rows) |r, *row| {
        const cells = try arena.alloc(Cell, r.fields.len);
        for (r.fields, cells) |f, *cell| cell.* = try portable(arena, f.value);
        row.* = cells;
    }
    return .{ .columns = columns, .rows = rows, .total = all.len };
}

// JSON has no infinities, and no text that isn't UTF-8.
fn portable(arena: Allocator, cell: Cell) !Cell {
    return switch (cell) {
        .float => |f| if (std.math.isFinite(f)) cell else .{ .text = try arena.print("{d}", .{f}) },
        .text => |t| if (std.unicode.utf8ValidateSlice(t)) cell else .{ .blob = t },
        else => cell,
    };
}

const conflict = "A row changed or disappeared since it was loaded, so nothing was saved. Refresh and try again.";

// Runs every statement in one transaction, undone when one fails or misses its `expect`.
pub fn apply(db: *zx.Db, arena: Allocator, io: std.Io, engine: Engine, queries: []const Query) Statement {
    var diagnostics: zx.Db.Diagnostics = .{};
    const started = std.Io.Timestamp.now(io, .awake);
    const result = if (engine == .d1) applyBatch(db, arena, queries, &diagnostics) else applyEach(db, queries, &diagnostics);
    const changes = result catch |err| return .{ .err = if (err == error.RowChanged) .{ .message = conflict, .detailed = true } else .from(arena, err, &diagnostics) };
    return .{ .changes = changes, .micros = microsSince(io, started) };
}

const Apply = struct {
    queries: []const Query,
    diagnostics: *zx.Db.Diagnostics,
    changes: usize = 0,

    fn run(self: *Apply, tx: zx.Db) !void {
        for (self.queries) |q| {
            var stmt = try tx.prepare(q.sql, .{ .diagnostics = self.diagnostics });
            defer stmt.deinit();
            const changes = (try stmt.run(bindings(q))).changes;
            if (q.expect) |n| if (changes != n) return error.RowChanged;
            self.changes += changes;
        }
    }
};

fn applyEach(db: *zx.Db, queries: []const Query, diagnostics: *zx.Db.Diagnostics) !usize {
    var ctx: Apply = .{ .queries = queries, .diagnostics = diagnostics };
    try db.transaction(.{}, &ctx, Apply.run);
    return ctx.changes;
}

// D1 has batches instead of transactions, so the check has to be a statement that fails.
pub fn applyBatch(db: *zx.Db, arena: Allocator, queries: []const Query, diagnostics: *zx.Db.Diagnostics) !usize {
    const marker = "row changed";
    var items: std.ArrayList(zx.Db.Batch.Item) = .empty;
    for (queries) |q| {
        try items.append(arena, .{ .kind = .run, .sql = q.sql, .bindings = bindings(q) });
        if (q.expect) |n| try items.append(arena, .{
            .kind = .rows,
            .sql = try arena.print("SELECT json(CASE WHEN changes() = {d} THEN '1' ELSE '{s}' END) AS ok", .{ n, marker }),
            .bindings = .empty,
        });
    }
    const results = db.execBatch(arena, items.items, .{ .diagnostics = diagnostics }) catch |err| {
        const message = diagnostics.message() orelse return err;
        return if (std.ascii.findIgnoreCase(message, "malformed JSON") != null) error.RowChanged else err;
    };
    var changes: usize = 0;
    for (results) |r| if (r == .run) {
        changes += r.run.changes;
    };
    return changes;
}

// Asks the database to parse and describe the statement without running it.
pub fn check(db: *zx.Db, arena: Allocator, engine: Engine, sql: []const u8) ?Statement.Err {
    var diagnostics: zx.Db.Diagnostics = .{};
    tryCheck(db, arena, engine, sql, &diagnostics) catch |err| return .from(arena, err, &diagnostics);
    return null;
}

fn tryCheck(db: *zx.Db, arena: Allocator, engine: Engine, sql: []const u8, diagnostics: *zx.Db.Diagnostics) !void {
    switch (engine) {
        // D1 prepares lazily, so ask SQLite to compile the statement via EXPLAIN without running it.
        .d1 => {
            const prefix = "EXPLAIN ";
            var stmt = try db.prepare(try std.mem.concat(arena, u8, &.{ prefix, sql }), .{ .diagnostics = diagnostics });
            defer stmt.deinit();
            // It wants a value for every placeholder.
            const nulls = try arena.alloc(Cell, sqls.paramCount(sql));
            @memset(nulls, .null);
            _ = stmt.all(arena, bindings(.{ .sql = sql, .params = nulls })) catch |err| {
                // Offsets include `prefix`; make them relative to `sql`.
                if (diagnostics.offset) |at| diagnostics.offset = if (at >= prefix.len) at - prefix.len else null;
                return err;
            };
        },
        .sqlite, .postgres, .mysql => {
            var stmt = try db.prepare(sql, .{ .diagnostics = diagnostics });
            defer stmt.deinit();
            _ = try stmt.columnNames();
        },
    }
}

fn returnsRows(sql: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, sql, " \t\r\n(");
    for ([_][]const u8{ "SELECT", "WITH", "PRAGMA", "EXPLAIN", "VALUES" }) |keyword| {
        if (std.ascii.startsWithIgnoreCase(trimmed, keyword)) return true;
    }
    return std.ascii.findIgnoreCase(sql, "RETURNING") != null;
}
