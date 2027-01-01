const Db = @This();

const std = @import("std");
const zx = @import("../../root.zig");
const builtin = @import("builtin");
const Wire = @import("Wire.zig");
const Telemetry = @import("Telemetry.zig");

userdata: ?*anyopaque = null,
vtable: *const VTable,
// Where this handle's operations go as `db` spans; set by `traced`/`OpenOptions.telemetry`
// and carried to statements, sessions and transaction handles.
trace: ?Telemetry.Trace = null,
// Set by `open`.
backend: ?Backend = null,
// Set on the handle a transaction callback gets.
in_transaction: bool = false,
after_commit: ?*AfterCommit = null,

pub const Sqlite = @import("Db/Sqlite.zig");
pub const Wasm = @import("Db/Wasm.zig");
pub const Postgres = @import("Db/Postgres.zig");
pub const Mysql = @import("Db/Mysql.zig");
const Spans = @import("Db/Spans.zig");
pub const Batch = @import("Db/Batch.zig");
pub const query = Batch.query;

pub const Error = error{
    Unimplemented,
    Closed,
    Busy,
    InvalidQuery,
    InvalidBindings,
    InvalidState,
    Unsupported,
    WrongBackend,
    OpenFailed,
    QueryFailed,
    RunFailed,
    InvalidUrl,
    UnsupportedScheme,
    BackendNotEnabled,
};

pub const OpenOptions = struct {
    readonly: bool = false,
    create: bool = true,
    max_pool_size: usize = 5,
    telemetry: ?Telemetry = null,
};

pub const Backend = enum {
    sqlite,
    postgres,
    mysql,
    binding,

    pub fn fromScheme(scheme: []const u8) ?Backend {
        const map = std.StaticStringMap(Backend).initComptime(.{
            .{ "sqlite", .sqlite },
            .{ "postgres", .postgres },
            .{ "postgresql", .postgres },
            .{ "mysql", .mysql },
            .{ "mysql2", .mysql },
            .{ "mariadb", .mysql },
            .{ "binding", .binding },
        });
        return map.get(scheme);
    }

    // Linked into this build; the others return `BackendNotEnabled`.
    pub fn enabled(self: Backend) bool {
        const linked = @import("zx_db");
        const wasm_server = zx.platform.isWasmServer();
        return switch (self) {
            .sqlite => linked.sqlite and !wasm_server,
            .postgres => linked.postgres and !wasm_server,
            .mysql => linked.mysql and !wasm_server,
            .binding => wasm_server,
        };
    }
};

// Opens the backend named by the URI scheme:
//   sqlite:data/app.db, sqlite::memory:      Sqlite
//   postgres://user:pass@host:5432/app       Postgres
//   mysql://user:pass@host:3306/app          Mysql
//   binding://DB                             Wasm (host-provided, edge only)
pub fn open(allocator: std.mem.Allocator, io: std.Io, uri: std.Uri, options: OpenOptions) !Db {
    const backend = Backend.fromScheme(uri.scheme) orelse return Error.UnsupportedScheme;
    switch (backend) {
        inline else => |b| {
            if (comptime !b.enabled()) return Error.BackendNotEnabled;
            var db: Db = try switch (b) {
                .sqlite => Sqlite.open(allocator, io, uri, .fromGeneric(options)),
                .postgres => Postgres.open(allocator, io, uri, options),
                .mysql => Mysql.open(allocator, io, uri, options),
                .binding => Wasm.open(allocator, io, uri, options),
            };
            db.backend = b;
            return db;
        },
    }
}

// Checks `uri` against its backend's grammar without connecting.
pub fn check(allocator: std.mem.Allocator, uri: std.Uri) !void {
    const backend = Backend.fromScheme(uri.scheme) orelse return Error.UnsupportedScheme;
    switch (backend) {
        inline else => |b| {
            if (comptime !b.enabled()) return Error.BackendNotEnabled else switch (b) {
                .sqlite => {
                    var location = try Sqlite.uri.parse(allocator, uri);
                    location.deinit(allocator);
                },
                .postgres => {
                    var config = try Postgres.uri.parse(allocator, uri);
                    config.deinit();
                },
                .mysql => {
                    var config = try Mysql.uri.parse(allocator, uri);
                    config.deinit();
                },
                .binding => allocator.free(try Wasm.bindingName(allocator, uri)),
            }
        },
    }
}

pub const TransactionMode = enum {
    deferred,
    immediate,
    exclusive,
};

pub const TransactionOptions = struct {
    mode: TransactionMode = .deferred,
};

pub const AfterCommit = struct {
    wake: ?struct { event: *std.Io.Event, io: std.Io } = null,
};

pub const ColumnType = enum {
    integer,
    float,
    text,
    blob,
    null,
    unknown,
};

pub const Value = Wire.Value;

pub const Field = struct {
    name: []const u8,
    value: Value,
};

pub const Row = struct {
    fields: []const Field,

    pub fn get(self: Row, name: []const u8) ?Value {
        for (self.fields) |field| {
            if (std.mem.eql(u8, field.name, name)) return field.value;
        }
        return null;
    }

    pub fn as(self: Row, name: []const u8, comptime T: type) !T {
        const value = self.get(name) orelse return Error.InvalidQuery;
        return valueToType(T, value);
    }

    pub fn int(self: Row, name: []const u8) i64 {
        return switch (self.get(name) orelse .null) {
            .integer => |v| v,
            .float => |v| @intFromFloat(v),
            .boolean => |v| @intFromBool(v),
            else => 0,
        };
    }

    pub fn float(self: Row, name: []const u8) f64 {
        return switch (self.get(name) orelse .null) {
            .float => |v| v,
            .integer => |v| @floatFromInt(v),
            .boolean => |v| @floatFromInt(@intFromBool(v)),
            else => 0,
        };
    }

    pub fn text(self: Row, name: []const u8) []const u8 {
        return switch (self.get(name) orelse .null) {
            .text => |v| v,
            .blob => |v| v,
            else => "",
        };
    }

    pub fn boolean(self: Row, name: []const u8) bool {
        return switch (self.get(name) orelse .null) {
            .boolean => |v| v,
            .integer => |v| v != 0,
            .float => |v| v != 0,
            else => false,
        };
    }

    pub fn isNull(self: Row, name: []const u8) bool {
        return switch (self.get(name) orelse .null) {
            .null => true,
            else => false,
        };
    }
};

pub const NamedBinding = struct {
    name: []const u8,
    value: Value,
};

pub const Bindings = union(enum) {
    none,
    positional: []const Value,
    named: []const NamedBinding,

    pub const empty: Bindings = .{ .none = {} };

    pub fn fromPositional(values: []const Value) Bindings {
        return .{ .positional = values };
    }

    pub fn fromNamed(values: []const NamedBinding) Bindings {
        return .{ .named = values };
    }
};

pub fn BoundArgs(comptime ArgsT: type) type {
    if (ArgsT == Bindings) return struct {
        bindings: Bindings,
        pub fn init(value: Bindings) @This() {
            return .{ .bindings = value };
        }
        pub fn view(self: *const @This()) Bindings {
            return self.bindings;
        }
    };

    const info = @typeInfo(ArgsT);
    const is_empty = ArgsT == void or
        info == .enum_literal or
        (info == .@"struct" and info.@"struct".field_types.len == 0);
    if (is_empty) return struct {
        pub fn init(_: ArgsT) @This() {
            return .{};
        }
        pub fn view(_: *const @This()) Bindings {
            return .empty;
        }
    };

    if (info != .@"struct") {
        @compileError("Db bindings: expected a tuple or struct literal, got " ++ @typeName(ArgsT));
    }
    const fields = info.@"struct".field_names;

    if (info.@"struct".is_tuple) return struct {
        values: [fields.len]Value,
        pub fn init(value: ArgsT) @This() {
            var self: @This() = undefined;
            inline for (fields, 0..) |field_name, i| {
                self.values[i] = Value.of(@field(value, field_name));
            }
            return self;
        }
        pub fn view(self: *const @This()) Bindings {
            return .{ .positional = &self.values };
        }
    };

    return struct {
        values: [fields.len]NamedBinding,
        pub fn init(value: ArgsT) @This() {
            var self: @This() = undefined;
            inline for (fields, 0..) |field_name, i| {
                self.values[i] = .{ .name = field_name, .value = Value.of(@field(value, field_name)) };
            }
            return self;
        }
        pub fn view(self: *const @This()) Bindings {
            return .{ .named = &self.values };
        }
    };
}

pub const RunResult = struct {
    last_insert_id: i64 = 0,
    changes: usize = 0,
};

// Filled by a failed statement: the database's own message, e.g. `Unknown column 'age' in
// 'field list'`, and the byte offset in the SQL it points at, when the backend reports one.
pub const Diagnostics = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    offset: ?usize = null,
    // The failing statement of a batch.
    index: ?usize = null,

    pub fn message(self: *const Diagnostics) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }

    pub fn set(self: *Diagnostics, msg: []const u8, offset: ?usize) void {
        self.len = @min(msg.len, self.buf.len);
        @memcpy(self.buf[0..self.len], msg[0..self.len]);
        self.offset = offset;
    }
};

pub const PrepareOptions = struct {
    // Must outlive the statement; every failed call on it reports here.
    diagnostics: ?*Diagnostics = null,
};

pub const TransactionCallback = *const fn (ctx: *anyopaque, db: *Db) anyerror!void;

pub const VTable = struct {
    prepare: *const fn (userdata: ?*anyopaque, sql: []const u8, diagnostics: ?*Diagnostics) anyerror!Statement,
    run: *const fn (userdata: ?*anyopaque, sql: []const u8, bindings: Bindings) anyerror!RunResult,
    transaction: *const fn (userdata: ?*anyopaque, mode: TransactionMode, cb_ctx: *anyopaque, cb: TransactionCallback) anyerror!void,
    close: *const fn (userdata: ?*anyopaque, throw_on_error: bool) anyerror!void,
    stmtAll: *const fn (stmt: ?*anyopaque, allocator: std.mem.Allocator, bindings: Bindings) anyerror![]const Row,
    stmtGet: *const fn (stmt: ?*anyopaque, allocator: std.mem.Allocator, bindings: Bindings) anyerror!?Row,
    stmtRun: *const fn (stmt: ?*anyopaque, bindings: Bindings) anyerror!RunResult,
    stmtValues: *const fn (stmt: ?*anyopaque, allocator: std.mem.Allocator, bindings: Bindings) anyerror![]const []const Value,
    stmtIterate: *const fn (stmt: ?*anyopaque, bindings: Bindings) anyerror!Statement.Iterator,
    stmtDeinit: *const fn (stmt: ?*anyopaque) void,
    stmtToString: *const fn (stmt: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]u8,
    stmtColumnNames: *const fn (stmt: ?*anyopaque) anyerror![]const []const u8,
    stmtColumnTypes: *const fn (stmt: ?*anyopaque) anyerror![]const ColumnType,
    stmtParamCount: *const fn (stmt: ?*anyopaque) anyerror!usize,
    // Optional: one round trip for all items, all-or-nothing. Null runs them in a transaction.
    batch: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator, items: []const Batch.Item, diagnostics: ?*Diagnostics) anyerror![]Batch.Result = null,
    // Optional: a handle routed by `consistency`, closed with `deinit`. Null shares the parent.
    session: ?*const fn (userdata: ?*anyopaque, consistency: Consistency) anyerror!Db = null,
    // Optional: where a session's reads have caught up to, to resume with `.{ .bookmark = ... }`.
    sessionBookmark: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 = null,
};

// The same database, with its operations recorded as spans in `trace`:
//
//   const users = try zx.db.traced(ctx.trace).rows(arena, User, "SELECT ...", .{});
pub fn traced(self: Db, trace: Telemetry.Trace) Db {
    var copy = self;
    copy.trace = trace;
    return copy;
}

// `sql` is kept for logging and must outlive the statement.
pub fn prepare(self: Db, sql: []const u8, options: PrepareOptions) !Statement {
    var statement = self.vtable.prepare(self.userdata, sql, options.diagnostics) catch |err| {
        var span = Spans.start(self.trace, .prepare, sql);
        Spans.finish(&span, .{ .err = err });
        return err;
    };
    statement.db.trace = self.trace;
    statement.db.in_transaction = self.in_transaction;
    statement.sql = sql;
    return statement;
}

/// Execute a statement that returns no rows (INSERT/UPDATE/DELETE/DDL).
/// `args` is an inline binding literal - see `BoundArgs` for accepted shapes,
/// e.g. `.{ "Ada", 9.5 }` (positional) or `.{ .name = "Ada" }` (named).
pub fn run(self: Db, sql: []const u8, args: anytype) !RunResult {
    const bound = BoundArgs(@TypeOf(args)).init(args);
    const view = bound.view();
    var span = Spans.start(self.trace, .run, sql);
    const result = self.vtable.run(self.userdata, sql, view);
    Spans.finish(&span, .{
        .bindings = &view,
        .changes = if (result) |r| r.changes else |_| null,
        .err = if (result) |_| null else |e| e,
    });
    return result;
}

// Runs every query of `queries`, a struct of `Db.query.rows/row/run`, as one batch and returns
// a struct of their results under the same names:
//
//   const r = try zx.db.batch(arena, .{
//       .users = zx.Db.query.rows(User, "SELECT id, name FROM users", .{}),
//       .total = zx.Db.query.row(Count, "SELECT count(*) AS n FROM posts", .{}),
//   }, .{});
//   // r.users: []const User, r.total: ?Count
pub fn batch(self: Db, allocator: std.mem.Allocator, queries: anytype, options: Batch.Options) !Batch.Results(@TypeOf(queries)) {
    return Batch.execStruct(self, allocator, queries, options);
}

// Untyped batch; rows are owned by `allocator`.
pub fn execBatch(self: Db, allocator: std.mem.Allocator, items: []const Batch.Item, options: Batch.Options) ![]Batch.Result {
    if (items.len == 0) return allocator.alloc(Batch.Result, 0);
    var span = Spans.start(self.trace, .batch, "");
    const result = if (self.vtable.batch) |f|
        f(self.userdata, allocator, items, options.diagnostics)
    else
        Batch.execSequential(self, allocator, items, options.diagnostics);
    Spans.finish(&span, .{ .batch = &items, .err = if (result) |_| null else |e| e });
    return result;
}

pub const Consistency = union(enum) {
    // Any replica; reads may lag until the session's first write.
    unconstrained,
    // Start on the primary.
    primary,
    // At least as fresh as an earlier session's `bookmark`.
    bookmark: []const u8,
};

pub const Session = struct {
    db: Db,
    owned: bool,

    // Null when the backend has no sessions.
    pub fn bookmark(self: Session, allocator: std.mem.Allocator) !?[]u8 {
        const f = self.db.vtable.sessionBookmark orelse return null;
        return f(self.db.userdata, allocator);
    }

    pub fn deinit(self: *Session) void {
        if (self.owned) self.db.deinit();
        self.* = undefined;
    }
};

// Queries through `session.db` keep one consistency point (D1 read replication). Backends
// without sessions hand back this database.
pub fn session(self: Db, consistency: Consistency) !Session {
    const f = self.vtable.session orelse return .{ .db = self, .owned = false };
    var handle = try f(self.userdata, consistency);
    handle.trace = self.trace;
    return .{ .db = handle, .owned = true };
}

/// Prepare `sql` and fetch the first row (or null)
pub fn get(self: Db, allocator: std.mem.Allocator, sql: []const u8, args: anytype) !?Row {
    var statement = try self.prepare(sql, .{});
    defer statement.deinit();
    return statement.get(allocator, args);
}

/// Prepare `sql` and fetch all rows
pub fn all(self: Db, allocator: std.mem.Allocator, sql: []const u8, args: anytype) ![]const Row {
    var statement = try self.prepare(sql, .{});
    defer statement.deinit();
    return statement.all(allocator, args);
}

/// Prepare `sql` and fetch the first row into `T` (or null)
pub fn row(self: Db, allocator: std.mem.Allocator, comptime T: type, sql: []const u8, args: anytype) !?T {
    var statement = try self.prepare(sql, .{});
    defer statement.deinit();
    return statement.row(allocator, T, args);
}

/// Prepare `sql` and fetch all rows into `[]T`
pub fn rows(self: Db, allocator: std.mem.Allocator, comptime T: type, sql: []const u8, args: anytype) ![]const T {
    var statement = try self.prepare(sql, .{});
    defer statement.deinit();
    return statement.rows(allocator, T, args);
}

pub fn transaction(self: Db, options: TransactionOptions, ctx: anytype, comptime cb: fn (@TypeOf(ctx), Db) anyerror!void) !void {
    const Ctx = @TypeOf(ctx);
    const Trampoline = struct {
        const State = struct { ctx: Ctx, trace: ?Telemetry.Trace, backend: ?Backend, after_commit: AfterCommit = .{} };
        fn call(raw: *anyopaque, handle: *Db) anyerror!void {
            const state: *State = @ptrCast(@alignCast(raw));
            var tx = handle.*;
            tx.trace = state.trace;
            tx.backend = state.backend;
            tx.in_transaction = true;
            tx.after_commit = &state.after_commit;
            return cb(state.ctx, tx);
        }
    };
    var span = Spans.start(self.trace, .transaction, "");
    // Statements inside the transaction are children of its span.
    var state: Trampoline.State = .{ .ctx = ctx, .trace = if (self.trace != null) span.trace() else null, .backend = self.backend };
    const result = self.vtable.transaction(self.userdata, options.mode, @ptrCast(&state), &Trampoline.call);
    Spans.finish(&span, .{ .err = if (result) |_| null else |e| e });
    try result;
    if (state.after_commit.wake) |wake| wake.event.set(wake.io);
}

/// Like `deinit`, but returns the error if closing fails.
pub fn close(self: *Db) !void {
    return self.vtable.close(self.userdata, true);
}

pub fn deinit(self: *Db) void {
    self.vtable.close(self.userdata, false) catch {};
}

pub const Statement = struct {
    db: Db,
    userdata: ?*anyopaque = null,
    // Borrowed from `Db.prepare`, for logging.
    sql: []const u8 = "",

    pub const Iterator = struct {
        userdata: ?*anyopaque = null,
        next_fn: ?*const fn (ctx: *anyopaque) anyerror!?Row = null,
        deinit_fn: ?*const fn (ctx: *anyopaque) void = null,

        /// Yield the next row, or `null` when exhausted. The returned row is
        /// owned by the iterator and valid only until the next `next` call or
        /// `deinit` - copy out any fields you need to keep. Do not free it.
        pub fn next(self: *Iterator) !?Row {
            const ctx = self.userdata orelse return null;
            const next_fn = self.next_fn orelse return null;
            return next_fn(ctx);
        }

        pub fn deinit(self: *Iterator) void {
            const ctx = self.userdata orelse return;
            const deinit_fn = self.deinit_fn orelse return;
            deinit_fn(ctx);
            self.userdata = null;
            self.next_fn = null;
            self.deinit_fn = null;
        }
    };

    pub fn all(self: *Statement, allocator: std.mem.Allocator, args: anytype) ![]const Row {
        const handle = try self.requireHandle();
        const bound = BoundArgs(@TypeOf(args)).init(args);
        const view = bound.view();
        var span = Spans.start(self.db.trace, .all, self.sql);
        const result = self.db.vtable.stmtAll(handle, allocator, view);
        finishSpan(&span, &view, if (result) |r| r.len else |_| null, result);
        return result;
    }

    fn finishSpan(span: *Telemetry.Span, bindings: *const Bindings, rows_out: ?usize, result: anytype) void {
        Spans.finish(span, .{
            .bindings = bindings,
            .rows = rows_out,
            .changes = if (@TypeOf(result) == anyerror!RunResult) (if (result) |r| r.changes else |_| null) else null,
            .err = if (result) |_| null else |e| e,
        });
    }

    pub fn rows(self: *Statement, allocator: std.mem.Allocator, comptime T: type, args: anytype) ![]const T {
        const all_rows = try self.all(allocator, args);
        return rowsToType(T, allocator, all_rows);
    }

    pub fn get(self: *Statement, allocator: std.mem.Allocator, args: anytype) !?Row {
        const handle = try self.requireHandle();
        const bound = BoundArgs(@TypeOf(args)).init(args);
        const view = bound.view();
        var span = Spans.start(self.db.trace, .get, self.sql);
        const result = self.db.vtable.stmtGet(handle, allocator, view);
        finishSpan(&span, &view, if (result) |r| @intFromBool(r != null) else |_| null, result);
        return result;
    }

    pub fn row(self: *Statement, allocator: std.mem.Allocator, comptime T: type, args: anytype) !?T {
        const maybe_row = try self.get(allocator, args);
        const result_row = maybe_row orelse return null;
        return try rowToType(T, result_row);
    }

    pub fn run(self: *Statement, args: anytype) !RunResult {
        const handle = try self.requireHandle();
        const bound = BoundArgs(@TypeOf(args)).init(args);
        const view = bound.view();
        var span = Spans.start(self.db.trace, .run, self.sql);
        const result = self.db.vtable.stmtRun(handle, view);
        finishSpan(&span, &view, null, result);
        return result;
    }

    pub fn values(self: *Statement, allocator: std.mem.Allocator, args: anytype) ![]const []const Value {
        const handle = try self.requireHandle();
        const bound = BoundArgs(@TypeOf(args)).init(args);
        const view = bound.view();
        var span = Spans.start(self.db.trace, .values, self.sql);
        const result = self.db.vtable.stmtValues(handle, allocator, view);
        finishSpan(&span, &view, if (result) |r| r.len else |_| null, result);
        return result;
    }

    pub fn iterate(self: *Statement, args: anytype) !Iterator {
        const handle = try self.requireHandle();
        const bound = BoundArgs(@TypeOf(args)).init(args);
        const view = bound.view();
        var span = Spans.start(self.db.trace, .iterate, self.sql);
        const result = self.db.vtable.stmtIterate(handle, view);
        finishSpan(&span, &view, null, result);
        return result;
    }

    pub fn deinit(self: *Statement) void {
        const handle = self.userdata orelse return;
        self.db.vtable.stmtDeinit(handle);
        self.userdata = null;
    }

    pub fn toString(self: *Statement, allocator: std.mem.Allocator) ![]u8 {
        const handle = try self.requireHandle();
        return self.db.vtable.stmtToString(handle, allocator);
    }

    pub fn columnNames(self: *Statement) ![]const []const u8 {
        const handle = try self.requireHandle();
        return self.db.vtable.stmtColumnNames(handle);
    }

    pub fn columnTypes(self: *Statement) ![]const ColumnType {
        const handle = try self.requireHandle();
        return self.db.vtable.stmtColumnTypes(handle);
    }

    pub fn paramCount(self: *Statement) !usize {
        const handle = try self.requireHandle();
        return self.db.vtable.stmtParamCount(handle);
    }

    fn requireHandle(self: *Statement) !*anyopaque {
        return self.userdata orelse Error.Closed;
    }
};

fn infoFieldCount(comptime T: type) usize {
    return @typeInfo(T).@"struct".field_names.len;
}

// Names are matched once against the first row.
pub fn rowsToType(comptime T: type, allocator: std.mem.Allocator, all_rows: []const Row) ![]const T {
    const typed_rows = try allocator.alloc(T, all_rows.len);
    errdefer allocator.free(typed_rows);
    if (all_rows.len == 0) return typed_rows;

    var index_of: [infoFieldCount(T)]?usize = @splat(null);
    inline for (@typeInfo(T).@"struct".field_names, 0..) |field_name, fi| {
        for (all_rows[0].fields, 0..) |field, i| {
            if (std.mem.eql(u8, field.name, field_name)) {
                index_of[fi] = i;
                break;
            }
        }
    }
    for (all_rows, 0..) |result_row, index| {
        typed_rows[index] = try rowToTypeIndexed(T, result_row, &index_of);
    }
    return typed_rows;
}

pub fn rowToType(comptime T: type, source_row: Row) !T {
    const info = @typeInfo(T);
    if (info != .@"struct") {
        @compileError("Db.Statement.row/rows expects a struct type, got " ++ @typeName(T));
    }

    var value: T = undefined;
    inline for (info.@"struct".field_names, info.@"struct".field_types) |field_name, field_type| {
        @field(value, field_name) = try source_row.as(field_name, field_type);
    }
    return value;
}

fn rowToTypeIndexed(comptime T: type, source_row: Row, index_of: *const [infoFieldCount(T)]?usize) !T {
    const info = @typeInfo(T);
    if (info != .@"struct") {
        @compileError("Db.Statement.row/rows expects a struct type, got " ++ @typeName(T));
    }

    var value: T = undefined;
    inline for (info.@"struct".field_names, info.@"struct".field_types, 0..) |field_name, field_type, fi| {
        const idx = index_of.*[fi] orelse return Error.InvalidQuery;
        if (idx >= source_row.fields.len) return Error.InvalidQuery;
        @field(value, field_name) = try valueToType(field_type, source_row.fields[idx].value);
    }
    return value;
}

fn valueToType(comptime T: type, value: Value) !T {
    return switch (@typeInfo(T)) {
        .int, .comptime_int => switch (value) {
            .integer => |v| @as(T, @intCast(v)),
            .float => |v| @as(T, @intFromFloat(v)),
            .boolean => |v| @as(T, if (v) 1 else 0),
            else => Error.InvalidQuery,
        },
        .float, .comptime_float => switch (value) {
            .float => |v| @as(T, @floatCast(v)),
            .integer => |v| @as(T, @floatFromInt(v)),
            .boolean => |v| @as(T, if (v) 1 else 0),
            else => Error.InvalidQuery,
        },
        .bool => switch (value) {
            .boolean => |v| v,
            .integer => |v| v != 0,
            .float => |v| v != 0,
            else => Error.InvalidQuery,
        },
        .pointer => |ptr| blk: {
            if (ptr.size == .slice and ptr.child == u8) {
                break :blk switch (value) {
                    .text => |v| v,
                    .blob => |v| v,
                    else => Error.InvalidQuery,
                };
            }
            @compileError("Unsupported Db.Row.as target: " ++ @typeName(T));
        },
        .optional => |opt| switch (value) {
            .null => null,
            else => try valueToType(opt.child, value),
        },
        else => @compileError("Unsupported Db.Row.as target: " ++ @typeName(T)),
    };
}

fn failingPrepare(_: ?*anyopaque, _: []const u8, _: ?*Diagnostics) anyerror!Statement {
    return Error.Closed;
}
fn failingRun(_: ?*anyopaque, _: []const u8, _: Bindings) anyerror!RunResult {
    return Error.Closed;
}
fn failingTransaction(_: ?*anyopaque, _: TransactionMode, _: *anyopaque, _: TransactionCallback) anyerror!void {
    return Error.Closed;
}
fn failingClose(_: ?*anyopaque, _: bool) anyerror!void {
    return;
}
fn failingStmtAll(_: ?*anyopaque, _: std.mem.Allocator, _: Bindings) anyerror![]const Row {
    return Error.Closed;
}
fn failingStmtGet(_: ?*anyopaque, _: std.mem.Allocator, _: Bindings) anyerror!?Row {
    return Error.Closed;
}
fn failingStmtRun(_: ?*anyopaque, _: Bindings) anyerror!RunResult {
    return Error.Closed;
}
fn failingStmtValues(_: ?*anyopaque, _: std.mem.Allocator, _: Bindings) anyerror![]const []const Value {
    return Error.Closed;
}
fn failingStmtIterate(_: ?*anyopaque, _: Bindings) anyerror!Statement.Iterator {
    return Error.Closed;
}
fn failingStmtDeinit(_: ?*anyopaque) void {}
fn failingStmtToString(_: ?*anyopaque, _: std.mem.Allocator) anyerror![]u8 {
    return Error.Closed;
}
fn failingStmtColumnNames(_: ?*anyopaque) anyerror![]const []const u8 {
    return &.{};
}
fn failingStmtColumnTypes(_: ?*anyopaque) anyerror![]const ColumnType {
    return &.{};
}
fn failingStmtParamCount(_: ?*anyopaque) anyerror!usize {
    return 0;
}

pub const failing_vtable = VTable{
    .prepare = &failingPrepare,
    .run = &failingRun,
    .transaction = &failingTransaction,
    .close = &failingClose,
    .stmtAll = &failingStmtAll,
    .stmtGet = &failingStmtGet,
    .stmtRun = &failingStmtRun,
    .stmtValues = &failingStmtValues,
    .stmtIterate = &failingStmtIterate,
    .stmtDeinit = &failingStmtDeinit,
    .stmtToString = &failingStmtToString,
    .stmtColumnNames = &failingStmtColumnNames,
    .stmtColumnTypes = &failingStmtColumnTypes,
    .stmtParamCount = &failingStmtParamCount,
};

pub const failing = Db{ .vtable = &failing_vtable };
