// The Markdown of hovers and documentation as HTML. Everything that isn't Markdown is escaped,
// so what a server says can't bring its own elements or scripts.
const std = @import("std");
const escape = @import("html.zig").escape;
const Writer = std.Io.Writer;

pub fn write(w: *Writer, src: []const u8) Writer.Error!void {
    return blocks(w, src, 0);
}

const max_depth = 6;

const Lines = struct {
    src: []const u8,
    at: usize = 0,

    fn peek(self: *const Lines) ?[]const u8 {
        if (self.at >= self.src.len) return null;
        const end = std.mem.findScalarPos(u8, self.src, self.at, '\n') orelse self.src.len;
        return std.mem.trimEnd(u8, self.src[self.at..end], "\r");
    }

    fn skip(self: *Lines) void {
        const end = std.mem.findScalarPos(u8, self.src, self.at, '\n') orelse self.src.len;
        self.at = @min(end + 1, self.src.len);
    }
};

fn blocks(w: *Writer, src: []const u8, depth: u32) Writer.Error!void {
    var lines: Lines = .{ .src = src };
    while (lines.peek()) |line| {
        const text = std.mem.trim(u8, line, " \t");
        if (text.len == 0) {
            lines.skip();
        } else if (fence(text)) |f| {
            lines.skip();
            try code(w, &lines, f, indentOf(line));
        } else if (heading(text)) |h| {
            lines.skip();
            try w.print("<h{d}>", .{h.level});
            try inlines(w, h.text, 0);
            try w.print("</h{d}>", .{h.level});
        } else if (isRule(text)) {
            lines.skip();
            try w.writeAll("<hr>");
        } else if (text[0] == '>' and depth < max_depth) {
            try w.writeAll("<blockquote>");
            while (lines.peek()) |l| {
                const q = std.mem.trimStart(u8, l, " \t");
                if (q.len == 0 or q[0] != '>') break;
                lines.skip();
                // Its lines aren't in one piece, so each is a paragraph's line.
                try inlines(w, std.mem.trim(u8, q[1..], " \t"), 0);
                try w.writeAll("<br>");
            }
            try w.writeAll("</blockquote>");
        } else if (bullet(text) != null and depth < max_depth) {
            try list(w, &lines, depth);
        } else {
            try paragraph(w, &lines);
        }
    }
}

fn indentOf(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " \t").len;
}

const Fence = struct { mark: u8, len: usize, language: []const u8 };

fn fence(text: []const u8) ?Fence {
    const mark = text[0];
    if (mark != '`' and mark != '~') return null;
    var n: usize = 0;
    while (n < text.len and text[n] == mark) n += 1;
    if (n < 3 or (mark == '`' and std.mem.findScalarPos(u8, text, n, '`') != null)) return null;
    const info = std.mem.trim(u8, text[n..], " \t");
    return .{ .mark = mark, .len = n, .language = info[0 .. std.mem.findAny(u8, info, " \t{,") orelse info.len] };
}

fn code(w: *Writer, lines: *Lines, f: Fence, indent: usize) !void {
    try w.writeAll("<pre><code");
    if (f.language.len > 0) {
        try w.writeAll(" data-language=\"");
        try escape(w, f.language);
        try w.writeByte('"');
    }
    try w.writeByte('>');
    var first = true;
    while (lines.peek()) |line| {
        lines.skip();
        const text = std.mem.trim(u8, line, " \t");
        if (text.len >= f.len and std.mem.trim(u8, text, &.{f.mark}).len == 0) break;
        if (!first) try w.writeByte('\n');
        first = false;
        try escape(w, line[@min(indent, indentOf(line))..]);
    }
    try w.writeAll("</code></pre>");
}

const Heading = struct { level: usize, text: []const u8 };

fn heading(text: []const u8) ?Heading {
    var n: usize = 0;
    while (n < text.len and text[n] == '#') n += 1;
    if (n == 0 or n > 6 or (n < text.len and text[n] != ' ')) return null;
    return .{ .level = n, .text = std.mem.trim(u8, text[n..], " #") };
}

fn isRule(text: []const u8) bool {
    if (std.mem.findScalar(u8, "-*_", text[0]) == null) return false;
    var n: usize = 0;
    for (text) |c| {
        if (c == text[0]) n += 1 else if (c != ' ') return false;
    }
    return n >= 3;
}

const Bullet = struct { ordered: bool, len: usize };

fn bullet(text: []const u8) ?Bullet {
    var n: usize = 0;
    while (n < text.len and n < 9 and std.ascii.isDigit(text[n])) n += 1;
    const ordered = n > 0;
    if (n >= text.len) return null;
    if (std.mem.findScalar(u8, if (ordered) ".)" else "-*+", text[n]) == null) return null;
    if (n + 1 < text.len and text[n + 1] != ' ' and text[n + 1] != '\t') return null;
    return .{ .ordered = ordered, .len = @min(n + 2, text.len) };
}

fn list(w: *Writer, lines: *Lines, depth: u32) Writer.Error!void {
    const first = lines.peek().?;
    const base = indentOf(first);
    const ordered = bullet(first[base..]).?.ordered;
    try w.writeAll(if (ordered) "<ol>" else "<ul>");
    while (lines.peek()) |line| {
        const at = indentOf(line);
        const b = (if (at < line.len) bullet(line[at..]) else null) orelse break;
        if (at < base or b.ordered != ordered) break;
        lines.skip();
        try w.writeAll("<li>");
        try inlines(w, line[at + b.len ..], 0);
        while (lines.peek()) |next| {
            const n = indentOf(next);
            if (n == next.len) {
                // A list goes on after an empty line if what follows is still part of it.
                var ahead = lines.*;
                ahead.skip();
                const after = ahead.peek() orelse break;
                if (indentOf(after) == after.len or indentOf(after) <= at) break;
                lines.skip();
                continue;
            }
            if (n <= at) break;
            if (bullet(next[n..]) != null and depth + 1 < max_depth) {
                try list(w, lines, depth + 1);
            } else if (fence(next[n..])) |f| {
                lines.skip();
                try code(w, lines, f, n);
            } else {
                lines.skip();
                try w.writeByte(' ');
                try inlines(w, next[n..], 0);
            }
        }
        try w.writeAll("</li>");
        // An empty line between items.
        var ahead = lines.*;
        while (ahead.peek()) |l| {
            if (indentOf(l) < l.len) {
                if (indentOf(l) == base and bullet(l[base..]) != null) lines.* = ahead;
                break;
            }
            ahead.skip();
        }
    }
    try w.writeAll(if (ordered) "</ol>" else "</ul>");
}

fn paragraph(w: *Writer, lines: *Lines) !void {
    try w.writeAll("<p>");
    const from = lines.at;
    lines.skip();
    while (lines.peek()) |line| {
        const text = std.mem.trim(u8, line, " \t");
        if (text.len == 0 or fence(text) != null or heading(text) != null or isRule(text) or text[0] == '>' or bullet(text) != null) break;
        lines.skip();
    }
    try inlines(w, std.mem.trim(u8, lines.src[from..lines.at], " \t\r\n"), 0);
    try w.writeAll("</p>");
}

fn inlines(w: *Writer, src: []const u8, depth: u32) Writer.Error!void {
    var i: usize = 0;
    var plain: usize = 0;
    while (i < src.len) {
        const taken = try inlineAt(w, src, i, plain, depth);
        if (taken == 0) {
            i += 1;
            continue;
        }
        i += taken;
        plain = i;
    }
    try escape(w, src[plain..]);
}

// Writes what starts at `i`, after the text from `plain`, and says how long it was.
fn inlineAt(w: *Writer, src: []const u8, i: usize, plain: usize, depth: u32) Writer.Error!usize {
    const rest = src[i..];
    switch (rest[0]) {
        '\\' => {
            if (rest.len < 2) return 0;
            if (rest[1] == '\n') {
                try escape(w, src[plain..i]);
                try w.writeAll("<br>");
                return 2;
            }
            if (!std.ascii.isPrint(rest[1]) or std.ascii.isAlphanumeric(rest[1]) or rest[1] == ' ') return 0;
            try escape(w, src[plain..i]);
            try escape(w, rest[1..2]);
            return 2;
        },
        '\n' => {
            const before = src[plain..i];
            const trimmed = std.mem.trimEnd(u8, before, " \r");
            try escape(w, trimmed);
            try w.writeAll(if (std.mem.endsWith(u8, before, "  ") or std.mem.endsWith(u8, before, "  \r")) "<br>" else "\n");
            return 1;
        },
        '`' => {
            var n: usize = 0;
            while (n < rest.len and rest[n] == '`') n += 1;
            var at = n;
            const end = while (std.mem.findPos(u8, rest, at, rest[0..n])) |e| {
                // As long a run, not part of a longer one.
                var run = e;
                while (run < rest.len and rest[run] == '`') run += 1;
                if (run - e == n) break e;
                at = run;
            } else {
                try escape(w, src[plain .. i + n]);
                return n;
            };
            try escape(w, src[plain..i]);
            try w.writeAll("<code>");
            const inner = rest[n..end];
            const padded = inner.len > 2 and inner[0] == ' ' and inner[inner.len - 1] == ' ';
            try escape(w, if (padded) inner[1 .. inner.len - 1] else inner);
            try w.writeAll("</code>");
            return end + n;
        },
        '*', '_', '~' => {
            if (depth >= max_depth) return 0;
            const c = rest[0];
            var n: usize = 1;
            while (n < rest.len and n < 3 and rest[n] == c) n += 1;
            if (c == '~' and n != 2) return 0;
            if (n >= rest.len or std.ascii.isWhitespace(rest[n])) return 0;
            // Underscores inside words are just that.
            if (c == '_' and i > 0 and std.ascii.isAlphanumeric(src[i - 1])) return 0;
            var at = n;
            const end = while (std.mem.findPos(u8, rest, at, rest[0..n])) |e| : (at = e + 1) {
                if (std.ascii.isWhitespace(rest[e - 1]) or rest[e - 1] == '\\') continue;
                if (n < 3 and e + n < rest.len and rest[e + n] == c) continue;
                if (c == '_' and e + n < rest.len and std.ascii.isAlphanumeric(rest[e + n])) continue;
                break e;
            } else return 0;
            try escape(w, src[plain..i]);
            try w.writeAll(if (c == '~') "<s>" else switch (n) {
                1 => "<em>",
                2 => "<strong>",
                else => "<strong><em>",
            });
            try inlines(w, rest[n..end], depth + 1);
            try w.writeAll(if (c == '~') "</s>" else switch (n) {
                1 => "</em>",
                2 => "</strong>",
                else => "</em></strong>",
            });
            return end + n;
        },
        '!' => {
            // Pictures would be fetched from anywhere, so they're links.
            if (rest.len < 2 or rest[1] != '[' or depth >= max_depth) return 0;
            const l = link(rest[1..]) orelse return 0;
            try escape(w, src[plain..i]);
            try writeLink(w, l, depth);
            return l.len + 1;
        },
        '[' => {
            if (depth >= max_depth) return 0;
            const l = link(rest) orelse return 0;
            try escape(w, src[plain..i]);
            try writeLink(w, l, depth);
            return l.len;
        },
        '<' => {
            const end = std.mem.findAny(u8, rest, "> \n") orelse return 0;
            if (rest[end] != '>') return 0;
            const url = rest[1..end];
            if (std.mem.find(u8, url, "://") == null or !isSafe(url)) return 0;
            try escape(w, src[plain..i]);
            try writeUrl(w, url);
            return end + 1;
        },
        'h' => {
            if (i > 0 and std.ascii.isAlphanumeric(src[i - 1])) return 0;
            if (!std.mem.startsWith(u8, rest, "https://") and !std.mem.startsWith(u8, rest, "http://")) return 0;
            const end = std.mem.findAny(u8, rest, " \t\r\n<>\"'`)]") orelse rest.len;
            const url = std.mem.trimEnd(u8, rest[0..end], ".,;:!?*_");
            if (url.len <= "https://".len) return 0;
            try escape(w, src[plain..i]);
            try writeUrl(w, url);
            return url.len;
        },
        '&' => {
            const end = std.mem.findScalar(u8, rest[0..@min(rest.len, 12)], ';') orelse return 0;
            if (end < 2) return 0;
            for (rest[1..end], 1..) |c, k| if (!std.ascii.isAlphanumeric(c) and !(c == '#' and k == 1)) return 0;
            try escape(w, src[plain..i]);
            try w.writeAll(rest[0 .. end + 1]);
            return end + 1;
        },
        else => return 0,
    }
}

const Link = struct { text: []const u8, url: []const u8, len: usize };

fn link(rest: []const u8) ?Link {
    var depth: usize = 0;
    var i: usize = 0;
    const close = while (i < rest.len) : (i += 1) switch (rest[i]) {
        '\\' => i += 1,
        '[' => depth += 1,
        ']' => {
            depth -= 1;
            if (depth == 0) break i;
        },
        else => {},
    } else return null;
    if (close + 1 >= rest.len or rest[close + 1] != '(') return null;
    depth = 0;
    i = close + 1;
    const end = while (i < rest.len) : (i += 1) switch (rest[i]) {
        '\\' => i += 1,
        '(' => depth += 1,
        ')' => {
            depth -= 1;
            if (depth == 0) break i;
        },
        '\n' => return null,
        else => {},
    } else return null;
    var url = std.mem.trim(u8, rest[close + 2 .. end], " ");
    // A title after it.
    if (std.mem.findScalar(u8, url, ' ')) |s| url = url[0..s];
    url = std.mem.trim(u8, url, "<>");
    return .{ .text = rest[1..close], .url = url, .len = end + 1 };
}

fn writeLink(w: *Writer, l: Link, depth: u32) !void {
    const safe = isSafe(l.url);
    if (safe) {
        try w.writeAll("<a href=\"");
        try escape(w, l.url);
        try w.writeAll("\">");
    }
    try inlines(w, l.text, depth + 1);
    if (safe) try w.writeAll("</a>");
}

fn writeUrl(w: *Writer, url: []const u8) !void {
    try w.writeAll("<a href=\"");
    try escape(w, url);
    try w.writeAll("\">");
    try escape(w, url);
    try w.writeAll("</a>");
}

// No scheme, or one that only goes somewhere.
fn isSafe(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |c| if (c <= ' ') return false;
    const colon = std.mem.findScalar(u8, url, ':') orelse return true;
    if (std.mem.findAny(u8, url[0..colon], "/?#")) |_| return true;
    for ([_][]const u8{ "http", "https", "file", "mailto" }) |s| if (std.ascii.eqlIgnoreCase(url[0..colon], s)) return true;
    return false;
}

fn expectHtml(want: []const u8, src: []const u8) !void {
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try write(&aw.writer, src);
    try std.testing.expectEqualStrings(want, aw.written());
}

test "markdown > blocks" {
    try expectHtml("<pre><code data-language=\"zig\">fn a() void\n  &lt;b&gt;</code></pre><p>Text\nmore</p>", "```zig\nfn a() void\n  <b>\n```\nText\nmore\n");
    try expectHtml("<h2>Title</h2><hr><p>x</p>", "## Title ##\n\n---\nx");
    try expectHtml("<ul><li>a<ul><li>b</li></ul></li><li>c d</li></ul><p>e</p>", "- a\n  - b\n- c\n  d\n\ne");
    try expectHtml("<ol><li>a</li><li>b</li></ol>", "1. a\n\n2. b");
    try expectHtml("<ul><li></li></ul><blockquote>a<br></blockquote>", "-\n> a");
    try expectHtml("<pre><code>open</code></pre>", "~~~\nopen");
}

test "markdown > inlines" {
    try expectHtml("<p>a <strong>b <em>c</em></strong> snake_case_name <s>d</s></p>", "a **b *c*** snake_case_name ~~d~~");
    try expectHtml("<p><code>a*b*</code> <code>`</code> 2 * 3 * 4</p>", "`a*b*` `` ` `` 2 * 3 * 4");
    try expectHtml("<p>a<br>b *c*</p>", "a  \nb \\*c\\*");
    try expectHtml("<p><a href=\"file:///a.zig#L1\">a <code>b</code></a> <a href=\"https://x.y/z\">https://x.y/z</a>.</p>", "[a `b`](file:///a.zig#L1 \"t\") https://x.y/z.");
    try expectHtml("<p>&lt; &amp; &nbsp;</p>", "&lt; & &nbsp;");
}

test "markdown > nothing gets through" {
    try expectHtml("<p>&lt;img src=x onerror=alert(1)&gt;</p>", "<img src=x onerror=alert(1)>");
    try expectHtml("<p>a b <a href=\"x&quot;onclick=&quot;y\">c</a></p>", "[a](javascript:alert(1)) ![b](data:x) [c](x\"onclick=\"y)");
    try expectHtml("<p>[a](java\nscript:x)</p>", "[a](java\nscript:x)");
}

test "markdown > anything ends" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    const pieces = [_][]const u8{ "`", "```\n", "*", "**", "_", "[", "](", ")", "\n", "- ", "  ", "1. ", "> ", "#", "\\", "<", "&", ";", "a", "http://", "~~", "é", "!" };
    for (0..3000) |_| {
        var buf: [256]u8 = undefined;
        var src: Writer = .fixed(&buf);
        for (0..r.uintAtMost(usize, 24)) |_| src.writeAll(pieces[r.uintLessThan(usize, pieces.len)]) catch break;
        var aw: Writer.Allocating = .init(std.testing.allocator);
        defer aw.deinit();
        try write(&aw.writer, src.buffered());
        try std.testing.expect(std.mem.find(u8, aw.written(), "<a href=\"javascript") == null);
    }
}
