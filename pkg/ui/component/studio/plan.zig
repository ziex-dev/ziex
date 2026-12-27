// Query plans of every engine as one indented list.
const std = @import("std");
const zx = @import("zx");
const Db = @import("Db.zig");

const storage = zx.util.devtool.storage;

pub const Node = struct {
    text: []const u8,
    depth: usize = 0,
    // Reads a whole table.
    scan: bool = false,
};

// Never runs the statement it explains.
pub fn explain(arena: std.mem.Allocator, engine: Db.Engine, sql: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ switch (engine) {
        .sqlite, .d1 => "EXPLAIN QUERY PLAN ",
        .postgres => "EXPLAIN ",
        .mysql => "EXPLAIN FORMAT=TREE ",
    }, sql });
}

pub fn parse(arena: std.mem.Allocator, engine: Db.Engine, result: storage.Statement) ![]const Node {
    var out: std.ArrayList(Node) = .empty;
    switch (engine) {
        // Rows of id, parent, notused, detail; parents come first.
        .sqlite, .d1 => {
            var ids: std.ArrayList(i64) = .empty;
            for (result.rows) |row| {
                if (row.len < 4 or row[0] != .integer or row[1] != .integer or row[3] != .text) return error.UnexpectedPlan;
                const depth = for (ids.items, 0..) |id, i| {
                    if (id == row[1].integer) break out.items[i].depth + 1;
                } else 0;
                const text = row[3].text;
                try ids.append(arena, row[0].integer);
                // `SCAN t USING INDEX` still reads all of it, but from the index.
                const scan = std.mem.startsWith(u8, text, "SCAN ") and
                    std.mem.find(u8, text, " USING ") == null and
                    std.mem.find(u8, text, "CONSTANT ROW") == null and
                    std.mem.find(u8, text, "SUBQUERY") == null and
                    std.mem.find(u8, text, "(") == null;
                try out.append(arena, .{ .text = text, .depth = depth, .scan = scan });
            }
        },
        // Text whose indentation is the tree, a line per row (Postgres) or all in one (MySQL).
        .postgres, .mysql => {
            var indents: std.ArrayList(usize) = .empty;
            for (result.rows) |row| {
                if (row.len == 0 or row[0] != .text) return error.UnexpectedPlan;
                var lines = std.mem.splitScalar(u8, row[0].text, '\n');
                while (lines.next()) |line| {
                    const body = std.mem.trimStart(u8, line, " ");
                    if (body.len == 0) continue;
                    const indent = line.len - body.len;
                    while (indents.items.len > 0 and indents.items[indents.items.len - 1] >= indent) _ = indents.pop();
                    const text = if (std.mem.startsWith(u8, body, "->")) std.mem.trimStart(u8, body[2..], " ") else body;
                    try out.append(arena, .{
                        .text = text,
                        .depth = indents.items.len,
                        .scan = std.mem.find(u8, text, "Seq Scan on") != null or
                            (std.mem.startsWith(u8, text, "Table scan on") and std.mem.find(u8, text, "<temporary>") == null),
                    });
                    try indents.append(arena, indent);
                }
            }
        },
    }
    return out.items;
}
