const std = @import("std");
const Ast = std.zig.Ast;

// A byte range of the file.
pub const Span = struct {
    start: u32,
    end: u32,

    pub fn len(span: Span) u32 {
        return span.end - span.start;
    }

    pub fn contains(span: Span, offset: u32) bool {
        return span.start <= offset and offset < span.end;
    }

    // Like `contains`, but a cursor right behind the last byte counts too.
    pub fn touches(span: Span, offset: u32) bool {
        return span.start <= offset and offset <= span.end;
    }
};

// Zig with its markup set apart: `ast` sees every block as one identifier of the same
// length, so offsets and lines in `ast` match `source`.
pub const Code = struct {
    // Where `source` starts in the file.
    start: u32,
    source: []const u8,
    ast: Ast,
    blocks: []const Block,

    pub const placeholder = '_';

    pub fn span(code: *const Code) Span {
        return .{ .start = code.start, .end = code.start + @as(u32, @intCast(code.source.len)) };
    }

    pub fn text(code: *const Code, range: Span) []const u8 {
        return code.source[range.start - code.start .. range.end - code.start];
    }

    // The expression of an embedded `{…}`, or null when it has syntax errors.
    pub fn expr(code: *const Code) ?Ast.Node.Index {
        if (code.ast.errors.len > 0) return null;
        return code.ast.nodeData(.root).node;
    }

    // The expression without the whitespace and comments around it.
    pub fn exprSpan(code: *const Code) Span {
        const node = code.expr() orelse {
            const trimmed = std.mem.trimStart(u8, code.source, &std.ascii.whitespace);
            const start = code.span().end - @as(u32, @intCast(trimmed.len));
            return .{ .start = start, .end = start + @as(u32, @intCast(std.mem.trimEnd(u8, trimmed, &std.ascii.whitespace).len)) };
        };
        return code.nodeSpan(node);
    }

    pub fn nodeSpan(code: *const Code, node: Ast.Node.Index) Span {
        return .{
            .start = code.tokenSpan(code.ast.firstToken(node)).start,
            .end = code.tokenSpan(code.ast.lastToken(node)).end,
        };
    }

    pub fn nodeText(code: *const Code, node: Ast.Node.Index) []const u8 {
        return code.text(code.nodeSpan(node));
    }

    pub fn tokenSpan(code: *const Code, token: Ast.TokenIndex) Span {
        if (code.blockAt(token)) |block| return block.span;
        const start = code.start + code.ast.tokenStart(token);
        return .{ .start = start, .end = start + @as(u32, @intCast(code.ast.tokenSlice(token).len)) };
    }

    // `|a, *b|` for the token right after its first pipe.
    pub fn payloadSpan(code: *const Code, first: Ast.TokenIndex) Span {
        var last = first;
        while (code.ast.tokenTag(last) != .pipe) last += 1;
        return .{ .start = code.tokenSpan(first - 1).start, .end = code.tokenSpan(last).end };
    }

    // The patterns of a switch case, with its `inline`.
    pub fn caseSpan(code: *const Code, case: Ast.full.SwitchCase) Span {
        const first = case.inline_token orelse if (case.ast.values.len > 0) code.ast.firstToken(case.ast.values[0]) else case.ast.arrow_token - 1;
        const last = if (case.ast.values.len > 0) code.ast.lastToken(case.ast.values[case.ast.values.len - 1]) else case.ast.arrow_token - 1;
        return .{ .start = code.tokenSpan(first).start, .end = code.tokenSpan(last).end };
    }

    pub fn blockAt(code: *const Code, token: Ast.TokenIndex) ?*const Block {
        if (code.ast.tokenTag(token) != .identifier) return null;
        const start = code.start + code.ast.tokenStart(token);
        const i = std.sort.binarySearch(Block, code.blocks, start, Block.orderStart) orelse return null;
        return &code.blocks[i];
    }

    // The markup that `node` is, if it is nothing else.
    pub fn blockOf(code: *const Code, node: Ast.Node.Index) ?*const Block {
        if (code.ast.nodeTag(node) != .identifier) return null;
        return code.blockAt(code.ast.nodeMainToken(node));
    }

    pub fn hasBlockIn(code: *const Code, range: Span) bool {
        for (code.blocks) |block| {
            if (range.contains(block.span.start)) return true;
        }
        return false;
    }
};

// `(<element>)`
pub const Block = struct {
    span: Span,
    element: *const Element,

    fn orderStart(start: u32, block: Block) std.math.Order {
        return std.math.order(start, block.element.span.start);
    }
};

pub const Element = struct {
    kind: Kind,
    span: Span,
    // Empty for a fragment.
    name: Span,
    attributes: []const Attribute,
    children: []const Child,
    // End of the opening tag.
    open_end: u32,
    // Whether the opening tag has its `>`.
    is_tag_closed: bool,
    // Null when self-closing or unclosed.
    close: ?Close,

    pub const Kind = enum { element, self_closing, fragment };

    pub const Close = struct {
        span: Span,
        name: Span,
    };

    // The opening tag, or all of a self-closing element.
    pub fn openTag(element: *const Element) Span {
        return .{ .start = element.span.start, .end = element.open_end };
    }

    // What lies between the opening and the closing tag.
    pub fn content(element: *const Element) Span {
        return .{
            .start = element.open_end,
            .end = if (element.close) |close| close.span.start else element.span.end,
        };
    }
};

pub const Child = union(enum) {
    element: *const Element,
    expr: Braced,
    // Text up to the end of its line.
    text: Span,
    // `// …`, with the whitespace before it.
    comment: Span,

    pub fn span(child: Child) Span {
        return switch (child) {
            .element => |element| element.span,
            .expr => |expr| expr.span,
            .text, .comment => |range| range,
        };
    }
};

pub const Attribute = struct {
    kind: Kind,
    span: Span,
    // The identifier of a shorthand; empty for a spread.
    name: Span,
    // Always an expression for shorthands and spreads.
    value: Value,

    pub const Kind = enum {
        // `name`, `name=value`
        regular,
        // `@name`, `@name=value`
        builtin,
        // `{name}`
        shorthand,
        // `@{name}`
        builtin_shorthand,
        // `{..expr}`
        spread,

        pub fn isBuiltin(kind: Kind) bool {
            return kind == .builtin or kind == .builtin_shorthand;
        }
    };

    pub const Value = union(enum) {
        none,
        // With its quotes.
        string: Span,
        template: Template,
        expr: Braced,

        pub fn span(value: Value) ?Span {
            return switch (value) {
                .none => null,
                .string => |range| range,
                .template => |template| template.span,
                .expr => |expr| expr.span,
            };
        }
    };
};

// `{code}`; the span includes the braces.
pub const Braced = struct {
    span: Span,
    code: *const Code,
};

// `` `text {code}` ``
pub const Template = struct {
    span: Span,
    parts: []const Part,

    pub const Part = union(enum) {
        text: Span,
        expr: Braced,
    };
};
