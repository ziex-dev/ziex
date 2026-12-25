// Code blocks as HTML: the framework's highlighter, with SQL inside strings highlighted by
// tree-sitter and `zx.…` names linked to their source. Server only.

pub fn tokens(gpa: std.mem.Allocator, source: []const u8) ![]Token {
    return sql_strings.tokens(gpa, source, sqlTokens);
}

pub fn html(gpa: std.mem.Allocator, source: []const u8) ![]u8 {
    const list = try tokens(gpa, source);
    defer gpa.free(list);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    var end: usize = 0;
    var link_end: ?usize = null;
    for (list) |token| {
        try zx.util.html.escapeText(w, source[end..token.start]);
        if (link_end == null) if (nameAt(source, token.start)) |name| {
            try w.print("<a class='code-link' href='{s}' target='_blank' rel='noopener noreferrer'>", .{name.href});
            link_end = token.start + name.len;
        };
        try w.print("<span class='hl-{t}'>", .{token.kind});
        try zx.util.html.escapeText(w, source[token.start..token.end]);
        try w.writeAll("</span>");
        end = token.end;
        if (link_end) |at| if (end >= at) {
            try w.writeAll("</a>");
            link_end = null;
        };
    }
    try zx.util.html.escapeText(w, source[end..]);
    if (link_end != null) try w.writeAll("</a>");
    return out.toOwnedSlice();
}

// The longest known name at `start`, e.g. `zx.http.Client` in `zx.http.Client.init`.
fn nameAt(source: []const u8, start: usize) ?struct { href: []const u8, len: usize } {
    if (!std.mem.startsWith(u8, source[start..], "zx.")) return null;
    if (start > 0 and source[start - 1] == '.') return null;
    var len: usize = 2;
    while (start + len < source.len) : (len += 1) switch (source[start + len]) {
        '.', '_', 'a'...'z', 'A'...'Z', '0'...'9' => {},
        else => break,
    };
    var name = source[start..][0..len];
    while (std.mem.findScalarLast(u8, name, '.')) |dot| : (name = name[0..dot]) {
        if (symbols.href(name)) |href| return .{ .href = href, .len = name.len };
    }
    return null;
}

fn sqlTokens(arena: std.mem.Allocator, text: []const u8) anyerror![]const Token {
    const parsed = try sql.tokens(arena, text);
    var out: std.ArrayList(Token) = .empty;
    for (parsed) |token| {
        var end: usize = token.end;
        const kind: lang.Highlight.Kind = switch (token.kind) {
            // SQLite words that the grammar doesn't know, e.g. `OR REPLACE`.
            .plain => if (isWord(text[token.start..token.end])) .keyword else continue,
            .keyword => .keyword,
            .string => .string,
            .number => .number,
            .comment => .comment,
            .operator => .operator,
            // `?1`: the grammar leaves the number out.
            .param => param: {
                while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
                break :param .constant;
            },
            .table => .type,
            .column, .alias => .variable,
            .function => .function,
        };
        if (out.items.len > 0 and token.start < out.items[out.items.len - 1].end) continue;
        try out.append(arena, .{ .start = token.start, .end = end, .kind = kind });
    }
    return out.items;
}

fn isWord(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isUpper(c)) return false;
    return text.len > 1;
}

pub const Token = lang.Highlight.Token;

const lang = @import("lang");
const sql = @import("../examples/DbStudio/sql.zig");
const sql_strings = @import("sql_strings.zig");
const symbols = @import("symbols.zig");
const zx = @import("zx");
const std = @import("std");
