/// The SQL studio's model: schema queries and checks for one database engine, statement
/// splitting and execution, and name completion.
const Db = @This();

const std = @import("std");
const zx = @import("zx");

pub const lexer = @import("lexer.zig");
pub const origin = @import("origin.zig");
pub const statement = @import("statement.zig");
pub const format = @import("format.zig");
pub const plan = @import("plan.zig");
pub const diagram = @import("diagram.zig");
const storage = zx.util.devtool.storage;

engine: Engine,

pub const Engine = storage.Engine;

// Only when the name needs it: keywords, spaces, capitals.
pub fn quote(gpa: std.mem.Allocator, engine: Engine, name: []const u8) ![]const u8 {
    const plain = for (name, 0..) |c, i| {
        if (!isIdent(c) or std.ascii.isUpper(c) or (i == 0 and std.ascii.isDigit(c))) break false;
    } else name.len > 0;
    if (plain and !lexer.isKeyword(name) and !std.ascii.eqlIgnoreCase(name, "user")) return gpa.dupe(u8, name);
    const mark: []const u8 = if (engine == .mysql) "`" else "\"";
    const escaped = try std.mem.replaceOwned(u8, gpa, name, mark, if (engine == .mysql) "``" else "\"\"");
    defer gpa.free(escaped);
    return std.mem.concat(gpa, u8, &.{ mark, escaped, mark });
}

pub fn selectTable(gpa: std.mem.Allocator, engine: Engine, name: []const u8) ![]u8 {
    const quoted_name = try quote(gpa, engine, name);
    defer gpa.free(quoted_name);
    return gpa.print("SELECT * FROM {s} LIMIT 100;", .{quoted_name});
}

pub fn schema(self: Db, database: *zx.Db, arena: std.mem.Allocator, io: std.Io) ![]const Table {
    const response = try storage.database(database, arena, io, self.engine, .{ .op = .query, .limit = schema_limit, .statements = &schemaQueries(self.engine) });
    return tablesFrom(arena, response.statements);
}

pub const schema_limit = 100_000;

// Columns, then foreign keys: a database that can't list the second still gets its tables.
pub fn schemaQueries(engine: Engine) [2]storage.Query {
    return .{ .{ .sql = schemaSql(engine) }, .{ .sql = foreignKeySql(engine) } };
}

pub fn schemaSql(engine: Engine) []const u8 {
    return switch (engine) {
        .sqlite, .d1 =>
        \\SELECT m.name AS tbl, p.name AS col, p.type AS type, NOT p."notnull" AS nullable, p.pk > 0 AS pk,
        \\  m.type = 'view' AS is_view
        \\FROM sqlite_master m JOIN pragma_table_info(m.name) p
        \\WHERE m.type IN ('table', 'view') AND m.name NOT LIKE 'sqlite_%' AND m.name NOT LIKE '\_cf\_%' ESCAPE '\'
        \\ORDER BY m.name, p.cid
        ,
        .postgres =>
        \\SELECT c.table_name::text AS tbl, c.column_name::text AS col, c.data_type::text AS type,
        \\  c.is_nullable = 'YES' AS nullable,
        \\  EXISTS (
        \\    SELECT 1 FROM information_schema.table_constraints t
        \\    JOIN information_schema.key_column_usage k USING (constraint_schema, constraint_name)
        \\    WHERE t.constraint_type = 'PRIMARY KEY' AND k.table_schema = c.table_schema
        \\      AND k.table_name = c.table_name AND k.column_name = c.column_name
        \\  ) AS pk,
        \\  EXISTS (
        \\    SELECT 1 FROM information_schema.views v
        \\    WHERE v.table_schema = c.table_schema AND v.table_name = c.table_name
        \\  ) AS is_view
        \\FROM information_schema.columns c
        \\WHERE c.table_schema = 'public'
        \\ORDER BY c.table_name, c.ordinal_position
        ,
        .mysql =>
        \\SELECT table_name AS tbl, column_name AS col, column_type AS type,
        \\  is_nullable = 'YES' AS nullable, column_key = 'PRI' AS pk,
        \\  table_name IN (SELECT v.table_name FROM information_schema.views v WHERE v.table_schema = DATABASE()) AS is_view
        \\FROM information_schema.columns
        \\WHERE table_schema = DATABASE()
        \\ORDER BY table_name, ordinal_position
        ,
    };
}

fn foreignKeySql(engine: Engine) []const u8 {
    return switch (engine) {
        .sqlite, .d1 =>
        \\SELECT m.name AS tbl, f."from" AS col, f."table" AS ref, f."to" AS refcol
        \\FROM sqlite_master m JOIN pragma_foreign_key_list(m.name) f
        \\WHERE m.type = 'table' ORDER BY m.name, f.id, f.seq
        ,
        .postgres =>
        \\SELECT r.relname::text AS tbl, a.attname::text AS col, f.relname::text AS ref, b.attname::text AS refcol
        \\FROM pg_constraint c
        \\CROSS JOIN LATERAL unnest(c.conkey, c.confkey) AS k(con, conf)
        \\JOIN pg_class r ON r.oid = c.conrelid
        \\JOIN pg_namespace n ON n.oid = r.relnamespace
        \\JOIN pg_class f ON f.oid = c.confrelid
        \\JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.con
        \\JOIN pg_attribute b ON b.attrelid = c.confrelid AND b.attnum = k.conf
        \\WHERE c.contype = 'f' AND n.nspname = 'public' ORDER BY 1, 2
        ,
        .mysql =>
        \\SELECT table_name AS tbl, column_name AS col, referenced_table_name AS ref, referenced_column_name AS refcol
        \\FROM information_schema.key_column_usage
        \\WHERE table_schema = DATABASE() AND referenced_table_name IS NOT NULL
        \\ORDER BY table_name, ordinal_position
        ,
    };
}

// What defines a table besides its columns: rows of a name and its SQL.
pub fn definitionQuery(arena: std.mem.Allocator, engine: Engine, table: Table) !storage.Query {
    const params = try arena.dupe(storage.Cell, &.{.{ .text = table.name }});
    return switch (engine) {
        .sqlite, .d1 => .{ .sql = "SELECT name, sql FROM sqlite_master WHERE tbl_name = ? AND sql IS NOT NULL ORDER BY type DESC, name", .params = params },
        .postgres => .{ .sql = if (table.view)
            "SELECT viewname::text AS name, definition AS sql FROM pg_views WHERE schemaname = 'public' AND viewname = $1"
        else
            "SELECT indexname::text AS name, indexdef AS sql FROM pg_indexes WHERE schemaname = 'public' AND tablename = $1 ORDER BY indexname", .params = params },
        .mysql => .{ .sql = try arena.print("SHOW CREATE {s} {s}", .{ if (table.view) "VIEW" else "TABLE", try quote(arena, engine, table.name) }) },
    };
}

// Postgres doesn't keep a table's SQL, so this rebuilds the parts the studio knows.
pub fn createTable(arena: std.mem.Allocator, engine: Engine, table: Table) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("CREATE TABLE {s} (", .{try quote(arena, engine, table.name)});
    var keys: std.ArrayList([]const u8) = .empty;
    for (table.columns, 0..) |c, i| {
        const name = try quote(arena, engine, c.name);
        if (c.pk) try keys.append(arena, name);
        try w.print("{s}\n    {s} {s}{s}", .{ if (i == 0) "" else ",", name, c.type, if (c.nullable) "" else " NOT NULL" });
    }
    if (keys.items.len > 0) try w.print(",\n    PRIMARY KEY ({s})", .{try std.mem.join(arena, ", ", keys.items)});
    for (table.foreign_keys) |fk| try w.print(",\n    FOREIGN KEY ({s}) REFERENCES {s} ({s})", .{
        try quote(arena, engine, fk.column), try quote(arena, engine, fk.table), try quote(arena, engine, fk.target),
    });
    try w.writeAll("\n);");
    return out.written();
}

pub const Diagnostic = struct {
    message: []const u8,
    start: u32 = 0,
    end: u32 = 0,
};

pub const Column = struct {
    name: []const u8,
    type: []const u8,
    nullable: bool,
    pk: bool,
};

// One column of a key; a composite key has several.
pub const ForeignKey = struct { column: []const u8, table: []const u8, target: []const u8 };

pub const Table = struct {
    name: []const u8,
    columns: []const Column,
    view: bool = false,
    foreign_keys: []const ForeignKey = &.{},

    pub fn clone(self: Table, arena: std.mem.Allocator) !Table {
        const columns = try arena.alloc(Column, self.columns.len);
        for (self.columns, columns) |c, *o| o.* = .{ .name = try arena.dupe(u8, c.name), .type = try arena.dupe(u8, c.type), .nullable = c.nullable, .pk = c.pk };
        const keys = try arena.alloc(ForeignKey, self.foreign_keys.len);
        for (self.foreign_keys, keys) |k, *o| o.* = .{ .column = try arena.dupe(u8, k.column), .table = try arena.dupe(u8, k.table), .target = try arena.dupe(u8, k.target) };
        return .{ .name = try arena.dupe(u8, self.name), .columns = columns, .view = self.view, .foreign_keys = keys };
    }

    pub fn foreignKey(self: Table, name: []const u8) ?ForeignKey {
        for (self.foreign_keys) |fk| if (std.ascii.eqlIgnoreCase(fk.column, name)) return fk;
        return null;
    }

    pub fn column(self: Table, name: []const u8) ?Column {
        for (self.columns) |c| if (std.ascii.eqlIgnoreCase(c.name, name)) return c;
        return null;
    }
};

pub const Kind = @import("sql_token").Kind;
pub const Token = @import("sql_token").Token;

pub const Suggestion = struct {
    label: []const u8,
    detail: []const u8,
    kind: Kind,
};

pub const Span = struct { start: u32, end: u32 };

// From the results of `schemaQueries`.
pub fn tablesFrom(arena: std.mem.Allocator, results: []const storage.Statement) ![]const Table {
    if (results.len == 0) return error.NoSchema;
    if (results[0].err != null) return error.SchemaFailed;
    const rows = results[0].rows;
    if (rows.len == 0) return &.{};
    const names = results[0].columns;
    const tbl = try indexOf(names, "tbl");
    const col = try indexOf(names, "col");
    const kind = try indexOf(names, "type");
    const nullable = try indexOf(names, "nullable");
    const pk = try indexOf(names, "pk");
    const is_view = try indexOf(names, "is_view");

    var tables: std.ArrayList(Table) = .empty;
    var columns: std.ArrayList(Column) = .empty;
    for (rows, 0..) |row, i| {
        try columns.append(arena, .{ .name = textOf(row[col]), .type = textOf(row[kind]), .nullable = truthy(row[nullable]), .pk = truthy(row[pk]) });
        const name = textOf(row[tbl]);
        if (i + 1 < rows.len and std.mem.eql(u8, name, textOf(rows[i + 1][tbl]))) continue;
        try tables.append(arena, .{ .name = name, .columns = try columns.toOwnedSlice(arena), .view = truthy(row[is_view]) });
    }

    if (results.len > 1 and results[1].err == null) for (tables.items) |*t| {
        var keys: std.ArrayList(ForeignKey) = .empty;
        for (results[1].rows) |row| {
            if (row.len < 4 or !std.mem.eql(u8, textOf(row[0]), t.name)) continue;
            const target = findTable(tables.items, textOf(row[2])) orelse continue;
            // SQLite leaves out the column when it's the other table's primary key.
            const column = if (row[3] == .text) row[3].text else for (target.columns) |c| {
                if (c.pk) break c.name;
            } else continue;
            try keys.append(arena, .{ .column = textOf(row[1]), .table = target.name, .target = column });
        }
        t.foreign_keys = keys.items;
    };
    return tables.items;
}

fn indexOf(names: []const []const u8, name: []const u8) !usize {
    for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, name)) return i;
    return error.MissingColumn;
}

fn textOf(cell: storage.Cell) []const u8 {
    return switch (cell) {
        .text, .blob => |t| t,
        else => "",
    };
}

fn truthy(cell: storage.Cell) bool {
    return switch (cell) {
        .integer => |v| v != 0,
        .boolean => |v| v,
        .text, .blob => |t| t.len > 0 and (t[0] == '1' or t[0] == 't'),
        else => false,
    };
}

// Where the database points at, falling back to the name it quotes and then the whole statement.
pub fn describe(src: []const u8, span: Span, err: storage.Statement.Err) Diagnostic {
    const stmt = src[span.start..span.end];
    var range = span;
    if (err.offset) |at| {
        if (at < stmt.len) range = word(src, span.start + @as(u32, @intCast(at)));
    } else if (err.detailed) if (quoted(err.message)) |q| {
        if (std.ascii.findIgnoreCase(stmt, q)) |at| range = .{ .start = span.start + @as(u32, @intCast(at)), .end = span.start + @as(u32, @intCast(at + q.len)) };
    };
    return .{ .message = err.message, .start = range.start, .end = range.end };
}

fn word(src: []const u8, at: u32) Span {
    var end = at;
    while (end < src.len and isIdent(src[end])) end += 1;
    return .{ .start = at, .end = @max(end, @min(at + 1, @as(u32, @intCast(src.len)))) };
}

// First '…' or "…" in a message, e.g. MySQL's `near 'FORM customers'` or `Unknown column 'age'`.
fn quoted(message: []const u8) ?[]const u8 {
    const open = std.mem.findAny(u8, message, "'\"") orelse return null;
    const close = std.mem.findScalarPos(u8, message, open + 1, message[open]) orelse return null;
    return if (close > open + 1) message[open + 1 .. close] else null;
}

// Statement ranges in `src`, split on `;` outside strings, comments and dollar quotes; trimmed,
// and skipping ones that hold only comments.
pub fn split(gpa: std.mem.Allocator, src: []const u8) ![]const Span {
    var out: std.ArrayList(Span) = .empty;
    var code: ?Span = null;
    var i: usize = 0;
    while (i < src.len) {
        const at = i;
        const c = src[i];
        if (c == ';') {
            if (code) |s| try out.append(gpa, s);
            code = null;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], "--")) {
            i = std.mem.findScalarPos(u8, src, i, '\n') orelse src.len;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], "/*")) {
            i = if (std.mem.findPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
            continue;
        }
        i = switch (c) {
            '\'', '"', '`' => if (std.mem.findScalarPos(u8, src, i + 1, c)) |e| e + 1 else src.len,
            '$' => dollarQuoteEnd(src, i) orelse i + 1,
            else => i + 1,
        };
        if (std.ascii.isWhitespace(c)) continue;
        const begin: u32 = if (code) |s| s.start else @intCast(at);
        code = .{ .start = begin, .end = @intCast(i) };
    }
    if (code) |s| try out.append(gpa, s);
    return out.toOwnedSlice(gpa);
}

// `$tag$ … $tag$` (Postgres); `$1` placeholders aren't quotes.
fn dollarQuoteEnd(src: []const u8, i: usize) ?usize {
    const close = std.mem.findScalarPos(u8, src, i + 1, '$') orelse return null;
    const tag_name = src[i + 1 .. close];
    if (tag_name.len > 0 and std.ascii.isDigit(tag_name[0])) return null;
    for (tag_name) |ch| if (!isIdent(ch)) return null;
    const tag = src[i .. close + 1];
    return if (std.mem.findPos(u8, src, close + 1, tag)) |e| e + tag.len else src.len;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn findTable(tables: []const Table, name: []const u8) ?Table {
    for (tables) |t| if (std.ascii.eqlIgnoreCase(t.name, name)) return t;
    return null;
}

// Names for the word at `caret`: after `tbl.` that table's columns, else every table and column.
pub fn complete(arena: std.mem.Allocator, tables: []const Table, text: []const u8, caret: usize) ![]const Suggestion {
    var out: std.ArrayList(Suggestion) = .empty;
    const start = identStart(text, @min(caret, text.len));
    if (start > 0 and text[start - 1] == '.') {
        const table = findTable(tables, nameBefore(text, start - 1)) orelse return &.{};
        for (table.columns) |c| try out.append(arena, .{ .label = c.name, .detail = c.type, .kind = .column });
        return out.items;
    }
    for (tables) |t| try out.append(arena, .{ .label = t.name, .detail = if (t.view) "view" else "table", .kind = .table });
    // One of each name, with where it's from.
    var seen: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (tables) |t| for (t.columns) |c| {
        const found = try seen.getOrPut(arena, c.name);
        found.value_ptr.* = if (found.found_existing) try arena.print("{s}, {s}", .{ found.value_ptr.*, t.name }) else t.name;
    };
    for (seen.keys(), seen.values()) |name, from| try out.append(arena, .{ .label = name, .detail = from, .kind = .column });
    return out.items;
}

// The name that ends at `end`, without its quotes.
fn nameBefore(text: []const u8, end: usize) []const u8 {
    if (end > 1 and (text[end - 1] == '"' or text[end - 1] == '`')) {
        const open = std.mem.findScalarLast(u8, text[0 .. end - 1], text[end - 1]) orelse return "";
        return text[open + 1 .. end - 1];
    }
    return text[identStart(text, end)..end];
}

fn identStart(text: []const u8, end: usize) usize {
    var i = end;
    while (i > 0 and isIdent(text[i - 1])) i -= 1;
    return i;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}
