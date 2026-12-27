// Which table and columns a result came from, so its rows can be edited in place. Anything it
// can't be sure of is read-only, with the reason.
const std = @import("std");
const zx = @import("zx");
const Db = @import("Db.zig");

const sql_scan = zx.util.devtool.sql;
const Token = sql_scan.Token;

pub const Origin = struct {
    table: ?Db.Table = null,
    // Per result column, the table's column it shows; null for expressions.
    columns: []const ?usize = &.{},
    // Why the rows can't be edited; empty when they can.
    why: []const u8 = "",

    pub fn editable(self: Origin) bool {
        return self.table != null and self.why.len == 0;
    }

    pub fn column(self: Origin, i: usize) ?Db.Column {
        const table = self.table orelse return null;
        if (i >= self.columns.len) return null;
        return table.columns[self.columns[i] orelse return null];
    }
};

pub fn of(arena: std.mem.Allocator, engine: Db.Engine, sql: []const u8, result: []const []const u8, tables: []const Db.Table) !Origin {
    var tokens: std.ArrayList(Token) = .empty;
    var it: sql_scan.Scanner = .{ .src = sql };
    while (it.next()) |t| try tokens.append(arena, t);
    const all = tokens.items;

    if (all.len == 0 or !all[0].is("select")) return .{ .why = "Only rows of a plain SELECT can be edited" };
    if (all.len > 1 and (all[1].is("distinct") or all[1].is("all"))) return .{ .why = "DISTINCT rows can't be edited" };

    // The select list ends at the first FROM outside parentheses.
    var depth: usize = 0;
    const from = for (all, 0..) |t, i| {
        if (t.is("(")) depth += 1;
        if (t.is(")")) depth -|= 1;
        if (depth == 0 and t.is("from")) break i;
    } else return .{ .why = "These rows don't come from a table" };

    const one_table = "Only rows of a single table can be edited";
    var i = from + 1;
    if (i >= all.len or !all[i].isName()) return .{ .why = one_table };
    var name = all[i].name();
    i += 1;
    if (i + 1 < all.len and all[i].is(".")) {
        // Other schemas aren't in the table list, and may have tables of the same name.
        if (!std.ascii.eqlIgnoreCase(name, "main") and !std.ascii.eqlIgnoreCase(name, "public")) return .{ .why = "Only tables of the default schema can be edited" };
        name = all[i + 1].name();
        i += 2;
    }
    if (i < all.len and all[i].is("as")) i += 1;
    if (i < all.len and all[i].isName() and !isClause(all[i])) i += 1;
    if (i < all.len and !isClause(all[i]) and !all[i].is(";")) return .{ .why = one_table };
    depth = 0;
    for (all[i..]) |t| {
        if (t.is("(")) depth += 1;
        if (t.is(")")) depth -|= 1;
        if (depth > 0) continue;
        for ([_][]const u8{ "group", "having", "union", "intersect", "except", "join" }) |w| {
            if (t.is(w)) return .{ .why = "Grouped or combined rows can't be edited" };
        }
    }

    const table = Db.findTable(tables, name) orelse return .{ .why = one_table };

    var columns: std.ArrayList(?usize) = .empty;
    var start: usize = 1;
    depth = 0;
    for (all[1 .. from + 1], 1..) |t, at| {
        if (t.is("(")) depth += 1;
        if (t.is(")")) depth -|= 1;
        if (depth > 0 or !(t.is(",") or at == from)) continue;
        const item = all[start..at];
        start = at + 1;
        if (item.len > 0 and item[item.len - 1].is("*") and (item.len == 1 or (item.len == 3 and item[1].is(".")))) {
            for (0..table.columns.len) |c| try columns.append(arena, c);
        } else try columns.append(arena, columnOf(engine, table, item));
    }
    if (columns.items.len != result.len) return .{ .why = "The columns couldn't be matched to the table" };

    var origin: Origin = .{ .table = table, .columns = columns.items };
    if (table.view) {
        origin.why = "Views can't be edited";
        return origin;
    }
    var has_key = false;
    for (table.columns, 0..) |c, n| if (c.pk) {
        has_key = true;
        const shown = for (columns.items) |mapped| {
            if (mapped == n) break true;
        } else false;
        if (!shown) {
            origin.why = try arena.print("Select the primary key ({s}) to edit rows", .{c.name});
            return origin;
        }
    };
    if (!has_key) origin.why = "This table has no primary key, so its rows can't be told apart";
    return origin;
}

fn isClause(t: Token) bool {
    for ([_][]const u8{ "where", "order", "limit", "offset", "group", "having", "union", "intersect", "except", "fetch", "for", "window" }) |w| if (t.is(w)) return true;
    return false;
}

// `col`, `t.col`, or either with an alias.
fn columnOf(engine: Db.Engine, table: Db.Table, full: []const Token) ?usize {
    var item = full;
    if (item.len >= 3 and item[item.len - 2].is("as")) {
        item = item[0 .. item.len - 2];
    } else if (item.len == 2 or (item.len == 4 and item[1].is("."))) {
        if (!item[item.len - 1].isName()) return null;
        item = item[0 .. item.len - 1];
    }
    if (item.len == 3 and item[1].is(".")) item = item[2..];
    if (item.len != 1 or !item[0].isName()) return null;
    // MySQL reads "…" as a string.
    if (engine == .mysql and item[0].text[0] == '"') return null;
    for (table.columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, item[0].name())) return i;
    return null;
}
