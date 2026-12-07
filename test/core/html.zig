const std = @import("std");
const html = @import("zx").util.html;
const zx = @import("zx");

const testing = std.testing;

fn escape(comptime f: anytype, input: []const u8) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try f(&aw.writer, input);
    return testing.allocator.dupe(u8, aw.written());
}

// ----- escapeAttr -----

test "attr > plain text unchanged" {
    const r = try escape(html.escapeAttr, "hello world");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("hello world", r);
}

test "attr > ampersand" {
    const r = try escape(html.escapeAttr, "a&b");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("a&amp;b", r);
}

test "attr > less than" {
    const r = try escape(html.escapeAttr, "<div>");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("&lt;div&gt;", r);
}

test "attr > double quote" {
    const r = try escape(html.escapeAttr, "say \"hi\"");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("say &quot;hi&quot;", r);
}

test "attr > single quote" {
    const r = try escape(html.escapeAttr, "it's");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("it&#x27;s", r);
}

test "attr > all special chars" {
    const r = try escape(html.escapeAttr, "&<>\"'");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("&amp;&lt;&gt;&quot;&#x27;", r);
}

test "attr > empty string" {
    const r = try escape(html.escapeAttr, "");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("", r);
}

// ----- escapeText -----

test "text > plain text unchanged" {
    const r = try escape(html.escapeText, "hello world");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("hello world", r);
}

test "text > ampersand" {
    const r = try escape(html.escapeText, "a&b&c");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("a&amp;b&amp;c", r);
}

test "text > angle brackets" {
    const r = try escape(html.escapeText, "<script>alert(1)</script>");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("&lt;script&gt;alert(1)&lt;/script&gt;", r);
}

test "text > quotes not escaped" {
    const r = try escape(html.escapeText, "say \"hi\" it's");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("say \"hi\" it's", r);
}

test "text > empty string" {
    const r = try escape(html.escapeText, "");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("", r);
}

// Every special at every offset across vector-sized chunks.
test "escape > long inputs match a byte-by-byte escape" {
    const specials = "&<>\"'";
    var buf: [100]u8 = undefined;
    for (0..buf.len) |at| for (specials) |c| {
        @memset(&buf, 'a');
        buf[at] = c;
        buf[buf.len - 1 - at / 2] = '&';
        inline for (.{ true, false }) |attr| {
            var expected: std.Io.Writer.Allocating = .init(testing.allocator);
            defer expected.deinit();
            for (buf) |b| try expected.writer.writeAll(switch (b) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => if (attr) "&quot;" else "\"",
                '\'' => if (attr) "&#x27;" else "'",
                else => &.{b},
            });
            const r = try escape(if (attr) html.escapeAttr else html.escapeText, &buf);
            defer testing.allocator.free(r);
            try testing.expectEqualStrings(expected.written(), r);
        }
    };
}

test "escape > comptime matches runtime" {
    const input = "a<b & \"c\" 'd' x<y & \"z\" 'w' a<b & \"c\" 'd' x<y";
    inline for (.{ true, false }) |attr| {
        const r = try escape(if (attr) html.escapeAttr else html.escapeText, input);
        defer testing.allocator.free(r);
        try testing.expectEqualStrings(r, comptime html.escaped(input, attr));
    }
    try testing.expectEqual(@as([]const u8, "plain").ptr, (comptime html.escaped("plain", false)).ptr);
}

// ----- unescape -----

test "unescape > plain text unchanged" {
    const r = try escape(html.unescape, "hello world");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("hello world", r);
}

test "unescape > &amp;" {
    const r = try escape(html.unescape, "&amp;");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("&", r);
}

test "unescape > &lt; and &gt;" {
    const r = try escape(html.unescape, "&lt;div&gt;");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("<div>", r);
}

test "unescape > &quot;" {
    const r = try escape(html.unescape, "say &quot;hi&quot;");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("say \"hi\"", r);
}

test "unescape > &#x27;" {
    const r = try escape(html.unescape, "it&#x27;s");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("it's", r);
}

test "unescape > all entities" {
    const r = try escape(html.unescape, "&amp;&lt;&gt;&quot;&#x27;");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("&<>\"'", r);
}

test "unescape > unknown entity passthrough" {
    const r = try escape(html.unescape, "&unknown;");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("&unknown;", r);
}

test "unescape > trailing ampersand" {
    const r = try escape(html.unescape, "hello&");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("hello&", r);
}

test "unescape > empty string" {
    const r = try escape(html.unescape, "");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("", r);
}

// ----- Roundtrip -----

test "roundtrip > attr" {
    const original = "Tom & Jerry <3 \"quotes\" & 'apostrophes'";
    const escaped = try escape(html.escapeAttr, original);
    defer testing.allocator.free(escaped);
    const unescaped = try escape(html.unescape, escaped);
    defer testing.allocator.free(unescaped);
    try testing.expectEqualStrings(original, unescaped);
}

test "roundtrip > text" {
    const original = "x < y & y > z";
    const escaped = try escape(html.escapeText, original);
    defer testing.allocator.free(escaped);
    const unescaped = try escape(html.unescape, escaped);
    defer testing.allocator.free(unescaped);
    try testing.expectEqualStrings(original, unescaped);
}

test "base path > prefixes root-relative paths" {
    const prefixed = html.prefixPathWithBasePath(testing.allocator, "/docs", "/guide");
    defer if (prefixed.ptr != "/guide".ptr) testing.allocator.free(prefixed);
    try testing.expectEqualStrings("/docs/guide", prefixed);
}

test "base path > skips already-prefixed paths" {
    const prefixed = html.prefixPathWithBasePath(testing.allocator, "/docs", "/docs/guide");
    try testing.expectEqualStrings("/docs/guide", prefixed);
}

test "base path > skips external and protocol-relative urls" {
    const external = html.prefixPathWithBasePath(testing.allocator, "/docs", "https://example.com/a");
    const protocol_relative = html.prefixPathWithBasePath(testing.allocator, "/docs", "//cdn.example.com/a");
    try testing.expectEqualStrings("https://example.com/a", external);
    try testing.expectEqualStrings("//cdn.example.com/a", protocol_relative);
}
