// What the studio's editor knows: names to complete and describe, and colors without a grammar.
const std = @import("std");
const zx = @import("zx");
const editor = @import("editor");
const Db = @import("Db.zig");
const lexer = @import("lexer.zig");
const core = editor.core;
const features = editor.features;
const View = editor.View;
const gpa = zx.allocator;

pub const highlighter: View.Highlighter = .{ .highlight = highlight };

fn highlight(_: ?*anyopaque, arena: std.mem.Allocator, request: core.highlight.Request) anyerror!core.highlight.Response {
    // Nothing is kept between requests.
    const text = request.text orelse return .{ .unknown = true };
    const found = try lexer.tokenize(arena, text);
    var out: std.ArrayList(core.tokens.Token) = .empty;
    for (found) |t| {
        const kind: core.tokens.Kind = switch (t.kind) {
            .plain => continue,
            .keyword => .keyword,
            .string => .string,
            .number => .number,
            .comment => .comment,
            .operator => .operator,
            .param => .parameter,
            .table => .type,
            .column => .property,
            .function => .function,
            .alias => .variable,
        };
        try out.append(arena, .{ .from = t.start, .to = t.end, .kind = kind });
    }
    return .{ .tokens = out.items };
}

// `Source` has `engine()` and `tables()`.
pub fn provider(comptime Source: type) features.Provider {
    const impl = struct {
        var none: u8 = 0;

        fn supports(_: *anyopaque, _: *const editor.Buffer, feature: features.Feature) bool {
            return feature == .completion or feature == .hover;
        }

        fn triggers(_: *anyopaque, _: *const editor.Buffer, feature: features.Feature) []const []const u8 {
            return if (feature == .completion) &.{"."} else &.{};
        }

        fn complete(_: *anyopaque, view: *View, ticket: features.Ticket, pos: u32, trigger: ?[]const u8) void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const text = view.buffer.?.model.text.all();
            const list = items(arena.allocator(), Source.engine(), Source.tables(), text, pos, trigger != null) catch return;
            view.completion.give(ticket, list, false);
        }

        fn hover(_: *anyopaque, view: *View, ticket: features.Ticket, pos: u32) void {
            const m = &view.buffer.?.model;
            const word = m.wordAt(pos) orelse return;
            if (m.inStringOrComment(pos) and !quoted(m.text.all(), word.from())) return;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const text = describe(arena.allocator(), Source.tables(), m.text.slice(word.from(), word.to())) catch return;
            view.tip.giveHover(ticket, text, .{ .from = word.from(), .to = word.to() });
        }
    };
    return .{ .ctx = &impl.none, .supports = impl.supports, .triggers = impl.triggers, .complete = impl.complete, .hover = impl.hover };
}

// Whether a word starts just after an identifier's quote.
fn quoted(text: []const u8, from: u32) bool {
    return from > 0 and (text[from - 1] == '"' or text[from - 1] == '`');
}

fn items(arena: std.mem.Allocator, engine: Db.Engine, tables: []const Db.Table, text: []const u8, pos: u32, member: bool) ![]const features.Item {
    var from: usize = pos;
    while (from > 0 and (std.ascii.isAlphanumeric(text[from - 1]) or text[from - 1] == '_')) from -= 1;
    const in_quotes = quoted(text, @intCast(from));
    const after_dot = member or (from > 0 and text[from - 1] == '.');

    var out: std.ArrayList(features.Item) = .empty;
    for (try Db.complete(arena, tables, text, pos)) |s| try out.append(arena, .{
        .label = s.label,
        .detail = s.detail,
        .kind = if (s.kind == .table) .@"struct" else .field,
        .insert = if (in_quotes) s.label else try Db.quote(arena, engine, s.label),
    });
    if (after_dot or in_quotes) return out.items;
    // In the case they are being typed in, after the names.
    const lower = from < pos and std.ascii.isLower(text[from]);
    for (lexer.keywords.keys()) |k| {
        const word = if (lower) k else try std.ascii.allocUpperString(arena, k);
        try out.append(arena, .{ .label = word, .insert = word, .kind = .keyword, .sort = try arena.print("~{s}", .{k}) });
    }
    return out.items;
}

fn describe(arena: std.mem.Allocator, tables: []const Db.Table, name: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (Db.findTable(tables, name)) |t| {
        try w.print("{s} **{s}**\n", .{ if (t.view) "view" else "table", t.name });
        const lines = try arena.alloc(Line, t.columns.len);
        for (t.columns, lines) |c, *l| l.* = .{ .label = c.name, .column = c };
        try write(w, lines);
        return out.written();
    }
    var lines: std.ArrayList(Line) = .empty;
    for (tables) |t| if (t.column(name)) |c| try lines.append(arena, .{ .label = t.name, .column = c });
    if (lines.items.len == 0) return "";
    try w.print("column **{s}**\n", .{name});
    try write(w, lines.items);
    return out.written();
}

const Line = struct { label: []const u8, column: Db.Column };

fn write(w: *std.Io.Writer, lines: []const Line) !void {
    var widths: [2]usize = .{ 0, 0 };
    for (lines) |l| widths = .{ @max(widths[0], l.label.len), @max(widths[1], l.column.type.len) };
    try w.writeAll("```\n");
    for (lines) |l| {
        try w.print("{s}", .{l.label});
        try w.splatByteAll(' ', widths[0] - l.label.len + 2);
        try w.print("{s}", .{l.column.type});
        try w.splatByteAll(' ', widths[1] - l.column.type.len + 2);
        try w.print("{s}\n", .{if (l.column.pk) "PK" else if (l.column.nullable) "NULL" else "NOT NULL"});
    }
    try w.writeAll("```\n");
}
