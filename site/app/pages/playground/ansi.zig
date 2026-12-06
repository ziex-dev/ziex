//! Terminal text with ANSI colors (SGR) as spans for the Terminal panel. Lines with no
//! colors of their own are colored like a terminal shows compiler output: errors red,
//! warnings yellow, notes dim.
const std = @import("std");

pub const Span = struct { text: []const u8, class: []const u8 };

const Style = struct {
    fg: ?u8 = null,
    bold: bool = false,
    dim: bool = false,

    fn apply(s: *Style, code: u8) void {
        switch (code) {
            0 => s.* = .{},
            1 => s.bold = true,
            2 => s.dim = true,
            22 => {
                s.bold = false;
                s.dim = false;
            },
            30...37, 90...97 => s.fg = code,
            39 => s.fg = null,
            else => {},
        }
    }
};

pub fn spans(a: std.mem.Allocator, text: []const u8) []const Span {
    var out: std.ArrayList(Span) = .empty;
    var style: Style = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(a, .{ .text = "\n", .class = "" }) catch break;
        first = false;
        const fallback = lineClass(line);
        var i: usize = 0;
        var start: usize = 0;
        while (i < line.len) {
            if (line[i] != 0x1b or i + 1 >= line.len or line[i + 1] != '[') {
                i += 1;
                continue;
            }
            emit(a, &out, line[start..i], style, fallback);
            // `ESC [ params final`; only `m` (colors) matters, the rest (e.g. `K`) is dropped.
            var j = i + 2;
            while (j < line.len and (std.ascii.isDigit(line[j]) or line[j] == ';')) j += 1;
            if (j < line.len and line[j] == 'm') {
                var params = std.mem.splitScalar(u8, line[i + 2 .. j], ';');
                while (params.next()) |p| style.apply(std.fmt.parseInt(u8, p, 10) catch 0);
            }
            i = @min(j + 1, line.len);
            start = i;
        }
        emit(a, &out, line[start..], style, fallback);
    }
    return out.items;
}

fn emit(a: std.mem.Allocator, out: *std.ArrayList(Span), text: []const u8, style: Style, fallback: []const u8) void {
    if (text.len == 0) return;
    const plain = style.fg == null and !style.bold and !style.dim;
    const class = if (plain) fallback else a.print("{s}{s}{s}", .{
        if (style.fg) |fg| (a.print("ansi-{d} ", .{fg}) catch "") else "",
        if (style.bold) "ansi-bold " else "",
        if (style.dim) "ansi-dim" else "",
    }) catch "";
    out.append(a, .{ .text = text, .class = class }) catch {};
}

fn lineClass(line: []const u8) []const u8 {
    if (std.mem.find(u8, line, "error:") != null or std.mem.startsWith(u8, line, "error")) return "ansi-31";
    if (std.mem.find(u8, line, "warning:") != null) return "ansi-33";
    if (std.mem.find(u8, line, "note:") != null or std.mem.startsWith(u8, line, "referenced by")) return "ansi-dim";
    return "";
}
