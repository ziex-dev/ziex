// Each case is a document before and after some keys: `|` is a cursor, `^` where its selection started.
const std = @import("std");
const t = std.testing;
const Model = @import("Model.zig");
const Language = @import("Language.zig");
const commands = @import("commands.zig");
const Command = commands.Command;

const Doc = struct {
    m: Model,

    fn init(source: []const u8, language: *const Language, options: Model.Options) !Doc {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(t.allocator);
        var ranges: std.ArrayList(Model.Range) = .empty;
        defer ranges.deinit(t.allocator);
        var anchor: ?u32 = null;
        var head: ?u32 = null;
        for (source) |c| switch (c) {
            '^', '|' => {
                const at: u32 = @intCast(src.items.len);
                if (c == '^') {
                    // `|abc^` selects backwards.
                    if (head) |h| {
                        ranges.items[ranges.items.len - 1] = .{ .anchor = at, .head = h };
                        head = null;
                    } else anchor = at;
                } else {
                    try ranges.append(t.allocator, .{ .anchor = anchor orelse at, .head = at });
                    head = if (anchor == null) at else null;
                    anchor = null;
                }
            },
            else => try src.append(t.allocator, c),
        };
        var m: Model = try .init(t.allocator, src.items, language, options);
        errdefer m.deinit();
        if (ranges.items.len > 0) try m.select(ranges.items, .{ .main = 0, .quiet = true });
        return .{ .m = m };
    }

    fn deinit(self: *Doc) void {
        self.m.deinit();
    }

    fn marked(self: *Doc) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(t.allocator);
        const text = self.m.text.all();
        for (0..text.len + 1) |i| {
            for (self.m.ranges()) |r| {
                if (!r.empty() and r.anchor == i) try out.append(t.allocator, '^');
                if (r.head == i) try out.append(t.allocator, '|');
            }
            if (i < text.len) try out.append(t.allocator, text[i]);
        }
        return out.toOwnedSlice(t.allocator);
    }

    fn press(self: *Doc, keys: anytype) !void {
        inline for (keys) |k| {
            if (@TypeOf(k) == @TypeOf(.enum_literal)) {
                _ = try commands.run(&self.m, k, 10);
            } else try commands.insert(&self.m, k);
            try self.valid();
        }
    }

    // What must hold whatever is done.
    fn valid(self: *Doc) !void {
        const m = &self.m;
        try t.expect(std.unicode.utf8ValidateSlice(m.text.all()));
        var last: ?Model.Range = null;
        for (m.ranges()) |r| {
            try t.expect(r.to() <= m.text.len());
            try t.expectEqual(r.head, m.text.boundary(r.head));
            if (last) |l| try t.expect(l.to() < r.from() or (l.to() == r.from() and !l.empty() and !r.empty()));
            last = r;
        }
        try t.expect(m.sel.main < m.ranges().len);
    }

    fn expect(self: *Doc, want: []const u8) !void {
        const got = try self.marked();
        defer t.allocator.free(got);
        try t.expectEqualStrings(want, got);
    }
};

fn check(before: []const u8, keys: anytype, after: []const u8) !void {
    return checkIn(&Language.zig, before, keys, after);
}

fn checkIn(language: *const Language, before: []const u8, keys: anytype, after: []const u8) !void {
    var d: Doc = try .init(before, language, .{ .tab_size = 4 });
    defer d.deinit();
    const original = try d.marked();
    defer t.allocator.free(original);
    try d.press(keys);
    try d.expect(after);
    // Every edit can be undone.
    if (d.m.history.canUndo()) {
        while (try d.m.undo()) {}
        const src = try std.mem.replaceOwned(u8, t.allocator, original, "|", "");
        defer t.allocator.free(src);
        const plain = try std.mem.replaceOwned(u8, t.allocator, src, "^", "");
        defer t.allocator.free(plain);
        try t.expectEqualStrings(plain, d.m.text.all());
        while (try d.m.redo()) {}
        const again = try d.marked();
        defer t.allocator.free(again);
        try t.expectEqualStrings(try unmark(after), try unmark(again));
    }
}

var unmark_buf: [2][4096]u8 = undefined;
var unmark_next: usize = 0;

fn unmark(s: []const u8) ![]const u8 {
    unmark_next = (unmark_next + 1) % 2;
    const buf = &unmark_buf[unmark_next];
    var n: usize = 0;
    for (s) |c| if (c != '|' and c != '^') {
        buf[n] = c;
        n += 1;
    };
    return buf[0..n];
}

test "commands > moving by character" {
    try check("a|b", .{.cursor_left}, "|ab");
    try check("|ab", .{.cursor_left}, "|ab");
    try check("ab|\ncd", .{.cursor_right}, "ab\n|cd");
    try check("a👩‍👩‍👧|b", .{.cursor_left}, "a|👩‍👩‍👧b");
    try check("a|e\u{301}b", .{.cursor_right}, "ae\u{301}|b");
    try check("a^bcd|e", .{.cursor_left}, "a|bcde");
    try check("a|bcd^e", .{.cursor_right}, "abcd|e");
    try check("a|bc", .{ .select_right, .select_right }, "a^bc|");
    try check("a^b|c", .{ .select_left, .select_left }, "|a^bc");
}

test "commands > moving by word" {
    try check("foo.bar  baz|", .{.cursor_word_left}, "foo.bar  |baz");
    try check("foo.bar  |baz", .{.cursor_word_left}, "foo.|bar  baz");
    try check("foo.|bar", .{.cursor_word_left}, "foo|.bar");
    try check("|foo  bar", .{ .cursor_word_right, .cursor_word_right }, "foo  bar|");
    try check("@imp|ort(x)", .{.cursor_word_left}, "|@import(x)");
    try check("a\n|b", .{.cursor_word_left}, "a|\nb");
    try check("|getHTTPServer_name", .{.cursor_word_part_right}, "get|HTTPServer_name");
    try check("get|HTTPServer_name", .{.cursor_word_part_right}, "getHTTP|Server_name");
    try check("getHTTPServer_name|", .{ .cursor_word_part_left, .cursor_word_part_left }, "getHTTP|Server_name");
    try check("héllo wörld|", .{.select_word_left}, "héllo |wörld^");
}

test "commands > moving by line" {
    try check("abcdef\nab\nabcdef|", .{ .cursor_up, .cursor_up }, "abcdef|\nab\nabcdef");
    try check("abcd|ef\nab\nabcdef", .{ .cursor_down, .cursor_down }, "abcdef\nab\nabcd|ef");
    try check("a|b", .{.cursor_down}, "ab|");
    try check("a|b", .{.cursor_up}, "|ab");
    try check("\tx|y\n        z", .{.cursor_down}, "\txy\n     |   z");
    try check("中文|\nabcdef", .{.cursor_down}, "中文\nabcd|ef");
    try check("  ab|c", .{.cursor_line_start}, "  |abc");
    try check("  |abc", .{.cursor_line_start}, "|  abc");
    try check("|  abc", .{.cursor_line_start}, "  |abc");
    try check("a|bc\nd", .{.select_line_end}, "a^bc|\nd");
    try check("a\nb|\nc", .{.cursor_top}, "|a\nb\nc");
    try check("a\nb|\nc", .{.select_bottom}, "a\nb^\nc|");
    try check("|a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl", .{.cursor_page_down}, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n|k\nl");
}

test "commands > brackets" {
    try check("f|(a[1], {})", .{.jump_to_bracket}, "f(a[1], {}|)");
    try check("f(a[1], x|)", .{.jump_to_bracket}, "f|(a[1], x)");
    try check("f(a, |b)", .{.jump_to_bracket}, "f(a, b|)");
    try check("f(a, |b)", .{.select_to_bracket}, "f^(a, b)|");
}

test "commands > growing and shrinking the selection" {
    try check("x = f(a, b|ar);", .{.expand_selection}, "x = f(a, ^bar|);");
    try check("x = f(a, b|ar);", .{ .expand_selection, .expand_selection }, "x = f(^a, bar|);");
    try check("x = f(a, b|ar);", .{ .expand_selection, .expand_selection, .expand_selection }, "x = f^(a, bar)|;");
    try check("x = f(a, b|ar);", .{ .expand_selection, .expand_selection, .shrink_selection }, "x = f(a, ^bar|);");
    try check("a\n  x = 1|2;\nb", .{ .expand_selection, .expand_selection, .expand_selection }, "^a\n  x = 12;\nb|");
}

test "commands > several cursors" {
    try check("fo|o\nbar\nfoo", .{ .add_cursor_below, .add_cursor_below, "X" }, "foX|o\nbaX|r\nfoX|o");
    try check("a\nb\n|c", .{ .add_cursor_above, .add_cursor_above }, "|a\n|b\n|c");
    try check("f|oo foobar foo\nfoo", .{ .add_next_match, .add_next_match, .add_next_match }, "^foo| foobar ^foo|\n^foo|");
    try check("^fo|o foobar", .{.add_next_match}, "^fo|o ^fo|obar");
    try check("f|oo a foo b foo", .{ .add_next_match, .add_next_match, .move_to_next_match }, "^foo| a foo b ^foo|");
    try check("f|oo a foo b food", .{ .select_all_matches, "x" }, "x| a x| b food");
    try check("^a\nbb\nc|", .{.add_cursors_to_line_ends}, "a|\nbb|\nc|");
    try check("a|b|c", .{.single_cursor}, "a|bc");
    try check("a|b", .{ .cursor_right, .cursor_left, .cursor_undo }, "ab|");
    try check("a|b|", .{.delete_left}, "|");
    try check("ab |cd|", .{.delete_word_left}, "|");
}

test "commands > selecting lines" {
    try check("a\nb|c\nd", .{.select_line}, "a\n^bc\n|d");
    try check("a\nb|c\nd", .{ .select_line, .select_line }, "a\n^bc\nd|");
    try check("a|b", .{.select_all}, "^ab|");
}

test "commands > closing brackets and quotes" {
    try check("f|", .{"("}, "f(|)");
    try check("f|", .{ "(", "a", ")" }, "f(a)|");
    try check("f|x", .{"("}, "f(|x");
    try check("f(|)", .{")"}, "f()|)");
    try check("a ^bc| d", .{"("}, "a (^bc|) d");
    try check("a |bc^ d", .{"\""}, "a \"|bc^\" d");
    try check("don|", .{"'"}, "don'|");
    try check("x = |", .{ "\"", "hi", "\"" }, "x = \"hi\"|");
    try check("|", .{ "{", "(", .delete_left, .delete_left }, "|");
    try check("|;\n|;", .{ "[", "1", "]" }, "[1]|;\n[1]|;");
    try check("f|", .{ "(", .cursor_left, .cursor_right, ")" }, "f()|");
    try check("f|\nx", .{ "(", .cursor_down, .cursor_up, .cursor_line_end, .cursor_left, ")" }, "f()|)\nx");
    var d: Doc = try .init("it|", &Language.zig, .{ .auto_close = false });
    defer d.deinit();
    try d.press(.{"("});
    try d.expect("it(|");
}

test "commands > closing in strings and comments" {
    var d: Doc = try .init("// |", &Language.zig, .{});
    defer d.deinit();
    try d.m.syntax.set(t.allocator, &.{.{ .from = 0, .to = 3, .kind = .comment }});
    try d.press(.{"\""});
    try d.expect("// \"|");
    try d.press(.{"("});
    try d.expect("// \"(|)");
}

test "commands > tags" {
    try checkIn(&Language.html, "<div class=\"a\"|", .{">"}, "<div class=\"a\">|</div>");
    try checkIn(&Language.html, "<br|", .{">"}, "<br>|");
    try checkIn(&Language.html, "<ul>|</ul>", .{.new_line}, "<ul>\n    |\n</ul>");
    try checkIn(&Language.zx, "    return (<main|);", .{">"}, "    return (<main>|</main>);");
    try checkIn(&Language.zx, "if (a |b) x", .{">"}, "if (a >|b) x");
    try checkIn(&Language.zx, "x => |", .{">"}, "x => >|");
    // Typed in full, or with another tag inside.
    try checkIn(&Language.html, "<b|", .{ ">", "x", "<", "/", "b", ">" }, "<b>x</b>|");
    try checkIn(&Language.html, "<b|", .{ ">", "<", "i", ">", "x", "<", "/", "i", ">" }, "<b><i>x</i>|</b>");
    try checkIn(&Language.html, "<b>|</b>", .{ "<", "/", "b", ">" }, "<b></b>|</b>");
}

test "commands > new lines keep and deepen the indentation" {
    try check("    a;|", .{.new_line}, "    a;\n    |");
    try check("if (x) {|}", .{.new_line}, "if (x) {\n    |\n}");
    try check("    f(|", .{.new_line}, "    f(\n        |");
    try check("a | b", .{.new_line}, "a\n|b");
    try check("    |", .{ .new_line, "x" }, "\n    x|");
    try check("  /// doc|", .{ .new_line, "x" }, "  /// doc\n  /// x|");
    try check("  /// |", .{.new_line}, "  |");
    try check("// a|", .{.new_line}, "// a\n|");
    try check("{\n    a;\n    |\n", .{"}"}, "{\n    a;\n}|\n");
    try check("if (a) {\n    f(\n        |", .{")"}, "if (a) {\n    f(\n    )|");
    try check("a {|b", .{.insert_line_below}, "a {b\n|");
    try check("    a|b {", .{.insert_line_below}, "    ab {\n        |");
    try check("    a|b", .{.insert_line_above}, "    |\n    ab");
    try check("ab|cd", .{.split_line}, "ab|\ncd");
}

test "commands > deleting" {
    try check("ab|c", .{.delete_left}, "a|c");
    try check("a\n|b", .{.delete_left}, "a|b");
    try check("a|\nb", .{.delete_right}, "a|b");
    try check("a👍🏽|b", .{.delete_left}, "a|b");
    try check("        |x", .{.delete_left}, "    |x");
    try check("      |x", .{.delete_left}, "    |x");
    try check("f(|)", .{.delete_left}, "f|");
    try check("foo bar|", .{.delete_word_left}, "foo |");
    try check("foo   |bar", .{.delete_word_left}, "foo|bar");
    try check("foo |  bar", .{.delete_word_right}, "foo |bar");
    try check("fooBar|", .{.delete_word_part_left}, "foo|");
    try check("a\nbc|d\ne", .{.delete_to_line_start}, "a\n|d\ne");
    try check("a\nb|cd\ne", .{.delete_to_line_end}, "a\nb|\ne");
    try check("a\nb|\ne", .{.delete_to_line_end}, "a\nb|e");
    try check("a\nb|c\ndef", .{.delete_line}, "a\nd|ef");
    try check("a\nb|c", .{.delete_line}, "a|");
    try check("a|", .{.delete_line}, "|");
    try check("^a\nb|\nc\nd|", .{.delete_line}, "c|");
    try check("a^b\nc|d", .{.delete_left}, "a|d");
}

test "commands > indenting" {
    try check("a|b", .{.tab}, "a   |b");
    try check("  |b", .{.tab}, "    |b");
    try check("^a\n\nb|", .{.tab}, "^    a\n\n    b|");
    try check("    ^a\n  b|", .{.outdent}, "^a\nb|");
    try check("\ta|", .{.outdent}, "a|");
    try check("a|b", .{.indent}, "    a|b");
    try check("\ta\n\t  b|", .{.indent_with_spaces}, "    a\n      b|");
    try check("    a\n      b|", .{.indent_with_tabs}, "\ta\n\t  b|");
    try check("a  \nb\t|\nc", .{.trim_trailing_whitespace}, "a\nb|\nc");
}

test "commands > moving and copying lines" {
    try check("a\nb|b\nc", .{.move_line_up}, "b|b\na\nc");
    try check("a\nb|b\nc", .{.move_line_down}, "a\nc\nb|b");
    try check("a\n^b\nc|\nd\n", .{.move_line_down}, "a\nd\n^b\nc|\n");
    try check("|a\nb", .{.move_line_up}, "|a\nb");
    try check("a\nb|", .{.move_line_down}, "a\nb|");
    try check("a|\nb\nc|\nd", .{.move_line_down}, "b\na|\nd\nc|");
    try check("a|b\nc", .{.copy_line_down}, "ab\na|b\nc");
    try check("a|b\nc", .{.copy_line_up}, "a|b\nab\nc");
    try check("x ^ab| y", .{.duplicate_selection}, "x ab^ab| y");
    try check("a|\n   b\nc", .{.join_lines}, "a| b\nc");
    try check("^a\n\n  b\nc|", .{.join_lines}, "^a b c|");
}

test "commands > text transforms" {
    try check("a|b", .{.transpose}, "ba|");
    try check("abc|", .{.transpose}, "acb|");
    try check("he|llo", .{.uppercase}, "HE|LLO");
    try check("^HÉLLO wORLD|", .{.title_case}, "^Héllo World|");
    try check("^c\na\nb|", .{.sort_lines_ascending}, "^a\nb\nc|");
    try check("a\nb\na|", .{.delete_duplicate_lines}, "a\nb|");
}

test "commands > comments" {
    try check("  a|\n", .{.toggle_comment}, "  // a|\n");
    try check("  // a|\n", .{.toggle_comment}, "  a|\n");
    try check("^    a\n\n  b|", .{.toggle_comment}, "^  //   a\n\n  // b|");
    try check("^// a\nb|", .{.toggle_comment}, "^// // a\n// b|");
    try checkIn(&Language.css, "a ^b| c", .{.toggle_block_comment}, "a /* ^b| */ c");
    try checkIn(&Language.css, "a /* ^b| */ c", .{.toggle_block_comment}, "a ^b| c");
    try checkIn(&Language.css, "a ^/* b */| c", .{.toggle_block_comment}, "a ^b| c");
    try checkIn(&Language.css, "a|", .{.toggle_block_comment}, "a/* | */");
    try checkIn(&Language.html, "  <p>|</p>", .{.toggle_comment}, "  <!-- <p>|</p> -->");
    try checkIn(&Language.html, "a| b|c", .{.toggle_comment}, "<!-- a| b|c -->");
}

test "commands > undo groups typing" {
    var d: Doc = try .init("|", &Language.plain, .{});
    defer d.deinit();
    d.m.now = 1000;
    try d.press(.{ "a", "b", "c" });
    d.m.now = 5000;
    try d.press(.{ "d", .delete_left, .delete_left });
    _ = try d.m.undo();
    try d.expect("abcd|");
    _ = try d.m.undo();
    try d.expect("abc|");
    _ = try d.m.undo();
    try d.expect("|");
    try t.expect(!try d.m.undo());
    _ = try d.m.redo();
    try d.expect("abc|");
    try d.press(.{"x"});
    try t.expect(!try d.m.redo());
}

test "commands > read only" {
    var d: Doc = try .init("ab|c", &Language.zig, .{ .read_only = true });
    defer d.deinit();
    try d.press(.{ "x", .delete_left, .new_line, .toggle_comment, .move_line_up, .undo, .cursor_left });
    try d.expect("a|bc");
}

test "commands > clipboard" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var d: Doc = try .init("a\nb|c\nd", &Language.zig, .{});
        defer d.deinit();
        const c = try commands.copied(&d.m, a);
        try t.expectEqualStrings("bc\n", c.text);
        try commands.cut(&d.m);
        try d.expect("a\nd|");
        try commands.paste(&d.m, c.text, .{ .text = "bc\n", .pieces = &.{"bc\n"}, .lines = true });
        try d.expect("a\nbc\nd|");
    }
    {
        var d: Doc = try .init("^one| ^two| x", &Language.zig, .{});
        defer d.deinit();
        const c = try commands.copied(&d.m, a);
        try t.expectEqualStrings("one\ntwo", c.text);
        try commands.cut(&d.m);
        try d.expect("| | x");
        try commands.paste(&d.m, "1\r\n2", null);
        try d.expect("1| 2| x");
        try commands.paste(&d.m, "z", null);
        try d.expect("1z| 2z| x");
    }
    {
        var d: Doc = try .init("a ^bc| d", &Language.zig, .{});
        defer d.deinit();
        try commands.dropSelection(&d.m, 6, false);
        try d.expect("a  d^bc|");
        try commands.dropSelection(&d.m, 0, true);
        try d.expect("^bc|a  dbc");
    }
}

test "commands > boxes" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var d: Doc = try .init("abcd\na\nabcd|", &Language.zig, .{});
    defer d.deinit();
    try commands.selectBox(&d.m, arena.allocator(), 0, 1, 2, 3);
    try d.expect("a^bc|d\na|\na^bc|d");
    try commands.selectBox(&d.m, arena.allocator(), 2, 3, 0, 3);
    try d.expect("abc|d\na|\nabc|d");
}

test "commands > folding" {
    const src = "fn a() {\n    if (x) {\n        y|;\n    }\n}\nfn b() {\n    z;\n}";
    var d: Doc = try .init(src, &Language.zig, .{});
    defer d.deinit();
    const m = &d.m;
    try t.expectEqual(3, (try m.foldRanges()).len);
    try d.press(.{.fold});
    try t.expectEqual(7, m.display.count(&m.text));
    try d.expect("fn a() {\n    if (x) {|\n        y;\n    }\n}\nfn b() {\n    z;\n}");
    // Down and right go over what's folded.
    try d.press(.{.cursor_down});
    try t.expectEqual(3, m.text.lineAt(m.primary().head));
    try d.press(.{ .cursor_up, .cursor_line_end, .cursor_right });
    try t.expectEqual(m.text.lineStart(3), m.primary().head);
    try d.press(.{.cursor_left});
    try t.expectEqual(m.text.lineEnd(1), m.primary().head);
    // Typing above keeps it, a cursor put inside opens it.
    try d.press(.{ .cursor_top, "// \n" });
    try t.expect(m.isFolded(2));
    try m.selectOne(.at(m.text.lineStart(3)));
    try t.expect(!m.isFolded(2));
    try d.press(.{.fold_all});
    try t.expectEqual(5, m.display.count(&m.text));
    try d.press(.{.unfold_all});
    try t.expectEqual(m.text.lineCount(), m.display.count(&m.text));
    try d.press(.{.fold_level_2});
    try t.expect(m.isFolded(2) and !m.isFolded(1));
}

test "commands > snippets" {
    var d: Doc = try .init("    |", &Language.zig, .{});
    defer d.deinit();
    const m = &d.m;
    try m.insertSnippet(4, 4, "for (${1:items}) |${2:x}| {\n\t$0\n} // $1");
    try t.expectEqualStrings("    for (items) |x| {\n        \n    } // items", m.text.all());
    try d.press(.{"list"});
    try t.expectEqualStrings("    for (list) |x| {\n        \n    } // list", m.text.all());
    try d.press(.{ .tab, "e", .outdent });
    try t.expectEqual(2, m.ranges().len);
    try d.press(.{ .tab, .tab });
    try t.expectEqual(null, m.snippet);
    try t.expectEqual(1, m.text.lineAt(m.primary().head));
    try t.expectEqual(8, m.text.point(m.primary().head).col);
}

test "commands > setting the text keeps the cursor and undoes" {
    var d: Doc = try .init("a\nb  =  |1;\nc", &Language.zig, .{});
    defer d.deinit();
    try d.m.setText("a\nb = 1;\nc", .{});
    try d.expect("a\nb = |1;\nc");
    _ = try d.m.undo();
    try d.expect("a\nb  =  |1;\nc");
    try d.m.setText("new", .{ .undoable = false });
    try t.expect(!try d.m.undo());
}

test "commands > edits told to listeners rebuild the text" {
    const Mirror = struct {
        text: Model.Text,

        fn willEdit(ctx: *anyopaque, e: Model.Edit) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const from = self.text.posAt(e.start);
            const to = self.text.posAt(e.old_end);
            std.debug.assert(from == e.from and to == e.to);
            self.text.replace(from, to, e.insert) catch unreachable;
            std.debug.assert(std.meta.eql(self.text.posAt(e.new_end), from + @as(u32, @intCast(e.insert.len))));
        }
    };
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    const all = std.enums.values(Command);
    for (0..60) |round| {
        const lang = Language.known[round % Language.known.len];
        var d: Doc = try .init("fn |main() {\n    const é = \"x\";\n\tif (a) {\n        b(1, 2);\n    }\n}\n\n<div>\n  text\n</div>\n", lang, .{});
        defer d.deinit();
        var mirror: Mirror = .{ .text = try .init(t.allocator, d.m.text.all()) };
        defer mirror.text.deinit();
        try d.m.listen(.{ .ctx = &mirror, .willEdit = Mirror.willEdit });
        for (0..250) |_| {
            d.m.now += r.uintLessThan(u32, 700);
            switch (r.uintLessThan(u8, 6)) {
                0, 1 => try commands.insert(&d.m, ([_][]const u8{ "a", "(", ")", "{", "}", "\n", "é", ">", "<b", "\"", " ", "x\r\ny" })[r.uintLessThan(usize, 12)]),
                2 => {
                    const n = d.m.text.len();
                    try d.m.select(&.{ .{ .anchor = d.m.text.boundary(r.uintAtMost(u32, n)), .head = d.m.text.boundary(r.uintAtMost(u32, n)) }, .at(d.m.text.boundary(r.uintAtMost(u32, n))) }, .{ .main = 1 });
                },
                3 => try d.m.setWrap(if (r.boolean()) 10 else null),
                else => _ = try commands.run(&d.m, all[r.uintLessThan(usize, all.len)], 5),
            }
            try d.valid();
            try t.expectEqualStrings(d.m.text.all(), mirror.text.all());
            if (d.m.text.len() > 3000) try d.m.setText("short {\n  a\n}\n", .{});
        }
        while (try d.m.undo()) {}
        try t.expectEqualStrings(d.m.text.all(), mirror.text.all());
    }
}
