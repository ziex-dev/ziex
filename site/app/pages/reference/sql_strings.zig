// `lang.Highlight` tokens with the SQL inside Zig strings highlighted too.

// Tokens of a SQL text.
pub const Tokenizer = *const fn (arena: std.mem.Allocator, text: []const u8) anyerror![]const Token;

pub fn tokens(gpa: std.mem.Allocator, source: []const u8, sql: Tokenizer) ![]Token {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const tree = try lang.Parse.parse(arena, try arena.dupeSentinel(u8, source, 0), .zx);

    var strings: std.ArrayList([]const lang.Parse.Span) = .empty;
    for (tree.codes) |code| try sqlStrings(arena, &tree, code, &strings);

    var list: std.ArrayList(Token) = .empty;
    outer: for (try lang.Highlight.treeTokens(arena, &tree)) |token| {
        for (strings.items) |lines| for (lines) |line| {
            if (token.start < line.end and token.end > line.start) continue :outer;
        };
        try list.append(arena, token);
    }
    for (strings.items) |lines| try addSql(arena, source, lines, sql, &list);
    std.mem.sort(Token, list.items, {}, lessThan);
    return gpa.dupe(Token, list.items);
}

// The SQL texts in `source`, as `Tokenizer` gets them.
pub fn texts(arena: std.mem.Allocator, source: []const u8) ![]const []const u8 {
    const tree = try lang.Parse.parse(arena, try arena.dupeSentinel(u8, source, 0), .zx);
    var strings: std.ArrayList([]const lang.Parse.Span) = .empty;
    for (tree.codes) |code| try sqlStrings(arena, &tree, code, &strings);
    const out = try arena.alloc([]const u8, strings.items.len);
    for (strings.items, out) |lines, *text| {
        var joined: std.ArrayList(u8) = .empty;
        for (lines) |line| {
            const content = contentOf(source, line);
            try joined.appendSlice(arena, source[content.start..content.end]);
            try joined.append(arena, '\n');
        }
        text.* = joined.items;
    }
    return out;
}

// A string literal without its quotes, or a multiline one's line without the `\\`.
fn contentOf(source: []const u8, line: lang.Parse.Span) lang.Parse.Span {
    return if (source[line.start] == '"') .{ .start = line.start + 1, .end = line.end - 1 } else .{ .start = line.start + 2, .end = line.end };
}

fn lessThan(_: void, a: Token, b: Token) bool {
    return a.start < b.start;
}

// The same rules as `queries/injections.scm` in pkg/tree-sitter-zx: strings passed to a
// database call, and declarations under a `// @sql()` comment. One span per line, delimiters included.
fn sqlStrings(arena: std.mem.Allocator, tree: *const lang.Parse, code: *const lang.Parse.Code, out: *std.ArrayList([]const lang.Parse.Span)) std.mem.Allocator.Error!void {
    const databases = [_][]const u8{ "db", "database", "tx", "txn", "conn", "batch", "session", "Db" };
    const methods = [_][]const u8{ "run", "get", "all", "row", "rows", "prepare", "query", "exec" };
    const tags = code.ast.tokens.items(.tag);

    var marked = false;
    // Parens of the calls around this token: whether each is a database call's.
    var calls: std.ArrayList(bool) = .empty;
    var end = code.start;
    var i: usize = 0;
    while (i < tags.len and tags[i] != .eof) : (i += 1) {
        const span = code.tokenSpan(@intCast(i));
        const gap = std.mem.trim(u8, tree.source[@min(end, span.start)..span.start], &std.ascii.whitespace);
        end = span.end;
        if (std.mem.startsWith(u8, gap, "//") and std.mem.startsWith(u8, std.mem.trimStart(u8, gap[2..], " "), "@sql(")) marked = true;
        switch (tags[i]) {
            .l_paren => {
                const is_method = i >= 3 and tags[i - 1] == .identifier and tags[i - 2] == .period and tags[i - 3] == .identifier and
                    isAny(&methods, tree.text(code.tokenSpan(@intCast(i - 1))));
                // `zx.Db.query.rows(…)`
                const is_query = is_method and i >= 5 and tags[i - 4] == .period and
                    std.mem.eql(u8, tree.text(code.tokenSpan(@intCast(i - 3))), "query") and
                    std.mem.eql(u8, tree.text(code.tokenSpan(@intCast(i - 5))), "Db");
                const is_db = is_query or (is_method and isAny(&databases, tree.text(code.tokenSpan(@intCast(i - 3)))));
                try calls.append(arena, is_db);
            },
            .l_brace, .l_bracket => try calls.append(arena, false),
            .r_paren, .r_brace, .r_bracket => _ = calls.pop(),
            .semicolon => marked = false,
            .string_literal, .multiline_string_literal_line => {
                const first = i;
                if (tags[i] == .multiline_string_literal_line) while (tags[i + 1] == .multiline_string_literal_line) : (i += 1) {};
                end = code.tokenSpan(@intCast(i)).end;
                const is_argument = (calls.getLastOrNull() orelse false) and
                    (tags[first - 1] == .l_paren or tags[first - 1] == .comma) and
                    (tags[i + 1] == .comma or tags[i + 1] == .r_paren);
                const is_value = marked and first > 0 and tags[first - 1] == .equal and tags[i + 1] == .semicolon;
                if (!is_argument and !is_value) continue;
                const lines = try arena.alloc(lang.Parse.Span, i + 1 - first);
                for (lines, first..) |*line, index| line.* = code.tokenSpan(@intCast(index));
                try out.append(arena, lines);
            },
            else => {},
        }
    }
}

fn isAny(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

// The text between them is tokenized as one piece and cut at line ends.
fn addSql(arena: std.mem.Allocator, source: []const u8, lines: []const lang.Parse.Span, sql: Tokenizer, out: *std.ArrayList(Token)) !void {
    var text: std.ArrayList(u8) = .empty;
    const starts = try arena.alloc(usize, lines.len);
    const contents = try arena.alloc(lang.Parse.Span, lines.len);
    for (lines, starts, contents) |line, *start, *content| {
        const is_quoted = source[line.start] == '"';
        content.* = contentOf(source, line);
        try out.append(arena, .{ .start = line.start, .end = content.start, .kind = if (is_quoted) .string else .delimiter });
        if (is_quoted) try out.append(arena, .{ .start = content.end, .end = line.end, .kind = .string });
        start.* = text.items.len;
        try text.appendSlice(arena, source[content.start..content.end]);
        try text.append(arena, '\n');
    }
    for (try sql(arena, text.items)) |token| {
        for (starts, contents) |start, content| {
            const from = @max(token.start, start);
            const to = @min(token.end, start + content.len());
            if (from < to) try out.append(arena, .{ .start = content.start + from - start, .end = content.start + to - start, .kind = token.kind });
        }
    }
}

// Upper-case words are keywords, `?` a constant.
fn fakeSql(arena: std.mem.Allocator, text: []const u8) ![]const Token {
    var list: std.ArrayList(Token) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \n");
    while (words.next()) |word| {
        const start = words.index - word.len;
        if (word[0] == '?') try list.append(arena, .{ .start = start, .end = words.index, .kind = .constant });
        if (std.ascii.isUpper(word[0])) try list.append(arena, .{ .start = start, .end = words.index, .kind = .keyword });
    }
    return list.items;
}

fn expectSql(source: []const u8, expected: []const u8) !void {
    const list = try tokens(testing.allocator, source, fakeSql);
    defer testing.allocator.free(list);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var end: usize = 0;
    for (list) |token| {
        try testing.expect(token.start >= end);
        end = token.end;
        const text = source[token.start..token.end];
        if (token.kind == .string or token.kind == .delimiter or token.kind == .constant or (token.kind == .keyword and std.ascii.isUpper(text[0])))
            try out.writer.print("{s}:{t} ", .{ text, token.kind });
    }
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.written(), " "));
}

test "highlight sql in database calls" {
    try expectSql("const a = zx.db.get(gpa, \"SELECT x WHERE id = ?\", .{\"ID\"});", "\":string SELECT:keyword WHERE:keyword ?:constant \":string \"ID\":string");
    try expectSql("const a = zx.Db.query.row(T, \"SELECT\", .{});", "\":string SELECT:keyword \":string");
    try expectSql("const a = request.query.get(\"SELECT\");", "\"SELECT\":string");
    try expectSql("const a = other.get(\"SELECT\");", "\"SELECT\":string");
    try expectSql("const a = db.run(\n    \\\\SELECT x\n    \\\\FROM y\n, .{});", "\\\\:delimiter SELECT:keyword \\\\:delimiter FROM:keyword");
    try expectSql("// @sql()\nconst a = \"SELECT\";\nconst b = \"SELECT\";", "\":string SELECT:keyword \":string \"SELECT\":string");
}

const Token = lang.Highlight.Token;

const testing = std.testing;
const lang = @import("lang");
const std = @import("std");
