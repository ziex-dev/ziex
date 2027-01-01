const std = @import("std");
const lang = @import("lang");
const text = @import("../text.zig");

// ZLS's legend, in order (`@typeInfo(semantic_tokens.TokenType).enum.field_names`).
pub const TokenType = enum(u32) {
    namespace,
    type,
    class,
    @"enum",
    interface,
    @"struct",
    typeParameter,
    parameter,
    variable,
    property,
    enumMember,
    event,
    function,
    method,
    macro,
    keyword,
    modifier,
    comment,
    string,
    escapeSequence,
    number,
    regexp,
    operator,
    decorator,
    errorTag,
    builtin,
    label,
    keywordLiteral,
};

pub const Token = struct { start: usize, end: usize, kind: TokenType };

// Tokens of the Zig inside markup and of the comments there, for what ZLS leaves out.
pub fn markupTokens(arena: std.mem.Allocator, tree: *const lang.Parse) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    for (try lang.Highlight.treeTokens(arena, tree)) |token| {
        const code = tree.codeAt(@intCast(token.start));
        if (code == tree.root or (code == null and token.kind != .comment)) continue;
        const kind = tokenType(token.kind) orelse continue;
        try out.append(arena, .{ .start = token.start, .end = token.end, .kind = kind });
    }
    return out.items;
}

fn tokenType(kind: lang.Highlight.Kind) ?TokenType {
    return switch (kind) {
        .literal => .keywordLiteral,
        .constant => .enumMember,
        .escape => .escapeSequence,
        .delimiter => .string,
        .punctuation, .tag, .component, .attribute => null,
        inline else => |same| @field(TokenType, @tagName(same)),
    };
}

const Abs = struct { line: u32, char: u32, len: u32, kind: u32, mods: u32 };

// ZLS's encoded tokens with the markup tokens added, re-encoded (LSP relative form).
pub fn merge(arena: std.mem.Allocator, tree: *const lang.Parse, zls: []const u32, encoding: text.Encoding) ![]u32 {
    var all: std.ArrayList(Abs) = .empty;
    var line: u32 = 0;
    var char: u32 = 0;
    var i: usize = 0;
    while (i + 5 <= zls.len) : (i += 5) {
        line += zls[i];
        char = if (zls[i] == 0) char + zls[i + 1] else zls[i + 1];
        try all.append(arena, .{ .line = line, .char = char, .len = zls[i + 2], .kind = zls[i + 3], .mods = zls[i + 4] });
    }
    const from_zls = all.items.len;

    for (try markupTokens(arena, tree)) |t| {
        const a = text.offsetToPosition(tree.source, t.start, encoding);
        const b = text.offsetToPosition(tree.source, t.end, encoding);
        if (b.line != a.line or b.character <= a.character) continue;
        const tok: Abs = .{ .line = a.line, .char = a.character, .len = b.character - a.character, .kind = @backingInt(t.kind), .mods = 0 };
        const overlaps = for (all.items[0..from_zls]) |z| {
            if (z.line == tok.line and z.char < tok.char + tok.len and tok.char < z.char + z.len) break true;
        } else false;
        if (!overlaps) try all.append(arena, tok);
    }

    std.mem.sort(Abs, all.items, {}, struct {
        fn less(_: void, x: Abs, y: Abs) bool {
            return if (x.line != y.line) x.line < y.line else x.char < y.char;
        }
    }.less);

    const out = try arena.alloc(u32, all.items.len * 5);
    var prev_line: u32 = 0;
    var prev_char: u32 = 0;
    for (all.items, 0..) |t, n| {
        out[n * 5] = t.line - prev_line;
        out[n * 5 + 1] = if (t.line == prev_line) t.char - prev_char else t.char;
        out[n * 5 + 2] = t.len;
        out[n * 5 + 3] = t.kind;
        out[n * 5 + 4] = t.mods;
        prev_line = t.line;
        prev_char = t.char;
    }
    return out;
}
