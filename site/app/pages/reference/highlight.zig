// Code blocks as HTML: the framework's highlighter, with SQL inside strings highlighted by
// tree-sitter (at build time), as `.mdzx` files are, and `zx.…` names linked to their source. Server only.

pub fn tokens(gpa: std.mem.Allocator, source: []const u8) ![]Token {
    if (docs_mdzx.tokens.get(source)) |list| return gpa.dupe(Token, list);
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

// Text that build/docs_sql.zig didn't see stays a plain string.
fn sqlTokens(arena: std.mem.Allocator, text: []const u8) anyerror![]const Token {
    return docs_sql.tokens.get(text) orelse arena.dupe(Token, &.{.{ .start = 0, .end = text.len, .kind = .string }});
}

pub const Token = lang.Highlight.Token;

const lang = @import("lang");
const docs_mdzx = @import("docs_mdzx");
const docs_sql = @import("docs_sql");
const sql_strings = @import("sql_strings.zig");
const symbols = @import("symbols.zig");
const zx = @import("zx");
const std = @import("std");
