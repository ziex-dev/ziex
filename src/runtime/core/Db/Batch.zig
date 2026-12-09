/// Several statements sent together: one round trip where the backend can (D1, Postgres), and
/// always all-or-nothing. Build one with typed handles, run it, then read each result:
///
///   var b: zx.Db.Batch = .init(arena);
///   const users = try b.rows(User, "SELECT id, name FROM users", .{});
///   const total = try b.row(Count, "SELECT count(*) AS n FROM posts WHERE author = ?", .{id});
///   try b.exec(zx.db);
///   for (try b.get(users)) |u| ...
///
/// `Db.batch` is the same with a struct of `Db.Query`s and a struct of results.
const Batch = @This();

const std = @import("std");
const Db = @import("../Db.zig");

// Owns items, copied bindings and results; an arena is the usual choice.
allocator: std.mem.Allocator,
items: std.ArrayList(Item) = .empty,
results: []const Result = &.{},
diagnostics: ?*Db.Diagnostics = null,

pub const Kind = enum(u8) { rows = 0, row = 1, run = 2 };

pub const Item = struct {
    kind: Kind,
    sql: []const u8,
    bindings: Db.Bindings,
};

pub const Result = union(Kind) {
    rows: []const Db.Row,
    row: ?Db.Row,
    run: Db.RunResult,
};

pub const Options = struct {
    // Gets the failing statement's message and `index`.
    diagnostics: ?*Db.Diagnostics = null,
};

// Typed index into a batch; `T` is what `get` returns.
pub fn Handle(comptime T: type) type {
    return struct {
        index: usize,
        pub const Value = T;
    };
}

pub fn init(allocator: std.mem.Allocator) Batch {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Batch) void {
    for (self.items.items) |item| freeBindings(self.allocator, item.bindings);
    self.items.deinit(self.allocator);
    self.* = undefined;
}

pub fn rows(self: *Batch, comptime T: type, sql: []const u8, args: anytype) !Handle([]const T) {
    return .{ .index = try self.add(.rows, sql, args) };
}

pub fn row(self: *Batch, comptime T: type, sql: []const u8, args: anytype) !Handle(?T) {
    return .{ .index = try self.add(.row, sql, args) };
}

pub fn run(self: *Batch, sql: []const u8, args: anytype) !Handle(Db.RunResult) {
    return .{ .index = try self.add(.run, sql, args) };
}

pub fn exec(self: *Batch, db: Db) !void {
    self.results = try db.execBatch(self.allocator, self.items.items, .{ .diagnostics = self.diagnostics });
}

// Typed rows are allocated with the batch's allocator; text fields alias the row values.
pub fn get(self: *const Batch, handle: anytype) !@TypeOf(handle).Value {
    if (handle.index >= self.results.len) return Db.Error.InvalidState;
    return decode(@TypeOf(handle).Value, self.allocator, self.results[handle.index]);
}

fn add(self: *Batch, kind: Kind, sql: []const u8, args: anytype) !usize {
    const bound = Db.BoundArgs(@TypeOf(args)).init(args);
    const bindings = try dupeBindings(self.allocator, bound.view());
    errdefer freeBindings(self.allocator, bindings);
    try self.items.append(self.allocator, .{ .kind = kind, .sql = sql, .bindings = bindings });
    return self.items.items.len - 1;
}

// Values are copied; the text they point at stays borrowed until `exec`.
fn dupeBindings(allocator: std.mem.Allocator, bindings: Db.Bindings) !Db.Bindings {
    return switch (bindings) {
        .none => .none,
        .positional => |v| .{ .positional = try allocator.dupe(Db.Value, v) },
        .named => |v| .{ .named = try allocator.dupe(Db.NamedBinding, v) },
    };
}

fn freeBindings(allocator: std.mem.Allocator, bindings: Db.Bindings) void {
    switch (bindings) {
        .none => {},
        .positional => |v| allocator.free(v),
        .named => |v| allocator.free(v),
    }
}

fn decode(comptime V: type, allocator: std.mem.Allocator, result: Result) !V {
    if (V == Db.RunResult) return switch (result) {
        .run => |r| r,
        else => Db.Error.InvalidState,
    };
    switch (@typeInfo(V)) {
        .optional => |o| return switch (result) {
            .row => |maybe| if (maybe) |r| try Db.rowToType(o.child, r) else null,
            else => Db.Error.InvalidState,
        },
        .pointer => |p| return switch (result) {
            .rows => |all| try Db.rowsToType(p.child, allocator, all),
            else => Db.Error.InvalidState,
        },
        else => @compileError("Db.Batch: unsupported result type " ++ @typeName(V)),
    }
}

// --- Struct form --- //

// One statement of a `Db.batch` struct; `Value` is its result type.
pub fn Query(comptime kind: Kind, comptime V: type, comptime Args: type) type {
    return struct {
        sql: []const u8,
        args: Args,
        pub const query_kind = kind;
        pub const Value = V;
    };
}

pub const query = struct {
    pub fn rows(comptime T: type, sql: []const u8, args: anytype) Query(.rows, []const T, @TypeOf(args)) {
        return .{ .sql = sql, .args = args };
    }

    pub fn row(comptime T: type, sql: []const u8, args: anytype) Query(.row, ?T, @TypeOf(args)) {
        return .{ .sql = sql, .args = args };
    }

    pub fn run(sql: []const u8, args: anytype) Query(.run, Db.RunResult, @TypeOf(args)) {
        return .{ .sql = sql, .args = args };
    }
};

pub fn Results(comptime Queries: type) type {
    const info = @typeInfo(Queries);
    if (info != .@"struct" or info.@"struct".is_tuple) {
        @compileError("Db.batch expects a struct of named Db.query.rows/row/run, got " ++ @typeName(Queries));
    }
    const s = info.@"struct";
    comptime var types: [s.field_names.len]type = undefined;
    comptime var attrs: [s.field_names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    inline for (s.field_types, 0..) |Q, i| {
        if (!@hasDecl(Q, "query_kind")) {
            @compileError("Db.batch field `" ++ s.field_names[i] ++ "` must be a Db.query.rows/row/run");
        }
        types[i] = Q.Value;
        attrs[i] = .{};
    }
    return @Struct(.auto, null, s.field_names, &types, &attrs);
}

pub fn execStruct(db: Db, allocator: std.mem.Allocator, queries: anytype, options: Options) !Results(@TypeOf(queries)) {
    const names = @typeInfo(@TypeOf(queries)).@"struct".field_names;
    var items: [names.len]Item = undefined;
    // Bound values live here, on the stack, for the duration of the call.
    var bound: BoundTuple(@TypeOf(queries)) = undefined;
    inline for (names, 0..) |name, i| {
        const q = @field(queries, name);
        bound[i] = .init(q.args);
        items[i] = .{ .kind = @TypeOf(q).query_kind, .sql = q.sql, .bindings = bound[i].view() };
    }

    const results = try db.execBatch(allocator, &items, options);
    defer allocator.free(results);

    var out: Results(@TypeOf(queries)) = undefined;
    inline for (names, 0..) |name, i| {
        @field(out, name) = try decode(@FieldType(@TypeOf(out), name), allocator, results[i]);
    }
    return out;
}

fn BoundTuple(comptime Queries: type) type {
    const s = @typeInfo(Queries).@"struct";
    comptime var types: [s.field_types.len]type = undefined;
    inline for (s.field_types, 0..) |Q, i| types[i] = Db.BoundArgs(@FieldType(Q, "args"));
    return @Tuple(&types);
}

// --- Default runner --- //

// For backends without a `batch` op: each statement in turn, inside a transaction unless
// `db` already is one.
pub fn execSequential(db: Db, allocator: std.mem.Allocator, items: []const Item, diagnostics: ?*Db.Diagnostics) ![]Result {
    var ctx: Sequential = .{ .allocator = allocator, .items = items, .diagnostics = diagnostics };
    if (db.in_transaction) {
        var handle = db;
        try Sequential.call(@ptrCast(&ctx), &handle);
    } else {
        try db.vtable.transaction(db.userdata, .deferred, @ptrCast(&ctx), &Sequential.call);
    }
    return ctx.results orelse Db.Error.InvalidState;
}

const Sequential = struct {
    allocator: std.mem.Allocator,
    items: []const Item,
    diagnostics: ?*Db.Diagnostics,
    results: ?[]Result = null,

    fn call(raw: *anyopaque, handle: *Db) anyerror!void {
        const self: *Sequential = @ptrCast(@alignCast(raw));
        const out = try self.allocator.alloc(Result, self.items.len);
        errdefer self.allocator.free(out);
        for (self.items, out, 0..) |item, *slot, i| {
            slot.* = runOne(handle.*, self.allocator, item, self.diagnostics) catch |err| {
                if (self.diagnostics) |d| d.index = i;
                return err;
            };
        }
        self.results = out;
    }

    fn runOne(db: Db, allocator: std.mem.Allocator, item: Item, diagnostics: ?*Db.Diagnostics) !Result {
        if (item.kind == .run and diagnostics == null) {
            return .{ .run = try db.vtable.run(db.userdata, item.sql, item.bindings) };
        }
        const stmt = try db.vtable.prepare(db.userdata, item.sql, diagnostics);
        defer db.vtable.stmtDeinit(stmt.userdata);
        const handle = stmt.userdata orelse return Db.Error.Closed;
        return switch (item.kind) {
            .rows => .{ .rows = try db.vtable.stmtAll(handle, allocator, item.bindings) },
            .row => .{ .row = try db.vtable.stmtGet(handle, allocator, item.bindings) },
            .run => .{ .run = try db.vtable.stmtRun(handle, item.bindings) },
        };
    }
};
