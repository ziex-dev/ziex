const std = @import("std");
const Allocator = std.mem.Allocator;
const Tag = std.zig.Token.Tag;

const Parse = @import("Parse.zig");
const Span = Parse.Span;
const elements = @import("Ast/elements.zig");

pub const Kind = enum {
    comment,
    keyword,
    // `true`, `null`
    literal,
    // `.name`
    constant,
    number,
    string,
    // The `\\` that starts a line of a multiline string.
    delimiter,
    // `\n`
    escape,
    type,
    function,
    // `@name`
    builtin,
    variable,
    parameter,
    property,
    label,
    operator,
    punctuation,
    tag,
    component,
    attribute,
};

pub const Token = struct {
    start: usize,
    end: usize,
    kind: Kind,

    fn lessThan(_: void, a: Token, b: Token) bool {
        return a.start < b.start;
    }
};

// Tokens of ZX source in order, without overlaps.
pub fn tokens(gpa: Allocator, source: []const u8) ![]Token {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const tree = try Parse.parse(arena, try arena.dupeSentinel(u8, source, 0), .zx);
    return gpa.dupe(Token, try treeTokens(arena, &tree));
}

pub fn treeTokens(arena: Allocator, tree: *const Parse) Allocator.Error![]Token {
    var highlighter: Highlighter = .{ .arena = arena, .tree = tree };
    for (tree.codes) |code| try highlighter.addCode(code);
    for (tree.elements) |element| try highlighter.addElement(element);
    for (tree.comments) |comment| try highlighter.addComments(comment);
    std.mem.sort(Token, highlighter.list.items, {}, Token.lessThan);
    return highlighter.list.items;
}

pub const HtmlOptions = struct {
    class_prefix: []const u8 = "",
};

// `source` as HTML, with a `<span class='keyword'>` around each token.
pub fn html(gpa: Allocator, source: []const u8, options: HtmlOptions) ![]u8 {
    const list = try tokens(gpa, source);
    defer gpa.free(list);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    var end: usize = 0;
    for (list) |token| {
        try writeEscaped(w, source[end..token.start]);
        try w.print("<span class='{s}{t}'>", .{ options.class_prefix, token.kind });
        try writeEscaped(w, source[token.start..token.end]);
        try w.writeAll("</span>");
        end = token.end;
    }
    try writeEscaped(w, source[end..]);
    return out.toOwnedSlice();
}

fn writeEscaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&#39;"),
        else => try w.writeByte(c),
    };
}

const Highlighter = struct {
    arena: Allocator,
    tree: *const Parse,
    list: std.ArrayList(Token) = .empty,

    fn add(h: *Highlighter, span: Span, kind: Kind) Allocator.Error!void {
        if (span.len() > 0) try h.list.append(h.arena, .{ .start = span.start, .end = span.end, .kind = kind });
    }

    // `width` bytes from `start`.
    fn addAt(h: *Highlighter, start: u32, width: u32, kind: Kind) Allocator.Error!void {
        try h.add(.{ .start = start, .end = start + width }, kind);
    }

    // `span` is whitespace and comments.
    fn addComments(h: *Highlighter, span: Span) Allocator.Error!void {
        var pos: usize = span.start;
        while (std.mem.findPos(u8, h.tree.source[0..span.end], pos, "//")) |start| {
            pos = std.mem.findScalarPos(u8, h.tree.source[0..span.end], start, '\n') orelse span.end;
            try h.add(.{ .start = @intCast(start), .end = @intCast(pos) }, .comment);
        }
    }

    fn addBraces(h: *Highlighter, braced: Parse.Braced) Allocator.Error!void {
        try h.addAt(braced.span.start, 1, .punctuation);
        const end = braced.code.span().end;
        try h.add(.{ .start = end, .end = braced.span.end }, .punctuation);
    }

    fn addElement(h: *Highlighter, element: *const Parse.Element) Allocator.Error!void {
        try h.addAt(element.span.start, 1, .punctuation);
        const name_kind: Kind = if (elements.isComponent(h.tree.text(element.name))) .component else .tag;
        try h.add(element.name, name_kind);
        for (element.attributes) |attribute| try h.addAttribute(attribute);
        if (element.is_tag_closed) {
            const width: u32 = if (element.kind == .self_closing) 2 else 1;
            try h.addAt(element.open_end - width, width, .punctuation);
        }
        if (element.close) |close| {
            try h.addAt(close.span.start, 2, .punctuation);
            try h.add(close.name, name_kind);
            if (std.mem.endsWith(u8, h.tree.text(close.span), ">")) try h.addAt(close.span.end - 1, 1, .punctuation);
        }
        for (element.children) |child| {
            if (child == .expr) try h.addBraces(child.expr);
        }
    }

    fn addAttribute(h: *Highlighter, attribute: Parse.Attribute) Allocator.Error!void {
        const value = attribute.value.span() orelse return h.addAttributeName(attribute);
        if (attribute.kind == .regular or attribute.kind == .builtin) {
            try h.addAttributeName(attribute);
            const equals = std.mem.findScalarPos(u8, h.tree.source, attribute.name.end, '=').?;
            try h.addAt(@intCast(equals), 1, .punctuation);
        }
        switch (attribute.value) {
            .none => unreachable,
            .string => try h.add(value, .string),
            .expr => |expr| try h.addBraces(expr),
            .template => |template| {
                try h.addAt(value.start, 1, .string);
                for (template.parts) |part| switch (part) {
                    .text => |text| try h.add(text, .string),
                    .expr => |expr| try h.addBraces(expr),
                };
                const is_closed = value.len() > 1 and h.tree.source[value.end - 1] == '`';
                if (is_closed) try h.addAt(value.end - 1, 1, .string);
            },
        }
    }

    fn addAttributeName(h: *Highlighter, attribute: Parse.Attribute) Allocator.Error!void {
        try h.add(attribute.name, if (attribute.kind == .builtin) .builtin else .attribute);
    }

    fn addCode(h: *Highlighter, code: *const Parse.Code) Allocator.Error!void {
        const tags = code.ast.tokens.items(.tag);
        var brackets: std.ArrayList(Tag) = .empty;
        var in_payload = false;
        var end = code.start;
        for (tags, 0..) |tag, i| {
            const index: std.zig.Ast.TokenIndex = @intCast(i);
            const span: Span = if (tag == .eof) .{ .start = code.span().end, .end = code.span().end } else code.tokenSpan(index);
            try h.addComments(.{ .start = end, .end = span.start });
            end = span.end;
            if (tag == .eof) break;
            if (code.blockAt(index)) |block| {
                try h.addAt(span.start, 1, .punctuation);
                const is_closed = span.end > block.element.span.end and h.tree.source[span.end - 1] == ')';
                if (is_closed) try h.addAt(span.end - 1, 1, .punctuation);
                continue;
            }

            const prev = if (i > 0) tags[i - 1] else .invalid;
            switch (tag) {
                .identifier => try h.add(span, identifierKind(h.tree.text(span), tags, i, in_payload, brackets.getLastOrNull())),
                .string_literal, .char_literal => try h.addString(span),
                .multiline_string_literal_line => {
                    try h.addAt(span.start, 2, .delimiter);
                    try h.add(.{ .start = span.start + 2, .end = span.end }, .string);
                },
                .pipe => {
                    const opens = !in_payload and switch (prev) {
                        .r_paren, .keyword_else, .keyword_catch, .keyword_errdefer, .equal_angle_bracket_right => true,
                        else => false,
                    };
                    try h.add(span, if (opens or in_payload) .punctuation else .operator);
                    in_payload = opens;
                },
                else => try h.add(span, tokenKind(tag)),
            }
            switch (tag) {
                .l_paren, .l_brace, .l_bracket => try brackets.append(h.arena, tag),
                .r_paren, .r_brace, .r_bracket => _ = brackets.pop(),
                else => {},
            }
        }
    }

    fn addString(h: *Highlighter, span: Span) Allocator.Error!void {
        var pos = span.start;
        while (pos < span.end) {
            const rest = h.tree.source[pos..span.end];
            const is_escape = rest[0] == '\\';
            const len: u32 = @intCast(if (is_escape) escapeLen(rest) else std.mem.findScalar(u8, rest, '\\') orelse rest.len);
            try h.addAt(pos, len, if (is_escape) .escape else .string);
            pos += len;
        }
    }
};

// `text` starts with a backslash.
fn escapeLen(text: []const u8) usize {
    const len = if (std.mem.startsWith(u8, text, "\\x"))
        4
    else if (std.mem.startsWith(u8, text, "\\u{"))
        (std.mem.findScalar(u8, text, '}') orelse return text.len) + 1
    else
        2;
    return @min(len, text.len);
}

fn identifierKind(name: []const u8, tags: []const Tag, i: usize, in_payload: bool, bracket: ?Tag) Kind {
    const before = if (i > 1) tags[i - 2] else .invalid;
    const prev = if (i > 0) tags[i - 1] else .invalid;
    const next = tags[i + 1];
    if (prev == .period) {
        const has_operand = switch (before) {
            .identifier, .r_paren, .r_bracket, .r_brace, .builtin, .string_literal, .question_mark, .period_asterisk => true,
            else => false,
        };
        if (next == .l_paren) return .function;
        if (!has_operand) return if (next == .equal) .property else .constant;
        return if (isTypeName(name)) .type else .property;
    }
    for ([_][]const u8{ "true", "false", "null", "undefined" }) |literal| {
        if (std.mem.eql(u8, name, literal)) return .literal;
    }
    if (std.zig.primitives.isPrimitive(name)) return .type;
    if (prev == .keyword_fn or next == .l_paren) return .function;
    if (in_payload) return .parameter;
    if (prev == .colon and (before == .keyword_break or before == .keyword_continue)) return .label;
    if (next == .colon) switch (tags[i + 2]) {
        .l_brace, .keyword_for, .keyword_while, .keyword_inline, .keyword_switch => return .label,
        else => if (prev != .keyword_const and prev != .keyword_var) return if (bracket == .l_paren) .parameter else .property,
    };
    return if (isTypeName(name)) .type else .variable;
}

// `Card` or `T`, not `MAX`.
fn isTypeName(name: []const u8) bool {
    if (!std.ascii.isUpper(name[0])) return false;
    return name.len == 1 or for (name) |c| {
        if (std.ascii.isLower(c)) break true;
    } else false;
}

fn tokenKind(tag: Tag) Kind {
    return switch (tag) {
        .doc_comment, .container_doc_comment => .comment,
        .number_literal => .number,
        .builtin => .builtin,
        .keyword_anyframe, .keyword_anytype => .type,
        .l_paren, .r_paren, .l_bracket, .r_bracket, .l_brace, .r_brace => .punctuation,
        .semicolon, .period, .comma, .colon, .equal_angle_bracket_right, .invalid => .punctuation,
        else => if (std.mem.startsWith(u8, @tagName(tag), "keyword_")) .keyword else .operator,
    };
}
