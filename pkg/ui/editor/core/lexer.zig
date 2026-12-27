// Basic colors without a grammar: comments, strings, numbers, keywords and keys, one line or
// block at a time. Fast enough for the page's own thread.
const std = @import("std");
const Language = @import("Language.zig");
const highlighting = @import("highlight.zig");
const Token = @import("tokens.zig").Token;
const Kind = @import("tokens.zig").Kind;

pub fn highlight(arena: std.mem.Allocator, request: highlighting.Request) !highlighting.Response {
    const language = Language.byId(request.language) orelse return .{};
    if (language.lexing == .none) return .{};
    // Nothing is kept between requests.
    const text = request.text orelse return .{ .unknown = true };
    return .{ .tokens = try tokenize(arena, language, text) };
}

pub fn tokenize(gpa: std.mem.Allocator, language: *const Language, text: []const u8) ![]const Token {
    var lexer: Lexer = .{ .gpa = gpa, .language = language, .text = text };
    errdefer lexer.out.deinit(gpa);
    switch (language.lexing) {
        .none => {},
        .code => try lexer.code(),
        .config => try lexer.config(),
        .markdown => try lexer.markdown(),
    }
    return lexer.out.toOwnedSlice(gpa);
}

const Lexer = struct {
    gpa: std.mem.Allocator,
    language: *const Language,
    text: []const u8,
    at: usize = 0,
    out: std.ArrayList(Token) = .empty,

    // Colors up to `end` and goes on from there.
    fn take(self: *Lexer, end: usize, kind: Kind) !void {
        if (end > self.at and kind != .none) try self.out.append(self.gpa, .{ .from = @intCast(self.at), .to = @intCast(end), .kind = kind });
        self.at = end;
    }

    fn rest(self: *const Lexer) []const u8 {
        return self.text[self.at..];
    }

    fn lineEnd(self: *const Lexer) usize {
        return std.mem.findScalarPos(u8, self.text, self.at, '\n') orelse self.text.len;
    }

    fn startsLine(self: *const Lexer) bool {
        const from = if (std.mem.findScalarLast(u8, self.text[0..self.at], '\n')) |i| i + 1 else 0;
        return std.mem.trim(u8, self.text[from..self.at], " \t").len == 0;
    }

    fn wordEnd(self: *const Lexer, extra: []const u8) usize {
        var end = self.at;
        while (end < self.text.len and (isIdent(self.text[end]) or std.mem.findScalar(u8, extra, self.text[end]) != null)) end += 1;
        return end;
    }

    fn comment(self: *Lexer) !bool {
        if (self.language.block_comment) |b| if (std.mem.startsWith(u8, self.rest(), b.open)) {
            const close = std.mem.findPos(u8, self.text, self.at + b.open.len, b.close);
            try self.take(if (close) |c| c + b.close.len else self.text.len, .comment);
            return true;
        };
        const mark = self.language.line_comment orelse return false;
        const before = if (self.at > 0) self.text[self.at - 1] else '\n';
        const starts = if (std.mem.startsWith(u8, self.rest(), mark)) switch (mark[0]) {
            // `$#` and `a#b` aren't comments, nor is what follows `https:`.
            '#' => std.ascii.isWhitespace(before),
            '/' => before != ':',
            else => true,
        } else self.language == &Language.ini and self.text[self.at] == ';' and std.ascii.isWhitespace(before);
        if (starts) try self.take(self.lineEnd(), .comment);
        return starts;
    }

    // Where the string that starts here ends, or null for a quote that is just a character.
    fn stringEnd(self: *const Lexer) ?usize {
        const q = self.text[self.at];
        if (std.mem.findScalar(u8, self.language.quotes, q) == null) return null;
        const triple = [3]u8{ q, q, q };
        if (std.mem.startsWith(u8, self.rest(), &triple))
            return if (std.mem.findPos(u8, self.text, self.at + 3, &triple)) |i| i + 3 else self.text.len;
        var i = self.at + 1;
        while (i < self.text.len) : (i += 1) {
            const c = self.text[i];
            if (c == q) return i + 1;
            if (c == '\\') i += 1;
            if (i < self.text.len and self.text[i] == '\n' and q != '`') return null;
        }
        return null;
    }

    fn code(self: *Lexer) !void {
        while (self.at < self.text.len) {
            if (try self.comment()) continue;
            const c = self.text[self.at];
            if (self.stringEnd()) |end| {
                const after = std.mem.trimStart(u8, self.text[end..], " ");
                // The keys of JSON and objects.
                const key = std.mem.startsWith(u8, after, ":") and !std.mem.startsWith(u8, after, "::");
                try self.take(end, if (key) .property else .string);
            } else if (std.mem.startsWith(u8, self.rest(), "\\\\")) {
                // Zig's multiline strings.
                try self.take(self.lineEnd(), .string);
            } else if (std.ascii.isDigit(c)) {
                try self.take(self.wordEnd("."), .number);
            } else if (isIdent(c) or c == '@') {
                self.at += @intFromBool(c == '@');
                const end = self.wordEnd("");
                self.at -= @intFromBool(c == '@');
                try self.take(end, self.wordKind(self.text[self.at..end], end));
            } else self.at += 1;
        }
    }

    fn wordKind(self: *const Lexer, word: []const u8, end: usize) Kind {
        if (word[0] == '@') return .builtin;
        for (self.language.keywords) |k| if (std.mem.eql(u8, k, word)) return .keyword;
        if (literal(word)) |kind| return kind;
        if (end < self.text.len and self.text[end] == '(') return .function;
        return if (std.ascii.isUpper(word[0]) and word.len > 1) .type else .none;
    }

    fn config(self: *Lexer) !void {
        while (self.at < self.text.len) {
            if (try self.comment()) continue;
            const c = self.text[self.at];
            const before = if (self.at > 0) self.text[self.at - 1] else '\n';
            if (std.ascii.isWhitespace(c)) {
                self.at += 1;
            } else if (self.startsLine() and c == '[' and std.mem.findScalar(u8, self.text[self.at..self.lineEnd()], ']') != null) {
                try self.take(std.mem.findScalarLast(u8, self.text[0..self.lineEnd()], ']').? + 1, .type);
            } else if (self.keyEnd()) |end| {
                try self.take(end, .property);
            } else if (!isIdent(before) and self.stringEnd() != null) {
                try self.take(self.stringEnd().?, .string);
            } else if (isIdent(c) or c == '-') {
                const end = self.wordEnd(".-+");
                const word = self.text[self.at..end];
                const number = std.ascii.isDigit(word[word.len - 1]) and std.mem.findNone(u8, word, "0123456789._-+") == null;
                try self.take(end, literal(word) orelse if (number) .number else .none);
                if (self.at < self.text.len and end == self.at and word.len == 0) self.at += 1;
            } else self.at += 1;
        }
    }

    // `key:` and `key =`, first on a line or after a list's dash.
    fn keyEnd(self: *const Lexer) ?usize {
        const from = if (std.mem.findScalarLast(u8, self.text[0..self.at], '\n')) |i| i + 1 else 0;
        if (std.mem.trim(u8, self.text[from..self.at], " \t-").len != 0) return null;
        const end = self.stringEnd() orelse self.wordEnd(".-/$@");
        if (end == self.at) return null;
        const after = std.mem.trimStart(u8, self.text[end..], " \t");
        if (after.len == 0) return null;
        return if (after[0] == '=' or (after[0] == ':' and (after.len == 1 or std.ascii.isWhitespace(after[1])))) end else null;
    }

    fn markdown(self: *Lexer) !void {
        while (self.at < self.text.len) {
            if (try self.comment()) continue;
            if (self.startsLine()) {
                const line = self.text[self.at..self.lineEnd()];
                const hashes = std.mem.findNone(u8, line, "#") orelse line.len;
                if (std.mem.startsWith(u8, line, "```")) {
                    const close = std.mem.findPos(u8, self.text, self.lineEnd(), "\n```");
                    try self.take(if (close) |i| i + 4 else self.text.len, .string);
                    continue;
                }
                if (hashes > 0 and hashes <= 6 and (hashes == line.len or line[hashes] == ' ')) {
                    try self.take(self.lineEnd(), .heading);
                    continue;
                }
                if (line.len > 1 and line[1] == ' ' and std.mem.findScalar(u8, "-*+>", line[0]) != null) {
                    try self.take(self.at + 1, .operator);
                    continue;
                }
            }
            const line = self.text[self.at..self.lineEnd()];
            if (closed(line, "`")) |n| {
                try self.take(self.at + n, .string);
            } else if (closed(line, "**")) |n| {
                try self.take(self.at + n, .strong);
            } else if (std.mem.startsWith(u8, line, "](") and std.mem.findScalar(u8, line, ')') != null) {
                self.at += 2;
                try self.take(self.at - 2 + std.mem.findScalar(u8, line, ')').?, .link);
            } else self.at += 1;
        }
    }
};

// The length of what `mark` is put around, when `line` starts with it.
fn closed(line: []const u8, mark: []const u8) ?usize {
    if (!std.mem.startsWith(u8, line, mark)) return null;
    const end = std.mem.findPos(u8, line, mark.len, mark) orelse return null;
    return if (end == mark.len) null else end + mark.len;
}

fn literal(word: []const u8) ?Kind {
    for ([_][]const u8{ "true", "false", "True", "False", "yes", "no" }) |w| if (std.mem.eql(u8, w, word)) return .boolean;
    for ([_][]const u8{ "null", "nil", "None", "undefined" }) |w| if (std.mem.eql(u8, w, word)) return .constant;
    return null;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn expect(path: []const u8, text: []const u8, want: []const struct { []const u8, Kind }) !void {
    const t = std.testing;
    const found = try tokenize(t.allocator, .of(path), text);
    defer t.allocator.free(found);
    for (found, 0..) |token, i| {
        if (i > 0) try t.expect(found[i - 1].to <= token.from);
        if (i >= want.len) break;
        try t.expectEqualStrings(want[i][0], text[token.from..token.to]);
        try t.expectEqual(want[i][1], token.kind);
    }
    try t.expectEqual(want.len, found.len);
}

test "lexer > code" {
    try expect("a.go", "func add(a int) { // sum\n return \"x\\\"y\" + 1.5 }", &.{ .{ "func", .keyword }, .{ "add", .function }, .{ "// sum", .comment }, .{ "return", .keyword }, .{ "\"x\\\"y\"", .string }, .{ "1.5", .number } });
    try expect("a.py", "def f():\n  '''a\nb'''\n  x = $# # note", &.{ .{ "def", .keyword }, .{ "f", .function }, .{ "'''a\nb'''", .string }, .{ "# note", .comment } });
    try expect("a.rs", "fn f<'a>(x: &'a str) /* c */", &.{ .{ "fn", .keyword }, .{ "/* c */", .comment } });
    try expect("a.json", "{\"a\": \"b\", \"c\": null}", &.{ .{ "\"a\"", .property }, .{ "\"b\"", .string }, .{ "\"c\"", .property }, .{ "null", .constant } });
    try expect("Dockerfile", "FROM alpine # base", &.{ .{ "FROM", .keyword }, .{ "# base", .comment } });
}

test "lexer > config" {
    try expect("a.yml", "- name: don't stop # why\n  on: true\n  url: http://x:80\n", &.{ .{ "name", .property }, .{ "# why", .comment }, .{ "on", .property }, .{ "true", .boolean }, .{ "url", .property }, .{ "80", .number } });
    try expect("a.toml", "[a.b]\nkey = \"v\"\nn = -12\nv = 1.2.3-rc", &.{ .{ "[a.b]", .type }, .{ "key", .property }, .{ "\"v\"", .string }, .{ "n", .property }, .{ "-12", .number }, .{ "v", .property } });
    try expect("a.ini", "; note\na=1", &.{ .{ "; note", .comment }, .{ "a", .property }, .{ "1", .number } });
}

test "lexer > markdown" {
    try expect("a.md", "# Hi\n- a `b` **c** [d](e)\n```sh\nx\n```\nend", &.{ .{ "# Hi", .heading }, .{ "-", .operator }, .{ "`b`", .string }, .{ "**c**", .strong }, .{ "e", .link }, .{ "```sh\nx\n```", .string } });
}

test "lexer > any text ends" {
    const t = std.testing;
    var random: std.Random.DefaultPrng = .init(1);
    const chars = "a1 \n\"'`\\#/*-=:[]()@.;<!>\xc3";
    var text: [64]u8 = undefined;
    for (0..2000) |_| {
        for (&text) |*c| c.* = chars[random.random().uintLessThan(usize, chars.len)];
        for (Language.known) |l| {
            const found = try tokenize(t.allocator, l, &text);
            defer t.allocator.free(found);
            var last: u32 = 0;
            for (found) |token| {
                try t.expect(token.from >= last and token.to > token.from and token.to <= text.len);
                last = token.to;
            }
        }
    }
}
