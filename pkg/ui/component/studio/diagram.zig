// Where the tables of a schema diagram go: each one right of the tables it refers to.
const std = @import("std");
const Db = @import("Db.zig");

pub const box_width = 210;
pub const row_height = 22;
pub const header_height = 28;
const gap_x = 90;
const gap_y = 28;
const margin = 20;

pub const Box = struct { table: Db.Table, x: usize, y: usize, height: usize };
// Between a column and the one it refers to.
pub const Link = struct { x1: usize, y1: usize, x2: usize, y2: usize, back: bool };

pub const Diagram = struct {
    boxes: []const Box = &.{},
    links: []const Link = &.{},
    width: usize = 0,
    height: usize = 0,
};

pub fn layout(arena: std.mem.Allocator, tables: []const Db.Table) !Diagram {
    const levels = try arena.alloc(usize, tables.len);
    @memset(levels, 0);
    // Cycles would push each other right forever.
    const max_level = 6;
    for (0..@min(tables.len, max_level)) |_| {
        for (tables, levels) |t, *level| for (t.foreign_keys) |fk| {
            const target = indexOf(tables, fk.table) orelse continue;
            if (!std.mem.eql(u8, tables[target].name, t.name)) level.* = @min(max_level, @max(level.*, levels[target] + 1));
        };
    }

    // Tall schemas wrap into more columns instead of one endless one.
    const max_height = 1100;
    var diagram: Diagram = .{};
    const boxes = try arena.alloc(Box, tables.len);
    var x: usize = margin;
    for (0..max_level + 1) |level| {
        var y: usize = margin;
        var used = false;
        for (tables, levels, boxes) |t, l, *box| if (l == level) {
            const height = header_height + t.columns.len * row_height;
            if (y > margin and y + height > max_height) {
                x += box_width + gap_x;
                y = margin;
            }
            box.* = .{ .table = t, .x = x, .y = y, .height = height };
            y += height + gap_y;
            diagram.height = @max(diagram.height, y);
            used = true;
        };
        if (used) x += box_width + gap_x;
    }
    diagram.width = x;
    diagram.boxes = boxes;

    var links: std.ArrayList(Link) = .empty;
    for (boxes) |from| for (from.table.foreign_keys) |fk| {
        const to = boxes[indexOf(tables, fk.table) orelse continue];
        // The target is normally on the left; otherwise leave from the right side.
        const back = to.x >= from.x;
        try links.append(arena, .{
            .x1 = if (back) from.x + box_width else from.x,
            .y1 = rowY(from, fk.column),
            .x2 = to.x + box_width,
            .y2 = rowY(to, fk.target),
            .back = back,
        });
    };
    diagram.links = links.items;
    return diagram;
}

fn indexOf(tables: []const Db.Table, name: []const u8) ?usize {
    for (tables, 0..) |t, i| if (std.ascii.eqlIgnoreCase(t.name, name)) return i;
    return null;
}

fn rowY(box: Box, column: []const u8) usize {
    for (box.table.columns, 0..) |c, i| {
        if (std.ascii.eqlIgnoreCase(c.name, column)) return box.y + header_height + i * row_height + row_height / 2;
    }
    return box.y + header_height / 2;
}

pub fn path(arena: std.mem.Allocator, link: Link) []const u8 {
    if (link.back) {
        const bend = @max(link.x1, link.x2) + gap_x / 2;
        return arena.print("M{d} {d} C{d} {d} {d} {d} {d} {d}", .{ link.x1, link.y1, bend, link.y1, bend, link.y2, link.x2, link.y2 }) catch "";
    }
    const middle = (link.x1 + link.x2) / 2;
    return arena.print("M{d} {d} C{d} {d} {d} {d} {d} {d}", .{ link.x1, link.y1, middle, link.y1, middle, link.y2, link.x2, link.y2 }) catch "";
}
