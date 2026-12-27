// Results as text: cells on screen, exports, CSV to import, and Zig structs.
const std = @import("std");
const zx = @import("zx");
const Db = @import("Db.zig");
const statement = @import("statement.zig");

const Cell = zx.util.devtool.storage.Cell;
const Allocator = std.mem.Allocator;

pub fn cellText(arena: Allocator, cell: Cell) []const u8 {
    return switch (cell) {
        .null => "NULL",
        .integer => |v| arena.print("{d}", .{v}) catch "",
        .float => |v| arena.print("{d}", .{v}) catch "",
        .boolean => |v| if (v) "true" else "false",
        .text => |v| v,
        .blob => |v| arena.print("<{d} bytes>", .{v.len}) catch "",
    };
}

// One line of at most `max` bytes, for the grid.
pub fn cellPreview(arena: Allocator, cell: Cell) []const u8 {
    const max = 200;
    const text = cellText(arena, cell);
    if (cell != .text or text.len <= max) return text;
    var end: usize = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return arena.print("{s}…", .{text[0..end]}) catch text[0..end];
}

pub const Format = enum {
    csv,
    json,
    sql,

    pub fn label(format: Format) []const u8 {
        return switch (format) {
            .csv => "CSV",
            .json => "JSON",
            .sql => "SQL",
        };
    }

    pub fn mime(format: Format) []const u8 {
        return switch (format) {
            .csv => "text/csv",
            .json => "application/json",
            .sql => "application/sql",
        };
    }
};

pub fn write(gpa: Allocator, format: Format, engine: Db.Engine, table: []const u8, columns: []const []const u8, rows: []const []const Cell) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    switch (format) {
        .csv => {
            for (columns, 0..) |c, i| {
                if (i > 0) try w.writeByte(',');
                try csvField(w, c);
            }
            try w.writeAll("\r\n");
            for (rows) |row| {
                for (row, 0..) |cell, i| {
                    if (i > 0) try w.writeByte(',');
                    switch (cell) {
                        .null => {},
                        .text => |t| try csvField(w, t),
                        .blob => |b| try w.print("{x}", .{b}),
                        .integer => |v| try w.print("{d}", .{v}),
                        .float => |v| try w.print("{d}", .{v}),
                        .boolean => |v| try w.print("{}", .{v}),
                    }
                }
                try w.writeAll("\r\n");
            }
        },
        .json => {
            try w.writeAll("[");
            for (rows, 0..) |row, r| {
                try w.writeAll(if (r == 0) "\n  {" else ",\n  {");
                for (row, columns[0..row.len], 0..) |cell, c, i| {
                    if (i > 0) try w.writeAll(", ");
                    try std.json.Stringify.value(c, .{}, w);
                    try w.writeAll(": ");
                    switch (cell) {
                        .null => try w.writeAll("null"),
                        .text => |t| try std.json.Stringify.value(t, .{}, w),
                        .blob => |b| try w.print("\"{x}\"", .{b}),
                        .integer => |v| try w.print("{d}", .{v}),
                        .float => |v| try w.print("{d}", .{v}),
                        .boolean => |v| try w.print("{}", .{v}),
                    }
                }
                try w.writeAll("}");
            }
            try w.writeAll(if (rows.len == 0) "]\n" else "\n]\n");
        },
        .sql => for (rows) |row| {
            const name = try Db.quote(gpa, engine, table);
            defer gpa.free(name);
            try w.print("INSERT INTO {s} (", .{name});
            for (columns[0..row.len], 0..) |c, i| {
                const column = try Db.quote(gpa, engine, c);
                defer gpa.free(column);
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(column);
            }
            try w.writeAll(") VALUES (");
            for (row, 0..) |cell, i| {
                if (i > 0) try w.writeAll(", ");
                try statement.writeLiteral(w, engine, cell);
            }
            try w.writeAll(");\n");
        },
    }
    return out.toOwnedSlice();
}

fn csvField(w: *std.Io.Writer, text: []const u8) !void {
    // An empty field is NULL, so empty text is quoted.
    if (text.len > 0 and std.mem.findAny(u8, text, ",\"\r\n") == null) return w.writeAll(text);
    try w.writeByte('"');
    for (text) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

// A null field was empty and unquoted.
pub const Csv = struct {
    header: []const []const u8 = &.{},
    rows: []const []const ?[]const u8 = &.{},
};

// Comma, semicolon or tab separated, whichever the header uses; the first line names the columns.
pub fn parseCsv(arena: Allocator, src: []const u8) !Csv {
    const text = if (std.mem.startsWith(u8, src, "\xef\xbb\xbf")) src[3..] else src;
    const first = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    var separator: u8 = ',';
    for ([_]u8{ ';', '\t' }) |c| {
        if (std.mem.countScalar(u8, first, c) > std.mem.countScalar(u8, first, separator)) separator = c;
    }

    var rows: std.ArrayList([]const ?[]const u8) = .empty;
    var row: std.ArrayList(?[]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        var field: ?[]const u8 = null;
        if (text[i] == '"') {
            var out: std.ArrayList(u8) = .empty;
            i += 1;
            while (true) {
                const end = std.mem.findScalarPos(u8, text, i, '"') orelse return error.UnclosedQuote;
                try out.appendSlice(arena, text[i..end]);
                i = end + 1;
                if (i >= text.len or text[i] != '"') break;
                try out.append(arena, '"');
                i += 1;
            }
            field = out.items;
        } else {
            const start = i;
            while (i < text.len and text[i] != separator and text[i] != '\n' and text[i] != '\r') i += 1;
            if (i > start) field = text[start..i];
        }
        try row.append(arena, field);
        if (i < text.len and text[i] == separator) {
            i += 1;
            // The separator promised one more field.
            if (i == text.len) try row.append(arena, null);
            continue;
        }
        if (i < text.len and text[i] == '\r') i += 1;
        if (i < text.len and text[i] == '\n') i += 1 else if (i < text.len) return error.UnexpectedText;
        const blank = row.items.len == 1 and row.items[0] == null;
        if (!blank) try rows.append(arena, try row.toOwnedSlice(arena));
        row.clearRetainingCapacity();
    }
    if (row.items.len > 0) try rows.append(arena, row.items);
    if (rows.items.len == 0) return .{};

    const header = try arena.alloc([]const u8, rows.items[0].len);
    for (rows.items[0], header) |f, *h| h.* = std.mem.trim(u8, f orelse "", " ");
    return .{ .header = header, .rows = rows.items[1..] };
}

pub const Import = struct {
    columns: []const Db.Column = &.{},
    rows: []const []const Cell = &.{},
    // What stops it, or empty.
    problem: []const u8 = "",
};

// CSV fields as values for `table`. Unknown columns stop it rather than being dropped.
pub fn importCsv(arena: Allocator, table: Db.Table, src: []const u8) !Import {
    const csv = parseCsv(arena, src) catch |err| return .{ .problem = switch (err) {
        error.UnclosedQuote => "A quoted field never ends.",
        error.UnexpectedText => "There is text after a closing quote.",
        else => |e| return e,
    } };
    if (csv.rows.len == 0) return .{ .problem = "Add a header line and at least one row." };
    const columns = try arena.alloc(Db.Column, csv.header.len);
    for (csv.header, columns, 0..) |h, *c, i| {
        c.* = table.column(h) orelse return .{ .problem = try arena.print("{s} has no column \"{s}\".", .{ table.name, h }) };
        for (columns[0..i]) |other| if (std.mem.eql(u8, other.name, c.name)) return .{ .problem = try arena.print("The column \"{s}\" is there twice.", .{h}) };
    }
    const rows = try arena.alloc([]const Cell, csv.rows.len);
    for (csv.rows, rows, 2..) |fields, *row, line| {
        if (fields.len != columns.len) return .{ .problem = try arena.print("Row {d} has {d} fields; the header has {d}.", .{ line, fields.len, columns.len }) };
        const cells = try arena.alloc(Cell, fields.len);
        for (fields, columns, cells) |f, c, *cell| cell.* = if (f) |text| statement.parseCell(text, .null, c.type) else .null;
        row.* = cells;
    }
    return .{ .columns = columns, .rows = rows };
}

pub fn zigStruct(arena: Allocator, name: []const u8, columns: []const Db.Column) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("const {s} = struct {{\n", .{try typeName(arena, name)});
    for (columns) |c| try w.print("    {f}: {s}{s},\n", .{ std.zig.fmtId(c.name), if (c.nullable and !c.pk) "?" else "", zigType(c.type) });
    try w.writeAll("};\n");
    return out.written();
}

// The columns of a query, typed by the values it returned.
pub fn resultColumns(arena: Allocator, names: []const []const u8, rows: []const []const Cell) ![]const Db.Column {
    const out = try arena.alloc(Db.Column, names.len);
    for (names, out, 0..) |name, *c, i| {
        c.* = .{ .name = name, .type = "text", .nullable = false, .pk = false };
        for (rows) |row| if (i < row.len) switch (row[i]) {
            .null => c.nullable = true,
            .integer => if (!std.mem.eql(u8, c.type, "real")) {
                c.type = "integer";
            },
            .float => c.type = "real",
            .boolean => c.type = "boolean",
            .text => {},
            .blob => c.type = "blob",
        };
    }
    return out;
}

fn zigType(column_type: []const u8) []const u8 {
    if (statement.hasAny(column_type, &.{ "interval", "point" })) return "[]const u8";
    if (statement.hasAny(column_type, &.{"bool"}) or std.ascii.eqlIgnoreCase(column_type, "tinyint(1)")) return "bool";
    if (statement.hasAny(column_type, &.{ "int", "serial" })) return "i64";
    if (statement.hasAny(column_type, &.{ "real", "floa", "doub" })) return "f64";
    return "[]const u8";
}

// `order_items` as `OrderItems`.
fn typeName(arena: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper = true;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            upper = true;
            continue;
        }
        if (out.items.len == 0 and std.ascii.isDigit(c)) try out.append(arena, 'T');
        try out.append(arena, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    return if (out.items.len == 0) "Row" else out.items;
}

// Indented when it's a JSON object or array, or null.
pub fn prettyJson(arena: Allocator, text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2 or (trimmed[0] != '{' and trimmed[0] != '[')) return null;
    // Numbers stay as written.
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{ .parse_numbers = false }) catch return null;
    return std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_2 }) catch null;
}

// The first 4 KB, 16 bytes a line.
pub fn hexDump(arena: Allocator, data: []const u8) []const u8 {
    const shown = data[0..@min(data.len, 4096)];
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var at: usize = 0;
    while (at < shown.len) : (at += 16) {
        const row = shown[at..@min(at + 16, shown.len)];
        w.print("{x:0>8}  ", .{at}) catch break;
        for (0..16) |i| {
            if (i < row.len) w.print("{x:0>2} ", .{row[i]}) catch break else w.writeAll("   ") catch break;
        }
        w.writeByte(' ') catch break;
        for (row) |c| w.writeByte(if (std.ascii.isPrint(c)) c else '.') catch break;
        w.writeByte('\n') catch break;
    }
    if (shown.len < data.len) w.writeAll("…") catch {};
    return out.written();
}
