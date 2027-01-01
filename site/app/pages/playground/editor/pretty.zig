// Response bodies laid out for reading.
const std = @import("std");

pub const Language = enum { json, html, css, text };

pub fn languageOf(content_type: []const u8, text: []const u8) Language {
    const has = struct {
        fn f(haystack: []const u8, needle: []const u8) bool {
            return std.ascii.findIgnoreCase(haystack, needle) != null;
        }
    }.f;
    if (has(content_type, "json")) return .json;
    if (has(content_type, "css")) return .css;
    if (has(content_type, "html") or has(content_type, "xml")) return .html;
    const start = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    return if (content_type.len == 0 and start.len > 0 and start[0] == '<') .html else .text;
}

pub fn format(arena: std.mem.Allocator, language: Language, text: []const u8) ![]const u8 {
    return switch (language) {
        .json => json(arena, text) catch text,
        .html => html(arena, text),
        .css, .text => text,
    };
}

fn json(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    // Numbers stay as they were written.
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .parse_numbers = false });
    return std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_2 });
}

const void_tags = std.StaticStringMap(void).initComptime(.{ .{"area"}, .{"base"}, .{"br"}, .{"col"}, .{"embed"}, .{"hr"}, .{"img"}, .{"input"}, .{"link"}, .{"meta"}, .{"source"}, .{"track"}, .{"wbr"} });
// Kept whole, as written.
const verbatim = [_][]const u8{ "script", "style", "pre", "textarea" };

const Piece = struct {
    kind: enum { open, close, leaf, text },
    text: []const u8,
    name: []const u8 = "",
};

// One tag per line, indented by nesting; `<b>text</b>` stays on one line.
fn html(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    var pieces: std.ArrayList(Piece) = .empty;
    var at: usize = 0;
    while (at < src.len) {
        const p = piece(src, at);
        at += p.text.len;
        const trimmed = std.mem.trim(u8, p.text, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;
        try pieces.append(arena, .{ .kind = p.kind, .text = trimmed, .name = p.name });
    }
    var out: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var i: usize = 0;
    const list = pieces.items;
    while (i < list.len) : (i += 1) {
        const p = list[i];
        if (p.kind == .close) depth -|= 1;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendNTimes(arena, ' ', depth * 2);
        try out.appendSlice(arena, p.text);
        if (p.kind != .open) continue;
        if (i + 1 < list.len and closes(list[i + 1], p)) {
            try out.appendSlice(arena, list[i + 1].text);
            i += 1;
        } else if (i + 2 < list.len and list[i + 1].kind == .text and closes(list[i + 2], p)) {
            try out.appendSlice(arena, list[i + 1].text);
            try out.appendSlice(arena, list[i + 2].text);
            i += 2;
        } else depth += 1;
    }
    return out.items;
}

fn closes(p: Piece, open: Piece) bool {
    return p.kind == .close and std.ascii.eqlIgnoreCase(p.name, open.name);
}

fn piece(src: []const u8, at: usize) Piece {
    const rest = src[at..];
    const next = if (rest.len > 1) rest[1] else 0;
    if (rest[0] != '<' or !(std.ascii.isAlphabetic(next) or next == '/' or next == '!' or next == '?')) {
        return .{ .kind = .text, .text = rest[0 .. std.mem.findScalarPos(u8, rest, 1, '<') orelse rest.len] };
    }
    if (std.mem.startsWith(u8, rest, "<!--")) {
        const end = std.mem.findPos(u8, rest, 4, "-->") orelse return .{ .kind = .leaf, .text = rest };
        return .{ .kind = .leaf, .text = rest[0 .. end + 3] };
    }
    const end = tagEnd(rest);
    const tag = rest[0..end];
    if (next == '!') return .{ .kind = .leaf, .text = tag };
    const name = nameOf(tag[2 - @as(usize, @intFromBool(std.ascii.isAlphabetic(next))) ..]);
    // `<?start …>…<?end>` ranges nest like elements.
    if (next == '?') return .{ .kind = if (std.mem.eql(u8, name, "start")) .open else if (std.mem.eql(u8, name, "end")) .close else .leaf, .text = tag, .name = "start" };
    if (next == '/') return .{ .kind = .close, .text = tag, .name = name };
    for (verbatim) |v| if (std.ascii.eqlIgnoreCase(v, name)) {
        var from = end;
        while (std.mem.findPos(u8, rest, from, "</")) |close| {
            if (std.ascii.eqlIgnoreCase(nameOf(rest[close + 2 ..]), name)) return .{ .kind = .leaf, .text = rest[0 .. close + tagEnd(rest[close..])] };
            from = close + 2;
        }
        return .{ .kind = .leaf, .text = rest };
    };
    var buf: [8]u8 = undefined;
    const is_void = name.len <= buf.len and blk: {
        _ = std.ascii.lowerString(buf[0..name.len], name);
        break :blk void_tags.has(buf[0..name.len]);
    };
    return .{ .kind = if (is_void or std.mem.endsWith(u8, tag, "/>")) .leaf else .open, .text = tag, .name = name };
}

// Past the `>` that isn't in a quoted value.
fn tagEnd(tag: []const u8) usize {
    var quote: u8 = 0;
    for (tag, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') return i + 1;
    }
    return tag.len;
}

fn nameOf(text: []const u8) []const u8 {
    var n: usize = 0;
    while (n < text.len and (std.ascii.isAlphanumeric(text[n]) or text[n] == '-' or text[n] == ':')) n += 1;
    return text[0..n];
}

test "pretty > html" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try format(arena.allocator(), .html, "<!doctype html><html><body class=\"a>b\"><p>x < y</p><br><script>if (a</b/) {}\n</script><ul><li><b>1</b></li></ul><?start $1><i></i><?end></body></html>");
    try std.testing.expectEqualStrings(
        \\<!doctype html>
        \\<html>
        \\  <body class="a>b">
        \\    <p>
        \\      x
        \\      < y
        \\    </p>
        \\    <br>
        \\    <script>if (a</b/) {}
        \\</script>
        \\    <ul>
        \\      <li>
        \\        <b>1</b>
        \\      </li>
        \\    </ul>
        \\    <?start $1>
        \\      <i></i>
        \\    <?end>
        \\  </body>
        \\</html>
    , got);
    for ([_][]const u8{ "", "<", "</", "<a", "<!--", "<?", "<script>", "a<b", "</p></p><p>" }) |s| _ = try format(arena.allocator(), .html, s);
}

test "pretty > json" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{\n  \"b\": 1.0,\n  \"a\": [\n    12345678901234567890\n  ]\n}", try format(a, .json, "{\"b\":1.0,\"a\":[12345678901234567890]}"));
    try std.testing.expectEqualStrings("{oops", try format(a, .json, "{oops"));
}
