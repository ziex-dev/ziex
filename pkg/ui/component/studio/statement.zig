// Builds the studio's own statements. Values are always bound, never pasted into the SQL.
const std = @import("std");
const zx = @import("zx");
const Db = @import("Db.zig");

const storage = zx.util.devtool.storage;
const sql_scan = zx.util.devtool.sql;
const Cell = storage.Cell;
const Query = storage.Query;
const Allocator = std.mem.Allocator;

pub const Change = struct { column: Db.Column, old: Cell, new: Cell };
pub const Key = struct { column: Db.Column, value: Cell };
pub const Set = struct { column: Db.Column, value: Cell };

const Builder = struct {
    arena: Allocator,
    engine: Db.Engine,
    out: std.Io.Writer.Allocating,
    params: std.ArrayList(Cell) = .empty,

    fn init(arena: Allocator, engine: Db.Engine) Builder {
        return .{ .arena = arena, .engine = engine, .out = .init(arena) };
    }

    fn raw(self: *Builder, text: []const u8) !void {
        try self.out.writer.writeAll(text);
    }

    fn name(self: *Builder, text: []const u8) !void {
        try self.raw(try Db.quote(self.arena, self.engine, text));
    }

    fn value(self: *Builder, cell: Cell) !void {
        try self.params.append(self.arena, cell);
        if (self.engine == .postgres) return self.out.writer.print("${d}", .{self.params.items.len});
        try self.raw("?");
    }

    fn where(self: *Builder, keys: []const Key) !void {
        for (keys, 0..) |k, i| {
            try self.raw(if (i == 0) " WHERE " else " AND ");
            try self.name(k.column.name);
            try self.raw(" = ");
            try self.value(k.value);
        }
    }

    fn query(self: *Builder, expect: ?usize) Query {
        return .{ .sql = self.out.written(), .params = self.params.items, .expect = expect };
    }
};

// Also matches the old values, so it can't overwrite somebody else's change unseen.
pub fn update(arena: Allocator, engine: Db.Engine, table: []const u8, keys: []const Key, changes: []const Change) !Query {
    var b: Builder = .init(arena, engine);
    try b.raw("UPDATE ");
    try b.name(table);
    for (changes, 0..) |c, i| {
        try b.raw(if (i == 0) " SET " else ", ");
        try b.name(c.column.name);
        try b.raw(" = ");
        try b.value(c.new);
    }
    try b.where(keys);
    for (changes) |c| if (comparable(engine, c.column.type)) {
        try b.raw(" AND ");
        try b.name(c.column.name);
        try b.raw(switch (engine) {
            .sqlite, .d1 => " IS ",
            .postgres => " IS NOT DISTINCT FROM ",
            .mysql => " <=> ",
        });
        try b.value(c.old);
    };
    return b.query(1);
}

// Types whose values don't compare equal to what was read from them, or don't compare at all.
fn comparable(engine: Db.Engine, column_type: []const u8) bool {
    const odd: []const []const u8 = switch (engine) {
        .sqlite, .d1 => &.{},
        .postgres => &.{ "json", "xml", "point", "polygon", "box", "path", "circle", "line" },
        .mysql => &.{ "json", "float", "double", "real", "bit", "geometry", "point", "polygon", "linestring", "vector" },
    };
    for (odd) |t| {
        if (std.ascii.eqlIgnoreCase(column_type, "jsonb")) return true;
        if (std.ascii.startsWithIgnoreCase(column_type, t)) return false;
    }
    return true;
}

pub fn delete(arena: Allocator, engine: Db.Engine, table: []const u8, keys: []const Key) !Query {
    var b: Builder = .init(arena, engine);
    try b.raw("DELETE FROM ");
    try b.name(table);
    try b.where(keys);
    return b.query(1);
}

// Columns left out get their defaults.
pub fn insert(arena: Allocator, engine: Db.Engine, table: []const u8, values: []const Set) !Query {
    var b: Builder = .init(arena, engine);
    try b.raw("INSERT INTO ");
    try b.name(table);
    if (values.len == 0) {
        try b.raw(if (engine == .mysql) " () VALUES ()" else " DEFAULT VALUES");
        return b.query(1);
    }
    for (values, 0..) |v, i| {
        try b.raw(if (i == 0) " (" else ", ");
        try b.name(v.column.name);
    }
    for (values, 0..) |v, i| {
        try b.raw(if (i == 0) ") VALUES (" else ", ");
        try b.value(v.value);
    }
    try b.raw(")");
    return b.query(1);
}

// D1 takes 100 values per statement.
const max_params = 90;

// As few statements as the parameter limit allows.
pub fn insertMany(arena: Allocator, engine: Db.Engine, table: []const u8, columns: []const Db.Column, rows: []const []const Cell) ![]const Query {
    var out: std.ArrayList(Query) = .empty;
    if (columns.len == 0) return &.{};
    const step = @max(1, max_params / columns.len);
    var at: usize = 0;
    while (at < rows.len) : (at += step) {
        const chunk = rows[at..@min(at + step, rows.len)];
        var b: Builder = .init(arena, engine);
        try b.raw("INSERT INTO ");
        try b.name(table);
        for (columns, 0..) |c, i| {
            try b.raw(if (i == 0) " (" else ", ");
            try b.name(c.name);
        }
        try b.raw(") VALUES ");
        for (chunk, 0..) |row, r| {
            if (r > 0) try b.raw(", ");
            for (row, 0..) |cell, i| {
                try b.raw(if (i == 0) "(" else ", ");
                try b.value(cell);
            }
            try b.raw(")");
        }
        try out.append(arena, b.query(chunk.len));
    }
    return out.items;
}

// --- Browsing: a table or query, filtered, sorted and paged by the database --- //

pub const Sort = struct { column: []const u8, desc: bool = false };
pub const Filter = struct { column: []const u8, text: []const u8 };

pub const View = struct {
    // One SELECT, without its `;`. Unused with `table`.
    sql: []const u8 = "",
    params: []const Cell = &.{},
    table: ?Db.Table = null,
    sort: ?Sort = null,
    filters: []const Filter = &.{},
    limit: usize = 100,
    offset: usize = 0,
};

pub const count_limit = 100_000;

pub fn browse(arena: Allocator, engine: Db.Engine, view: View) !Query {
    var b: Builder = .init(arena, engine);
    try b.raw("SELECT * FROM ");
    try source(&b, view);
    if (view.sort) |s| {
        try b.raw(" ORDER BY ");
        try b.name(s.column);
        if (s.desc) try b.raw(" DESC");
    }
    // Pages need one order; the key also settles ties.
    if (view.table) |t| {
        var first = view.sort == null;
        for (t.columns) |c| if (c.pk) {
            if (view.sort) |s| if (std.ascii.eqlIgnoreCase(s.column, c.name)) continue;
            try b.raw(if (first) " ORDER BY " else ", ");
            try b.name(c.name);
            first = false;
        };
    }
    try b.out.writer.print(" LIMIT {d}", .{view.limit});
    if (view.offset > 0) try b.out.writer.print(" OFFSET {d}", .{view.offset});
    return b.query(null);
}

// Stops counting past `count_limit`.
pub fn count(arena: Allocator, engine: Db.Engine, view: View) !Query {
    var b: Builder = .init(arena, engine);
    try b.raw("SELECT count(*) AS n FROM (SELECT 1 AS one FROM ");
    try source(&b, view);
    try b.out.writer.print(" LIMIT {d}) AS counted", .{count_limit + 1});
    return b.query(null);
}

fn source(b: *Builder, view: View) !void {
    if (view.table) |t| try b.name(t.name) else {
        // The newline ends a trailing `--` comment.
        try b.raw("(");
        try b.raw(view.sql);
        // First, so its own placeholders keep their numbers.
        try b.params.appendSlice(b.arena, view.params);
        try b.raw("\n) AS q");
    }
    var first = true;
    for (view.filters) |f| {
        const text = std.mem.trim(u8, f.text, " ");
        if (text.len == 0) continue;
        try b.raw(if (first) " WHERE " else " AND ");
        first = false;
        try condition(b, f.column, text);
    }
}

// `null`, `!null`, `=x`, `!=x`, `>x`, `>=x`, `<x`, `<=x`; anything else is "contains".
fn condition(b: *Builder, column: []const u8, text: []const u8) !void {
    if (std.ascii.eqlIgnoreCase(text, "null") or std.ascii.eqlIgnoreCase(text, "!null")) {
        try b.name(column);
        return b.raw(if (text[0] == '!') " IS NOT NULL" else " IS NULL");
    }
    for ([_][]const u8{ "!=", "<>", ">=", "<=", "=", ">", "<" }) |op| if (std.mem.startsWith(u8, text, op)) {
        const operand = std.mem.trim(u8, text[op.len..], " ");
        try b.name(column);
        try b.raw(" ");
        try b.raw(op);
        try b.raw(" ");
        // Postgres takes the type from the column; the others compare by the value's own.
        return b.value(if (b.engine == .postgres) .{ .text = operand } else number(operand) orelse .{ .text = operand });
    };
    var pattern: std.ArrayList(u8) = .empty;
    try pattern.append(b.arena, '%');
    for (text) |c| {
        if (c == '%' or c == '_' or c == '!') try pattern.append(b.arena, '!');
        try pattern.append(b.arena, c);
    }
    try pattern.append(b.arena, '%');
    switch (b.engine) {
        .sqlite, .d1 => {
            try b.name(column);
            try b.raw(" LIKE ");
        },
        .postgres => {
            try b.name(column);
            try b.raw("::text ILIKE ");
        },
        .mysql => {
            try b.raw("CAST(");
            try b.name(column);
            try b.raw(" AS CHAR) LIKE ");
        },
    }
    try b.value(.{ .text = pattern.items });
    try b.raw(" ESCAPE '!'");
}

fn number(text: []const u8) ?Cell {
    if (std.fmt.parseInt(i64, text, 10)) |i| return .{ .integer = i } else |_| {}
    const f = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(f)) .{ .float = f } else null;
}

// Whether its rows can be browsed further: only a SELECT fits in a subquery.
pub fn browsable(sql: []const u8) bool {
    var it: sql_scan.Scanner = .{ .src = sql };
    const first = it.next() orelse return false;
    return (first.is("select") or first.is("with")) and sql_scan.isRead(sql);
}

// --- Typed text --- //

// What typing `text` into a cell means: the old value's type first, then the column's.
pub fn parseCell(text: []const u8, old: Cell, column_type: []const u8) Cell {
    const as_text: Cell = .{ .text = text };
    return switch (old) {
        .integer, .float => number(text) orelse as_text,
        .boolean => boolean(text) orelse as_text,
        .text => as_text,
        .null, .blob => if (hasAny(column_type, &.{ "char", "text", "clob", "json", "date", "time", "uuid" }))
            as_text
        else if (hasAny(column_type, &.{"bool"}))
            boolean(text) orelse as_text
        else if (hasAny(column_type, &.{ "int", "real", "floa", "doub", "serial" }))
            number(text) orelse as_text
        else
            as_text,
    };
}

fn boolean(text: []const u8) ?Cell {
    for ([_][]const u8{ "true", "t", "1", "yes" }) |w| if (std.ascii.eqlIgnoreCase(text, w)) return .{ .boolean = true };
    for ([_][]const u8{ "false", "f", "0", "no" }) |w| if (std.ascii.eqlIgnoreCase(text, w)) return .{ .boolean = false };
    return null;
}

pub fn hasAny(text: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.findIgnoreCase(text, w) != null) return true;
    return false;
}

pub fn eql(a: Cell, b: Cell) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .integer => |v| v == b.integer,
        .float => |v| v == b.float,
        .boolean => |v| v == b.boolean,
        .text => |v| std.mem.eql(u8, v, b.text),
        .blob => |v| std.mem.eql(u8, v, b.blob),
    };
}

// The statement with its values written in, to read or to run elsewhere.
pub fn inlined(arena: Allocator, engine: Db.Engine, query: Query) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var it: sql_scan.Scanner = .{ .src = query.sql };
    var at: usize = 0;
    var next: usize = 0;
    while (it.next()) |t| if (t.kind == .param) {
        const i = if (t.text.len > 1) (std.fmt.parseInt(usize, t.text[1..], 10) catch continue) -| 1 else next;
        next += 1;
        if (i >= query.params.len) continue;
        try out.writer.writeAll(query.sql[at..t.start]);
        try writeLiteral(&out.writer, engine, query.params[i]);
        at = t.start + t.text.len;
    };
    try out.writer.writeAll(query.sql[at..]);
    return out.written();
}

pub fn writeLiteral(w: *std.Io.Writer, engine: Db.Engine, cell: Cell) !void {
    switch (cell) {
        .null => try w.writeAll("NULL"),
        .integer => |v| try w.print("{d}", .{v}),
        .float => |v| try w.print("{d}", .{v}),
        .boolean => |v| try w.writeAll(if (engine == .postgres) (if (v) "true" else "false") else if (v) "1" else "0"),
        .text => |v| {
            try w.writeByte('\'');
            for (v) |c| {
                if (c == '\'' or (c == '\\' and engine == .mysql)) try w.writeByte(c);
                try w.writeByte(c);
            }
            try w.writeByte('\'');
        },
        .blob => |v| if (engine == .postgres) try w.print("'\\x{x}'::bytea", .{v}) else try w.print("x'{x}'", .{v}),
    }
}
