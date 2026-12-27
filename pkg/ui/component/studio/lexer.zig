// Highlights SQL without a grammar: words, literals, comments and operators, with names told
// apart by what comes before them. Apps can pass a real parser instead (see `editor.zx`).
const std = @import("std");
const Token = @import("sql_token").Token;
const Kind = @import("sql_token").Kind;

pub const keywords: std.StaticStringMapWithEql(void, std.ascii.eqlIgnoreCase) = .initComptime(blk: {
    const words = [_][]const u8{
        "add",       "all",        "alter",     "analyze", "and",       "as",          "asc",       "begin",      "between",
        "by",        "cascade",    "case",      "check",   "column",    "commit",      "conflict",  "constraint", "create",
        "cross",     "default",    "delete",    "desc",    "describe",  "distinct",    "do",        "drop",       "else",
        "end",       "except",     "exists",    "explain", "false",     "foreign",     "from",      "full",       "group",
        "having",    "if",         "ilike",     "in",      "index",     "inner",       "insert",    "intersect",  "into",
        "is",        "join",       "key",       "left",    "like",      "limit",       "not",       "nothing",    "null",
        "offset",    "on",         "or",        "order",   "outer",     "over",        "partition", "pragma",     "primary",
        "recursive", "references", "rename",    "replace", "returning", "right",       "rollback",  "select",     "set",
        "show",      "table",      "temporary", "then",    "to",        "transaction", "trigger",   "true",       "truncate",
        "union",     "unique",     "update",    "using",   "vacuum",    "values",      "view",      "when",       "where",
        "window",    "with",
    };
    var kvs: [words.len]struct { []const u8 } = undefined;
    for (words, &kvs) |w, *kv| kv.* = .{w};
    break :blk kvs;
});

pub fn isKeyword(word: []const u8) bool {
    return keywords.has(word);
}

// Keywords a table name follows.
const before_table = [_][]const u8{ "from", "join", "into", "update", "table", "references", "describe", "truncate" };

pub fn tokenize(gpa: std.mem.Allocator, src: []const u8) ![]const Token {
    var out: std.ArrayList(Token) = .empty;
    errdefer out.deinit(gpa);
    var expect_table = false;
    var i: usize = 0;
    while (i < src.len) {
        const start = i;
        const c = src[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        const rest = src[i..];
        const kind: Kind = if (std.mem.startsWith(u8, rest, "--")) kind: {
            i = std.mem.findScalarPos(u8, src, i, '\n') orelse src.len;
            break :kind .comment;
        } else if (std.mem.startsWith(u8, rest, "/*")) kind: {
            i = if (std.mem.findPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
            break :kind .comment;
        } else switch (c) {
            '\'' => kind: {
                i = if (std.mem.findScalarPos(u8, src, i + 1, c)) |e| e + 1 else src.len;
                break :kind .string;
            },
            '"', '`' => kind: {
                i = if (std.mem.findScalarPos(u8, src, i + 1, c)) |e| e + 1 else src.len;
                break :kind name(src, i, &expect_table);
            },
            '0'...'9' => kind: {
                while (i < src.len and (isIdent(src[i]) or src[i] == '.')) i += 1;
                break :kind .number;
            },
            '?', '$', ':', '@' => kind: {
                i += 1;
                while (i < src.len and isIdent(src[i])) i += 1;
                break :kind if (i - start == 1 and c != '?') .operator else .param;
            },
            '=', '<', '>', '!', '+', '-', '*', '/', '%', '|', '&', '^', '~' => kind: {
                i += 1;
                break :kind .operator;
            },
            else => kind: {
                if (!isIdent(c)) {
                    i += 1;
                    if (c != ',' and c != '.') expect_table = false;
                    continue;
                }
                while (i < src.len and isIdent(src[i])) i += 1;
                const word = src[start..i];
                if (!keywords.has(word)) break :kind name(src, i, &expect_table);
                // `CREATE TABLE IF NOT EXISTS t`: still waiting for the name.
                const filler = for ([_][]const u8{ "if", "not", "exists" }) |w| {
                    if (std.ascii.eqlIgnoreCase(w, word)) break true;
                } else false;
                if (!filler) expect_table = for (before_table) |w| {
                    if (std.ascii.eqlIgnoreCase(w, word)) break true;
                } else false;
                break :kind .keyword;
            },
        };
        try out.append(gpa, .{ .start = @intCast(start), .end = @intCast(i), .kind = kind });
    }
    return out.toOwnedSlice(gpa);
}

// What the name ending at `end` is.
fn name(src: []const u8, end: usize, expect_table: *bool) Kind {
    const after = std.mem.trimStart(u8, src[end..], " \t\r\n");
    if (expect_table.*) {
        // `schema.table`
        if (!std.mem.startsWith(u8, after, ".")) expect_table.* = false;
        return .table;
    }
    if (std.mem.startsWith(u8, after, "(")) return .function;
    if (std.mem.startsWith(u8, after, ".")) return .table;
    return .column;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}
