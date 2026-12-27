// The HTML of one row: a span with one text for each piece that looks different, and nothing else,
// so places in the page and in the text are easy to go between.
const std = @import("std");
const core = @import("core");
const html = @import("html.zig");
const Token = core.tokens.Token;
const Layer = core.tokens.Layer;
const Writer = std.Io.Writer;

// A class put on a piece of text, like a problem's underline. They may overlap.
pub const Mark = struct { from: u32, to: u32, class: []const u8 };

pub const Row = struct {
    text: *const core.Text,
    from: u32,
    to: u32,
    syntax: *const Layer,
    // Said by the language server, which knows better where both do.
    semantic: *const Layer,
    marks: []const Mark = &.{},
};

// The rest of a very long row isn't highlighted.
const max_highlighted = 10_000;

// `starts` is given where each span's text starts.
pub fn write(w: *Writer, r: Row, gpa: std.mem.Allocator, starts: *std.ArrayList(u32)) !void {
    if (r.from == r.to) return w.writeAll("<br>");
    const end = @min(r.to, r.text.boundary(r.from +| max_highlighted));
    const syntax = r.syntax.in(r.from, end);
    const semantic = r.semantic.in(r.from, end);
    var s: usize = 0;
    var m: usize = 0;
    var pos = r.from;
    while (pos < end) {
        while (s < syntax.len and syntax[s].to <= pos) s += 1;
        while (m < semantic.len and semantic[m].to <= pos) m += 1;
        try starts.append(gpa, pos);
        var next = end;
        const below = active(syntax[s..], pos, &next);
        const above = active(semantic[m..], pos, &next);
        try w.writeAll("<span");
        var classes: Classes = .{ .w = w };
        // A plain variable says less than what the grammar made of it.
        const token: ?Token = if (above) |a| (if (a.kind == .variable and below != null) .{ .from = a.from, .to = a.to, .kind = below.?.kind, .modifiers = a.modifiers } else a) else below;
        if (token) |k| {
            if (k.kind != .none) {
                try classes.add("tok-");
                try w.writeAll(@tagName(k.kind));
            }
            if (k.modifiers.deprecated) try classes.add("tok-deprecated");
            if (k.modifiers.readonly) try classes.add("tok-readonly");
        }
        for (r.marks) |mark| {
            if (mark.from > pos) {
                next = @min(next, mark.from);
            } else if (mark.to > pos) {
                next = @min(next, mark.to);
                try classes.add(mark.class);
            }
        }
        try classes.end();
        try w.writeByte('>');
        try html.escape(w, r.text.slice(pos, next));
        try w.writeAll("</span>");
        pos = next;
    }
    if (end < r.to) {
        try starts.append(gpa, end);
        try w.writeAll("<span>");
        try html.escape(w, r.text.slice(end, r.to));
        try w.writeAll("</span>");
    }
}

fn active(tokens: []const Token, pos: u32, next: *u32) ?Token {
    if (tokens.len == 0) return null;
    const k = tokens[0];
    if (k.from > pos) {
        next.* = @min(next.*, k.from);
        return null;
    }
    next.* = @min(next.*, k.to);
    return k;
}

const Classes = struct {
    w: *Writer,
    any: bool = false,

    fn add(self: *Classes, class: []const u8) !void {
        try self.w.writeAll(if (self.any) " " else " class=\"");
        self.any = true;
        try self.w.writeAll(class);
    }

    fn end(self: *Classes) !void {
        if (self.any) try self.w.writeByte('"');
    }
};

fn expectRow(want: []const u8, src: []const u8, syntax: []const Token, semantic: []const Token, marks: []const Mark) !void {
    const t = std.testing;
    var text: core.Text = try .init(t.allocator, src);
    defer text.deinit();
    var layers: [2]Layer = .{ .{}, .{} };
    defer for (&layers) |*l| l.deinit(t.allocator);
    try layers[0].set(t.allocator, syntax);
    try layers[1].set(t.allocator, semantic);
    var aw: Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    var starts: std.ArrayList(u32) = .empty;
    defer starts.deinit(t.allocator);
    try write(&aw.writer, .{ .text = &text, .from = 0, .to = text.lineEnd(0), .syntax = &layers[0], .semantic = &layers[1], .marks = marks }, t.allocator, &starts);
    try t.expectEqualStrings(want, aw.written());
    try t.expectEqual(std.mem.count(u8, want, "<span"), starts.items.len);
}

test "rows > tokens and marks split the text" {
    try expectRow("<br>", "\nx", &.{}, &.{}, &.{});
    try expectRow("<span>a&lt;b</span>", "a<b", &.{}, &.{}, &.{});
    try expectRow(
        "<span class=\"tok-keyword\">fn</span><span> </span><span class=\"tok-function\">a</span><span class=\"tok-function bad\">b</span><span class=\"bad\">(</span><span>)</span>",
        "fn ab()\n",
        &.{ .{ .from = 0, .to = 2, .kind = .keyword }, .{ .from = 3, .to = 5, .kind = .type } },
        &.{.{ .from = 3, .to = 5, .kind = .function }},
        &.{.{ .from = 4, .to = 6, .class = "bad" }},
    );
    // Tokens over several lines, and a variable the grammar knows more of.
    try expectRow(
        "<span class=\"tok-comment\">a</span><span class=\"tok-property tok-deprecated\">b</span>",
        "ab\nc",
        &.{ .{ .from = 0, .to = 1, .kind = .comment }, .{ .from = 1, .to = 4, .kind = .property } },
        &.{.{ .from = 1, .to = 2, .kind = .variable, .modifiers = .{ .deprecated = true } }},
        &.{},
    );
}
