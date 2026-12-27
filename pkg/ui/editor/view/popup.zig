// What the lists and tips over the text have in common.
const std = @import("std");
const dom = @import("dom.zig");
const html = @import("html.zig");
const Element = dom.Element;
const gpa = dom.gpa;

pub const Side = enum { above, below };

// Puts `el` next to `at`, on the side with room for it, and inside the window.
pub fn place(el: Element, at: dom.Rect, wanted: Side) void {
    el.px("left", 0);
    el.px("top", 0);
    // Not always the window's corner, as when something around it is transformed.
    const r = el.rect();
    const width = dom.window().number("innerWidth");
    const height = dom.window().number("innerHeight");
    const gap = 2;
    const above = at.top - gap - r.height;
    const below = at.bottom() + gap;
    const fits_above = above >= 0;
    const fits_below = below + r.height <= height;
    const side: Side = switch (wanted) {
        .above => if (fits_above or !fits_below) .above else .below,
        .below => if (fits_below or !fits_above) .below else .above,
    };
    const left = std.math.clamp(at.left, 4, @max(width - r.width - 4, 4));
    el.px("left", left - r.left);
    el.px("top", (if (side == .above) @max(above, 0) else below) - r.top);
}

// Text with the letters that were typed marked.
pub fn highlighted(w: *std.Io.Writer, text: []const u8, positions: []const u16) !void {
    var at: usize = 0;
    for (positions) |p| {
        if (p < at or p >= text.len) continue;
        try html.escape(w, text[at..p]);
        const end = @min(p + (std.unicode.utf8ByteSequenceLength(text[p]) catch 1), text.len);
        try w.writeAll("<b>");
        try html.escape(w, text[p..end]);
        try w.writeAll("</b>");
        at = end;
    }
    try html.escape(w, text[at..]);
}

pub fn mark(list: Element, index: usize, on: bool) void {
    const items = list.object().get(dom.js.Object, "children") catch return;
    defer items.deinit();
    const el: Element = .{ .h = items.value.at(index) };
    defer el.deinit();
    if (el.h == .undefined) return;
    el.attr("aria-selected", if (on) "true" else "false");
    if (on) el.call("scrollIntoView", .{.{ .block = "nearest" }});
}

// The option an event is on.
pub fn indexOf(e: dom.Event) ?usize {
    const target = e.target() orelse return null;
    defer target.deinit();
    const text = target.closestAttr(gpa, "data-index") orelse return null;
    defer gpa.free(text);
    return std.fmt.parseInt(usize, text, 10) catch null;
}
