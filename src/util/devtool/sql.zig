// Just enough SQL to tell what a statement does, without a grammar: the server refuses writes in
// read-only mode with it, and the studio warns about dangerous ones and traces result columns.
const std = @import("std");

pub const Token = struct {
    kind: Kind,
    // Quotes included.
    text: []const u8,
    start: usize,

    // Quoted names only keep their quotes; keywords never match one.
    pub const Kind = enum { word, quoted, string, number, param, punct };

    pub fn is(token: Token, word: []const u8) bool {
        return switch (token.kind) {
            .word, .punct => std.ascii.eqlIgnoreCase(token.text, word),
            else => false,
        };
    }

    pub fn isName(token: Token) bool {
        return token.kind == .word or token.kind == .quoted;
    }

    // Without its quotes. Doubled quotes inside stay doubled: such names just won't match.
    pub fn name(token: Token) []const u8 {
        return if (token.kind == .quoted) token.text[1..@max(1, token.text.len - 1)] else token.text;
    }
};

pub const Scanner = struct {
    src: []const u8,
    at: usize = 0,

    pub fn next(self: *Scanner) ?Token {
        const src = self.src;
        while (self.at < src.len) {
            const start = self.at;
            const rest = src[start..];
            const c = src[start];
            if (std.ascii.isWhitespace(c)) {
                self.at += 1;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "--")) {
                self.at = std.mem.findScalarPos(u8, src, start, '\n') orelse src.len;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "/*")) {
                self.at = if (std.mem.findPos(u8, src, start + 2, "*/")) |e| e + 2 else src.len;
                continue;
            }
            const kind: Token.Kind = switch (c) {
                '\'', '"', '`' => kind: {
                    self.at = quoteEnd(src, start);
                    break :kind if (c == '\'') .string else .quoted;
                },
                '0'...'9' => kind: {
                    while (self.at < src.len and (isIdent(src[self.at]) or src[self.at] == '.')) self.at += 1;
                    break :kind .number;
                },
                '$' => kind: {
                    if (dollarQuoteEnd(src, start)) |end| {
                        self.at = end;
                        break :kind .string;
                    }
                    self.at += 1;
                    while (self.at < src.len and isIdent(src[self.at])) self.at += 1;
                    break :kind .param;
                },
                '?' => kind: {
                    self.at += 1;
                    while (self.at < src.len and std.ascii.isDigit(src[self.at])) self.at += 1;
                    break :kind .param;
                },
                else => kind: {
                    if (!isIdent(c)) {
                        self.at += 1;
                        break :kind .punct;
                    }
                    while (self.at < src.len and isIdent(src[self.at])) self.at += 1;
                    break :kind .word;
                },
            };
            return .{ .kind = kind, .text = src[start..self.at], .start = start };
        }
        return null;
    }
};

pub fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

// Doubled quotes are part of the text.
fn quoteEnd(src: []const u8, start: usize) usize {
    var i = start + 1;
    while (std.mem.findScalarPos(u8, src, i, src[start])) |e| {
        if (e + 1 >= src.len or src[e + 1] != src[start]) return e + 1;
        i = e + 2;
    }
    return src.len;
}

// `$tag$ … $tag$` (Postgres); `$1` placeholders aren't quotes.
fn dollarQuoteEnd(src: []const u8, i: usize) ?usize {
    const close = std.mem.findScalarPos(u8, src, i + 1, '$') orelse return null;
    const tag_name = src[i + 1 .. close];
    if (tag_name.len > 0 and std.ascii.isDigit(tag_name[0])) return null;
    for (tag_name) |ch| if (!isIdent(ch)) return null;
    const tag = src[i .. close + 1];
    return if (std.mem.findPos(u8, src, close + 1, tag)) |e| e + tag.len else src.len;
}

fn oneOf(token: Token, words: []const []const u8) bool {
    for (words) |w| if (token.is(w)) return true;
    return false;
}

// Whether the statement only reads, erring towards no. A function it calls may still write.
pub fn isRead(sql: []const u8) bool {
    var it: Scanner = .{ .src = sql };
    var first = it.next() orelse return true;
    while (first.is("(")) first = it.next() orelse return true;
    if (oneOf(first, &.{ "show", "describe", "desc" })) return true;
    if (first.is("pragma")) return pragmaReads(&it);
    if (!oneOf(first, &.{ "select", "with", "values", "explain", "table" })) return false;
    while (it.next()) |t| {
        // `SELECT … INTO` creates a table or file; `EXPLAIN ANALYZE` runs what it explains.
        if (oneOf(t, &.{ "insert", "update", "delete", "merge", "into", "drop", "create", "alter", "truncate", "call" })) return false;
        // One statement at a time: anything after `;` would go unchecked.
        if (t.is(";") and it.next() != null) return false;
    }
    return true;
}

// Setters use `=` or parentheses, and so do a few readers.
fn pragmaReads(it: *Scanner) bool {
    var name = it.next() orelse return false;
    var next = it.next() orelse return plainPragma(name);
    if (next.is(".")) {
        name = it.next() orelse return false;
        next = it.next() orelse return plainPragma(name);
    }
    if (next.is(";")) return plainPragma(name) and it.next() == null;
    if (!next.is("(")) return false;
    return oneOf(name, &.{ "table_info", "table_xinfo", "table_list", "index_list", "index_info", "index_xinfo", "foreign_key_list" });
}

fn plainPragma(name: Token) bool {
    return !oneOf(name, &.{ "optimize", "wal_checkpoint", "incremental_vacuum", "shrink_memory" });
}

// Statements worth a second look before they run.
pub const Risk = enum {
    update_all,
    delete_all,
    drop,
    truncate,

    pub fn message(risk: Risk) []const u8 {
        return switch (risk) {
            .update_all => "This UPDATE has no WHERE, so it changes every row.",
            .delete_all => "This DELETE has no WHERE, so it removes every row.",
            .drop => "This DROP can't be undone.",
            .truncate => "This TRUNCATE removes every row.",
        };
    }
};

pub fn riskOf(sql: []const u8) ?Risk {
    var it: Scanner = .{ .src = sql };
    var verb: ?Token = null;
    var depth: usize = 0;
    var last: ?Token = null;
    while (it.next()) |t| {
        defer last = t;
        if (t.is("(")) depth += 1;
        if (t.is(")")) depth -|= 1;
        if (depth > 0) continue;
        if (last == null) {
            if (t.is("explain")) return null;
            if (t.is("truncate")) return .truncate;
            if (t.is("drop")) return .drop;
        }
        if (verb == null) {
            // Not `ON CONFLICT DO UPDATE`, `FOR UPDATE` or `ON DELETE`.
            const clause = if (last) |l| oneOf(l, &.{ "do", "for", "on", "key" }) else false;
            if (!clause and oneOf(t, &.{ "insert", "select", "create", "alter", "replace" })) return null;
            if (!clause and oneOf(t, &.{ "update", "delete" })) verb = t;
        } else if (t.is("where") or t.is("limit")) return null;
    }
    const v = verb orelse return null;
    return if (v.is("update")) .update_all else .delete_all;
}

// How many values the statement's `?` and `$n` placeholders take.
pub fn paramCount(sql: []const u8) usize {
    var it: Scanner = .{ .src = sql };
    var n: usize = 0;
    while (it.next()) |t| {
        if (t.kind != .param) continue;
        if (t.text.len == 1) {
            if (t.text[0] == '?') n += 1;
        } else if (std.fmt.parseInt(u16, t.text[1..], 10)) |i| {
            n = @max(n, i);
        } else |_| {}
    }
    return n;
}
