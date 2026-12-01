const Wasm = @This();

const std = @import("std");
const Db = @import("../Db.zig");
const Wire = @import("../Wire.zig");
const host = @import("../../wasm/imports.zig");

binding_name: []u8,
allocator: std.mem.Allocator,
// A D1 session: `binding_name` names it on the host, which drops it on close.
is_session: bool = false,

const Query = struct {
    binding_name: []const u8,
    sql: []const u8,
    diagnostics: ?*Db.Diagnostics = null,
};

const StatementCtx = struct {
    binding_name: []u8,
    sql: []u8,
    diagnostics: ?*Db.Diagnostics,
    allocator: std.mem.Allocator,

    fn query(self: *const StatementCtx) Query {
        return .{ .binding_name = self.binding_name, .sql = self.sql, .diagnostics = self.diagnostics };
    }

    fn deinit(self: *StatementCtx) void {
        self.allocator.free(self.binding_name);
        self.allocator.free(self.sql);
    }
};

// --- Constructors --- //

// `binding://<name>`: a database the host provides under that name. The host resolves it
// per call, so a missing binding fails on first use, not here.
// `options` other than `telemetry` don't apply; wasm_allocator is always used.
pub fn open(allocator: std.mem.Allocator, io: std.Io, location: std.Uri, options: Db.OpenOptions) !Db {
    const name = try bindingName(allocator, location);
    defer allocator.free(name);
    const database = try fromName(name);
    return if (options.telemetry) |t| database.traced(t.trace(io)) else database;
}

// The `<name>` of `binding://<name>`, owned by `allocator`.
pub fn bindingName(allocator: std.mem.Allocator, location: std.Uri) ![]u8 {
    if (!std.mem.eql(u8, location.scheme, "binding")) return Db.Error.InvalidUrl;
    const host_part = location.host orelse return Db.Error.InvalidUrl;
    if (!location.path.isEmpty() or location.query != null or location.fragment != null or
        location.user != null or location.password != null or location.port != null) return Db.Error.InvalidUrl;

    const name = try std.fmt.allocPrint(allocator, "{f}", .{std.fmt.alt(host_part, .formatRaw)});
    errdefer allocator.free(name);
    if (name.len == 0) return Db.Error.InvalidUrl;
    return name;
}

fn fromName(binding_name: []const u8) !Db {
    const allocator = std.heap.wasm_allocator;
    const self = try allocator.create(Wasm);
    errdefer allocator.destroy(self);

    self.* = .{
        .binding_name = try allocator.dupe(u8, binding_name),
        .allocator = allocator,
    };

    return self.db();
}

pub fn deserialize(_: std.mem.Allocator, _: std.Io, _: []const u8, _: Db.OpenOptions) !Db {
    return error.Unsupported;
}

pub fn db(self: *Wasm) Db {
    return .{ .userdata = self, .vtable = &database_vtable };
}

fn deinitState(self: *Wasm) void {
    if (self.is_session) _ = host.call(.db_session_close, .{self.binding_name});
    self.allocator.free(self.binding_name);
}

fn prepare(ud: ?*anyopaque, sql: []const u8, diagnostics: ?*Db.Diagnostics) !Db.Statement {
    const self: *Wasm = @ptrCast(@alignCast(ud));
    const allocator = self.allocator;

    const statement_ctx = try allocator.create(StatementCtx);
    errdefer allocator.destroy(statement_ctx);

    statement_ctx.* = .{
        .binding_name = try allocator.dupe(u8, self.binding_name),
        .sql = try allocator.dupe(u8, sql),
        .diagnostics = diagnostics,
        .allocator = allocator,
    };

    return .{
        .db = .{ .userdata = ud, .vtable = &database_vtable },
        .userdata = @ptrCast(statement_ctx),
    };
}

fn run(ud: ?*anyopaque, sql: []const u8, bindings: Db.Bindings) !Db.RunResult {
    const self: *Wasm = @ptrCast(@alignCast(ud));
    return runQuery(.{ .binding_name = self.binding_name, .sql = sql }, bindings);
}

fn transaction(_: ?*anyopaque, _: Db.TransactionMode, _: *anyopaque, _: Db.TransactionCallback) !void {
    return error.Unsupported;
}

fn close(ud: ?*anyopaque, _: bool) !void {
    const self: *Wasm = @ptrCast(@alignCast(ud));
    const allocator = self.allocator;
    self.deinitState();
    allocator.destroy(self);
}

fn all(ud: ?*anyopaque, allocator: std.mem.Allocator, bindings: Db.Bindings) ![]const Db.Row {
    const statement_ctx: *StatementCtx = @ptrCast(@alignCast(ud));
    return selectRows(allocator, .db_all, statement_ctx.query(), bindings);
}

fn get(ud: ?*anyopaque, allocator: std.mem.Allocator, bindings: Db.Bindings) !?Db.Row {
    const statement_ctx: *StatementCtx = @ptrCast(@alignCast(ud));
    const rows = try selectRows(allocator, .db_get, statement_ctx.query(), bindings);
    if (rows.len == 0) {
        allocator.free(rows);
        return null;
    }
    const row = rows[0];
    allocator.free(rows);
    return row;
}

fn runStatement(ud: ?*anyopaque, bindings: Db.Bindings) !Db.RunResult {
    const statement_ctx: *StatementCtx = @ptrCast(@alignCast(ud));
    return runQuery(statement_ctx.query(), bindings);
}

fn values(ud: ?*anyopaque, allocator: std.mem.Allocator, bindings: Db.Bindings) ![]const []const Db.Value {
    const statement_ctx: *StatementCtx = @ptrCast(@alignCast(ud));
    return selectValues(allocator, statement_ctx.query(), bindings);
}

fn iterate(_: ?*anyopaque, _: Db.Bindings) !Db.Statement.Iterator {
    return error.Unsupported;
}

fn deinitStatement(ud: ?*anyopaque) void {
    const statement_ctx: *StatementCtx = @ptrCast(@alignCast(ud));
    const allocator = statement_ctx.allocator;
    statement_ctx.deinit();
    allocator.destroy(statement_ctx);
}

fn toString(ud: ?*anyopaque, allocator: std.mem.Allocator) ![]u8 {
    const statement_ctx: *StatementCtx = @ptrCast(@alignCast(ud));
    return allocator.dupe(u8, statement_ctx.sql);
}

fn columnNames(_: ?*anyopaque) anyerror![]const []const u8 {
    return &.{};
}

fn columnTypes(_: ?*anyopaque) anyerror![]const Db.ColumnType {
    return &.{};
}

fn paramCount(_: ?*anyopaque) anyerror!usize {
    return 0;
}

const HostBytes = struct {
    bytes: []u8,

    fn free(self: HostBytes) void {
        std.heap.wasm_allocator.free(self.bytes);
    }
};

fn encodeBindings(w: *std.Io.Writer, bindings: Db.Bindings) !void {
    switch (bindings) {
        .none => try Wire.encodeArgs(w, .none),
        .positional => |vals| try Wire.encodeArgs(w, .{ .list = vals }),
        .named => return error.Unsupported,
    }
}

fn cloneValue(allocator: std.mem.Allocator, v: Wire.Value) !Db.Value {
    return switch (v) {
        .text => |t| .{ .text = try allocator.dupe(u8, t) },
        .blob => |b| .{ .blob = try allocator.dupe(u8, b) },
        else => v,
    };
}

fn callHost(comptime op: host.Op, q: Query, bindings: Db.Bindings) !?HostBytes {
    var bindings_buf = std.Io.Writer.Allocating.init(std.heap.wasm_allocator);
    defer bindings_buf.deinit();
    try encodeBindings(&bindings_buf.writer, bindings);
    const bindings_bytes = bindings_buf.written();

    var ptr: [*]u8 = undefined;
    const n = host.wait(op, .{ q.binding_name, q.sql, bindings_bytes, &ptr });
    // `-2 - len`: the query failed; `ptr` holds its SQL offset (i32 LE, -1 if unknown) and message
    if (n <= -2) {
        const payload = ptr[0..@intCast(-2 - n)];
        defer if (payload.len > 0) std.heap.wasm_allocator.free(payload);
        if (q.diagnostics) |d| if (payload.len >= 4) {
            const offset = std.mem.readInt(i32, payload[0..4], .little);
            d.set(payload[4..], if (offset < 0) null else @intCast(offset));
        };
    }
    if (n < 0) return error.QueryFailed;
    if (n == 0) return null;
    return .{ .bytes = ptr[0..@intCast(n)] };
}

fn mapWire(err: anyerror) anyerror {
    return switch (err) {
        error.EndOfStream, error.BadMagic, error.BadKind, error.Unsupported => error.QueryFailed,
        else => err,
    };
}

fn runQuery(q: Query, bindings: Db.Bindings) !Db.RunResult {
    const result = callHost(.db_run, q, bindings) catch |err| switch (err) {
        error.QueryFailed => return error.RunFailed,
        else => |e| return e,
    };
    const payload = result orelse return error.RunFailed;
    defer payload.free();

    const decoded = Wire.decodePair(payload.bytes) catch return error.RunFailed;
    return .{ .last_insert_id = decoded.a, .changes = @intCast(decoded.b) };
}

fn freeRowValues(allocator: std.mem.Allocator, fields: []const Db.Field) void {
    for (fields) |f| switch (f.value) {
        .text => |t| allocator.free(t),
        .blob => |b| allocator.free(b),
        else => {},
    };
}

fn selectRows(
    allocator: std.mem.Allocator,
    comptime op: host.Op,
    q: Query,
    bindings: Db.Bindings,
) ![]const Db.Row {
    const payload = try callHost(op, q, bindings) orelse return &.{};
    defer payload.free();
    return decodeRows(allocator, payload.bytes);
}

fn decodeRows(allocator: std.mem.Allocator, bytes: []const u8) ![]const Db.Row {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.wasm_allocator);
    defer arena_state.deinit();

    const records = Wire.decodeRecords(arena_state.allocator(), bytes) catch |err| return mapWire(err);
    if (records.len == 0) return &.{};

    const ncols = records[0].fields.len;
    // Column names are shared across rows (same pointers); callers free them once.
    const names = try allocator.alloc([]const u8, ncols);
    var names_pending = true;
    errdefer {
        if (names_pending) {
            for (names) |n| allocator.free(n);
            allocator.free(names);
        }
    }
    for (names, records[0].fields) |*n, f| n.* = try allocator.dupe(u8, f.name);

    const rows = try allocator.alloc(Db.Row, records.len);
    errdefer allocator.free(rows);
    var filled: usize = 0;
    errdefer {
        while (filled > 0) {
            filled -= 1;
            freeRowValues(allocator, rows[filled].fields);
            allocator.free(rows[filled].fields);
        }
    }

    for (records, rows) |rec, *row| {
        const fields = try allocator.alloc(Db.Field, ncols);
        errdefer allocator.free(fields);
        for (fields, rec.fields, names) |*df, wf, name| {
            df.* = .{ .name = name, .value = try cloneValue(allocator, wf.value) };
        }
        row.* = .{ .fields = fields };
        filled += 1;
    }
    // Transfer name string ownership to row fields; drop the temporary pointer array.
    names_pending = false;
    allocator.free(names);
    return rows;
}

fn selectValues(allocator: std.mem.Allocator, q: Query, bindings: Db.Bindings) ![]const []const Db.Value {
    const payload = try callHost(.db_values, q, bindings) orelse return &.{};
    defer payload.free();

    var arena_state = std.heap.ArenaAllocator.init(std.heap.wasm_allocator);
    defer arena_state.deinit();

    const wire_rows = Wire.decodeRows(arena_state.allocator(), payload.bytes) catch |err| return mapWire(err);

    const rows = try allocator.alloc([]const Db.Value, wire_rows.len);
    errdefer allocator.free(rows);
    var filled: usize = 0;
    errdefer {
        while (filled > 0) {
            filled -= 1;
            for (rows[filled]) |v| switch (v) {
                .text => |t| allocator.free(t),
                .blob => |b| allocator.free(b),
                else => {},
            };
            allocator.free(rows[filled]);
        }
    }

    for (wire_rows, rows) |wr, *row| {
        const cells = try allocator.alloc(Db.Value, wr.len);
        errdefer allocator.free(cells);
        for (wr, cells) |wv, *dv| dv.* = try cloneValue(allocator, wv);
        row.* = cells;
        filled += 1;
    }
    return rows;
}

// --- Batch --- //

// Request: count u32, then per item kind u8, sql (u32 len + bytes), bindings (u32 len + bytes).
// Response: count u32, then per item kind u8, payload (u32 len + bytes; empty for no rows).
fn batch(ud: ?*anyopaque, allocator: std.mem.Allocator, items: []const Db.Batch.Item, diagnostics: ?*Db.Diagnostics) ![]Db.Batch.Result {
    const self: *Wasm = @ptrCast(@alignCast(ud));
    var req = std.Io.Writer.Allocating.init(std.heap.wasm_allocator);
    defer req.deinit();
    const w = &req.writer;
    try w.writeInt(u32, @intCast(items.len), .little);
    var bind_buf = std.Io.Writer.Allocating.init(std.heap.wasm_allocator);
    defer bind_buf.deinit();
    for (items) |item| {
        try w.writeByte(@intFromEnum(item.kind));
        try w.writeInt(u32, @intCast(item.sql.len), .little);
        try w.writeAll(item.sql);
        bind_buf.clearRetainingCapacity();
        try encodeBindings(&bind_buf.writer, item.bindings);
        try w.writeInt(u32, @intCast(bind_buf.written().len), .little);
        try w.writeAll(bind_buf.written());
    }

    var ptr: [*]u8 = undefined;
    const n = host.wait(.db_batch, .{ self.binding_name, req.written(), &ptr });
    if (n <= -2) {
        const payload = ptr[0..@intCast(-2 - n)];
        defer if (payload.len > 0) std.heap.wasm_allocator.free(payload);
        if (diagnostics) |d| if (payload.len >= 4) {
            const offset = std.mem.readInt(i32, payload[0..4], .little);
            d.set(payload[4..], if (offset < 0) null else @intCast(offset));
        };
    }
    if (n <= 0) return error.QueryFailed;
    const response = host.owned(ptr, n);
    defer host.free(response);

    var r = std.Io.Reader.fixed(response);
    const count = r.takeInt(u32, .little) catch return error.QueryFailed;
    if (count != items.len) return error.QueryFailed;

    const out = try allocator.alloc(Db.Batch.Result, count);
    errdefer allocator.free(out);
    for (out, items) |*slot, item| {
        const kind = r.takeByte() catch return error.QueryFailed;
        const len = r.takeInt(u32, .little) catch return error.QueryFailed;
        const payload = r.take(len) catch return error.QueryFailed;
        if (kind != @intFromEnum(item.kind)) return error.QueryFailed;
        slot.* = switch (item.kind) {
            .rows => .{ .rows = if (len == 0) &.{} else try decodeRows(allocator, payload) },
            .row => .{ .row = if (len == 0) null else blk: {
                const all_rows = try decodeRows(allocator, payload);
                defer allocator.free(all_rows);
                break :blk if (all_rows.len == 0) null else all_rows[0];
            } },
            .run => .{ .run = blk: {
                const decoded = Wire.decodePair(payload) catch return error.RunFailed;
                break :blk .{ .last_insert_id = decoded.a, .changes = @intCast(decoded.b) };
            } },
        };
    }
    return out;
}

// --- Sessions --- //

fn session(ud: ?*anyopaque, consistency: Db.Consistency) !Db {
    const self: *Wasm = @ptrCast(@alignCast(ud));
    const constraint: []const u8 = switch (consistency) {
        .unconstrained => "first-unconstrained",
        .primary => "first-primary",
        .bookmark => |b| b,
    };
    var ptr: [*]u8 = undefined;
    const n = host.call(.db_session_open, .{ self.binding_name, constraint, &ptr });
    if (n <= 0) return error.OpenFailed;
    const name = host.owned(ptr, n);
    defer host.free(name);

    const allocator = std.heap.wasm_allocator;
    const state = try allocator.create(Wasm);
    errdefer allocator.destroy(state);
    state.* = .{ .binding_name = try allocator.dupe(u8, name), .allocator = allocator, .is_session = true };
    return state.db();
}

fn sessionBookmark(ud: ?*anyopaque, allocator: std.mem.Allocator) !?[]u8 {
    const self: *Wasm = @ptrCast(@alignCast(ud));
    if (!self.is_session) return null;
    var ptr: [*]u8 = undefined;
    const n = host.call(.db_session_bookmark, .{ self.binding_name, &ptr });
    if (n < 0) return error.QueryFailed;
    if (n == 0) return null;
    const bytes = host.owned(ptr, n);
    defer host.free(bytes);
    return try allocator.dupe(u8, bytes);
}

const database_vtable = Db.VTable{
    .prepare = &prepare,
    .run = &run,
    .transaction = &transaction,
    .close = &close,
    .stmtAll = &all,
    .stmtGet = &get,
    .stmtRun = &runStatement,
    .stmtValues = &values,
    .stmtIterate = &iterate,
    .stmtDeinit = &deinitStatement,
    .stmtToString = &toString,
    .stmtColumnNames = &columnNames,
    .stmtColumnTypes = &columnTypes,
    .stmtParamCount = &paramCount,
    .batch = &batch,
    .session = &session,
    .sessionBookmark = &sessionBookmark,
};
