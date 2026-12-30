const Parse = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Tokenizer = std.zig.Tokenizer;

const Markdown = @import("Markdown.zig");
const tree = @import("Parse/tree.zig");

pub const Span = tree.Span;
pub const Code = tree.Code;
pub const Block = tree.Block;
pub const Element = tree.Element;
pub const Child = tree.Child;
pub const Attribute = tree.Attribute;
pub const Braced = tree.Braced;
pub const Template = tree.Template;

lang: Language,
// The ZX that was parsed; generated from the document for Markdown.
source: [:0]const u8,
root: *const Code,
// Every piece of Zig, `root` first, then in source order.
codes: []const *const Code,
// Every element, in source order.
elements: []const *const Element,
// Comments inside markup; those inside Zig are left to its tokenizer.
comments: []const Span,
errors: []const Error,
line_starts: []const u32,
arena: std.heap.ArenaAllocator.State,

pub const Language = enum { zx, mdzx, md };

pub const Error = struct {
    span: Span,
    message: []const u8,
};

pub const Position = struct { line: u32, column: u32 };

pub fn parse(gpa: Allocator, source: [:0]const u8, lang: Language) !Parse {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const zx = switch (lang) {
        .zx => source,
        .mdzx, .md => try markdownToZx(arena, source, lang),
    };

    var parser: Parser = .{ .arena = arena, .source = zx, .end = @intCast(zx.len) };
    const root = try parser.code(0, .zig);

    var line_starts: std.ArrayList(u32) = .empty;
    try line_starts.append(arena, 0);
    for (zx, 1..) |c, next| {
        if (c == '\n') try line_starts.append(arena, @intCast(next));
    }

    return .{
        .lang = lang,
        .source = zx,
        .root = root,
        .codes = parser.codes.items,
        .elements = parser.elements.items,
        .comments = parser.comments.items,
        .errors = parser.errors.items,
        .line_starts = line_starts.items,
        .arena = arena_instance.state,
    };
}

// One element outside of any Zig, as Markdown has them.
pub const Markup = struct {
    element: *const Element,
    elements: []const *const Element,
    codes: []const *const Code,
    errors: []const Error,
};

// The element at `start`, which has to be closed before `end`.
pub fn parseMarkup(arena: Allocator, source: [:0]const u8, start: u32, end: u32) !Markup {
    var parser: Parser = .{ .arena = arena, .source = source, .pos = start, .end = end, .in_block = true };
    const element = try parser.element();
    return .{
        .element = element,
        .elements = parser.elements.items,
        .codes = parser.codes.items,
        .errors = parser.errors.items,
    };
}

pub fn deinit(self: *Parse, gpa: Allocator) void {
    self.arena.promote(gpa).deinit();
    self.* = undefined;
}

fn markdownToZx(arena: Allocator, source: []const u8, lang: Language) ![:0]const u8 {
    const zx = Markdown.transpileWithOptions(arena, source, .{ .pure_md = lang == .md }) catch |err| {
        switch (err) {
            error.UserDeclaredRender => std.log.err("MDZX/MD files must not declare `render`; the markdown body becomes `render`", .{}),
            error.PureMdEmbed => std.log.err("Pure `.md` files cannot embed ZX components or `{{...}}` expressions; use `.mdzx` instead", .{}),
            else => {},
        }
        return err;
    };
    return arena.dupeSentinel(u8, zx, 0);
}

pub fn text(self: *const Parse, span: Span) []const u8 {
    return self.source[span.start..span.end];
}

// Zero-based line and byte column.
pub fn position(self: *const Parse, offset: u32) Position {
    const line = std.sort.upperBound(u32, self.line_starts, offset, orderOffset) - 1;
    return .{ .line = @intCast(line), .column = offset - self.line_starts[line] };
}

// The innermost element around `offset`, its end included.
pub fn elementAt(self: *const Parse, offset: u32) ?*const Element {
    var i = self.elements.len;
    while (i > 0) {
        i -= 1;
        if (self.elements[i].span.touches(offset)) return self.elements[i];
    }
    return null;
}

// The innermost Zig around `offset`; between markup and Zig, the markup's side wins.
pub fn codeAt(self: *const Parse, offset: u32) ?*const Code {
    var i = self.codes.len;
    while (i > 0) {
        i -= 1;
        const code = self.codes[i];
        if (!code.span().touches(offset)) continue;
        for (code.blocks) |block| {
            if (block.span.contains(offset)) return null;
        }
        return code;
    }
    return null;
}

const Parser = struct {
    arena: Allocator,
    source: [:0]const u8,
    pos: u32 = 0,
    // Where the current block has to be closed at the latest.
    end: u32,
    in_block: bool = false,
    // Names of the open elements of the current block, `""` for a fragment.
    open: std.ArrayList([]const u8) = .empty,
    codes: std.ArrayList(*const Code) = .empty,
    elements: std.ArrayList(*const Element) = .empty,
    comments: std.ArrayList(Span) = .empty,
    errors: std.ArrayList(Error) = .empty,

    const AllocError = Allocator.Error;

    // Zig from `start` up to the end of the file (`.zig`) or an unmatched `}` (`.zon`,
    // the mode in which std parses a lone expression). Leaves `pos` there.
    fn code(p: *Parser, start: u32, mode: std.zig.Ast.Mode) AllocError!*const Code {
        const result = try p.arena.create(Code);
        try p.codes.append(p.arena, result);
        const known_errors = p.errors.items.len;

        var blocks: std.ArrayList(Block) = .empty;
        var tokenizer: Tokenizer = .init(p.source);
        if (start > 0) tokenizer.index = start;
        var depth: u32 = 0;
        while (true) {
            const token = tokenizer.next();
            p.pos = @intCast(@min(token.loc.start, p.end));
            if (token.tag == .eof or p.pos == p.end) break;
            switch (token.tag) {
                .l_brace => depth += 1,
                .r_brace => {
                    if (depth == 0 and mode == .zon) break;
                    depth -|= 1;
                },
                .l_paren => {
                    // `(<` is never valid Zig.
                    var ahead = tokenizer;
                    if (p.source[ahead.next().loc.start] != '<') continue;
                    try blocks.append(p.arena, try p.block());
                    tokenizer.index = p.pos;
                },
                else => {},
            }
        }

        const zig = try p.arena.dupeSentinel(u8, p.source[start..p.pos], 0);
        for (blocks.items) |b| {
            const masked = zig[b.span.start - start .. b.span.end - start];
            for (masked) |*c| {
                if (c.* != '\n') c.* = ' ';
            }
            // Not at the parenthesis, which may follow a word: `return(<p />)`.
            zig[b.element.span.start - start] = Code.placeholder;
        }

        result.* = .{
            .start = start,
            .source = p.source[start..p.pos],
            .ast = try .parse(p.arena, zig, .{ .mode = mode }),
            .blocks = blocks.items,
        };
        // Broken markup leaves holes in the Zig around it, so its errors go first.
        if (p.errors.items.len == known_errors) try p.zigErrors(result);
        return result;
    }

    fn zigErrors(p: *Parser, zig: *const Code) AllocError!void {
        const ast = &zig.ast;
        for (ast.errors) |parse_error| {
            if (parse_error.is_note) continue;
            var message: std.Io.Writer.Allocating = .init(p.arena);
            ast.renderError(parse_error, &message.writer) catch return error.OutOfMemory;

            const start = zig.start + ast.tokenStart(parse_error.token) + ast.errorOffset(parse_error);
            const len = if (parse_error.token_is_prev) 0 else ast.tokenSlice(parse_error.token).len;
            try p.errors.append(p.arena, .{
                .span = .{ .start = start, .end = start + @as(u32, @intCast(len)) },
                .message = message.written(),
            });
        }
    }

    fn block(p: *Parser) AllocError!Block {
        const outer_open = p.open;
        p.open = .empty;
        defer p.open = outer_open;

        if (p.in_block) return p.blockUntilEnd();
        p.in_block = true;
        defer p.in_block = false;

        const start = p.pos;
        const known = .{ p.codes.items.len, p.elements.items.len, p.comments.items.len, p.errors.items.len };
        const whole = try p.blockUntilEnd();
        if (p.pos < p.end or p.errors.items.len == known[3]) return whole;

        // An unclosed tag swallowed the rest of the file: give up at the end of the
        // enclosing declaration instead, so that what follows still parses.
        const decl_end = std.mem.findPos(u8, p.source, start, "\n}") orelse return whole;
        p.codes.shrinkRetainingCapacity(known[0]);
        p.elements.shrinkRetainingCapacity(known[1]);
        p.comments.shrinkRetainingCapacity(known[2]);
        p.errors.shrinkRetainingCapacity(known[3]);
        p.open = .empty;
        p.pos = start;
        const file_end = p.end;
        p.end = @intCast(decl_end);
        defer p.end = file_end;
        return p.blockUntilEnd();
    }

    fn blockUntilEnd(p: *Parser) AllocError!Block {
        const start = p.pos;
        p.pos += 1;
        try p.skipTrivia();
        const root = try p.element();
        try p.skipTrivia();
        if (p.peek() == ')') {
            p.pos += 1;
        } else if (p.pos < p.end) {
            try p.fail(p.here(), "expected ')' after markup", .{});
        }
        return .{ .span = p.since(start), .element = root };
    }

    fn element(p: *Parser) AllocError!*const Element {
        const result = try p.arena.create(Element);
        try p.elements.append(p.arena, result);

        const start = p.pos;
        p.pos += 1;
        try p.skipTrivia();
        const name = p.tagName();
        result.* = .{
            .kind = if (name.len() > 0) .element else .fragment,
            .span = undefined,
            .name = name,
            .attributes = &.{},
            .children = &.{},
            .open_end = undefined,
            .is_tag_closed = false,
            .close = null,
        };
        defer result.span = p.since(start);

        if (name.len() == 0 and p.peek() != '>') {
            result.open_end = p.pos;
            try p.fail(p.since(start), "expected a tag name after '<'", .{});
            return result;
        }

        var parts = std.mem.splitScalar(u8, p.textOf(name), '.');
        while (parts.next()) |part| {
            if (name.len() == 0 or isIdentifierStart(part)) continue;
            try p.fail(name, "invalid tag name '{s}'", .{p.textOf(name)});
            break;
        }

        result.attributes = try p.attributes();
        if (p.startsWith("/>")) {
            p.pos += 2;
            result.kind = .self_closing;
            result.is_tag_closed = true;
        } else if (p.peek() == '>') {
            p.pos += 1;
            result.is_tag_closed = true;
        } else {
            try p.fail(p.here(), "expected '>' to end '<{s}'", .{p.textOf(name)});
        }
        result.open_end = p.pos;
        if (result.kind == .self_closing) return result;

        const known_errors = p.errors.items.len;
        try p.open.append(p.arena, p.textOf(name));
        defer _ = p.open.pop();
        result.children = try p.children();
        result.close = try p.closeTag(p.textOf(name));

        if (result.close == null) {
            // Everything after an unclosed tag was read as its text.
            if (p.pos == p.end) p.errors.shrinkRetainingCapacity(known_errors);
            try p.fail(if (name.len() > 0) name else .{ .start = start, .end = result.open_end }, "'<{s}>' is never closed", .{p.textOf(name)});
        }
        return result;
    }

    // Consumes `</name>`, unless it closes an element further out.
    fn closeTag(p: *Parser, name: []const u8) AllocError!?Element.Close {
        if (p.pos >= p.end) return null;
        const start = p.pos;
        p.pos += 2;
        try p.skipTrivia();
        const close_name = p.tagName();
        const found = p.textOf(close_name);
        if (!std.mem.eql(u8, found, name)) {
            for (p.open.items[0 .. p.open.items.len - 1]) |outer| {
                if (!std.mem.eql(u8, found, outer)) continue;
                p.pos = start;
                return null;
            }
            try p.fail(.{ .start = start, .end = p.pos }, "expected '</{s}>', found '</{s}>'", .{ name, found });
        }
        try p.skipTrivia();
        if (p.peek() == '>') {
            p.pos += 1;
        } else {
            try p.fail(p.here(), "expected '>' to end '</{s}'", .{found});
        }
        return .{ .span = p.since(start), .name = close_name };
    }

    fn children(p: *Parser) AllocError![]const Child {
        var list: std.ArrayList(Child) = .empty;
        while (p.pos < p.end) {
            switch (p.source[p.pos]) {
                '<' => {
                    if (p.startsWith("</")) break;
                    try list.append(p.arena, .{ .element = try p.element() });
                },
                '{' => try list.append(p.arena, .{ .expr = try p.braced() }),
                '\n' => p.pos += 1,
                '}', '>' => {
                    try p.fail(p.here(), "unexpected '{c}' in markup; write it as {{\"{c}\"}}", .{ p.source[p.pos], p.source[p.pos] });
                    p.pos += 1;
                },
                else => {
                    const start = p.pos;
                    const line = p.source[start..p.lineEnd()];
                    if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, &std.ascii.whitespace), "//")) {
                        p.pos += @intCast(line.len);
                        try p.comments.append(p.arena, p.since(start));
                        try list.append(p.arena, .{ .comment = p.since(start) });
                        continue;
                    }
                    p.pos += @intCast(std.mem.findAny(u8, line, "<>{}") orelse line.len);
                    try list.append(p.arena, .{ .text = p.since(start) });
                },
            }
        }
        return list.items;
    }

    fn attributes(p: *Parser) AllocError![]const Attribute {
        var list: std.ArrayList(Attribute) = .empty;
        while (true) {
            try p.skipTrivia();
            if (p.pos >= p.end or p.startsWith("/>")) break;
            switch (p.source[p.pos]) {
                '>', '<', ')' => break,
                '{' => if (try p.bracedAttribute(p.pos)) |a| try list.append(p.arena, a),
                '@' => {
                    const start = p.pos;
                    p.pos += 1;
                    if (p.peek() == '{') {
                        if (try p.bracedAttribute(start)) |a| try list.append(p.arena, a);
                    } else {
                        const name = p.scan(isIdentifierChar);
                        if (!isIdentifierStart(p.textOf(name))) try p.fail(p.since(start), "expected an attribute name after '@'", .{});
                        try list.append(p.arena, try p.namedAttribute(start, .builtin));
                    }
                },
                'a'...'z', 'A'...'Z', '_', ':' => {
                    const start = p.pos;
                    _ = p.scan(isAttributeNameChar);
                    try list.append(p.arena, try p.namedAttribute(start, .regular));
                },
                else => |c| {
                    try p.fail(p.here(), "unexpected '{c}' in a tag", .{c});
                    p.pos += 1;
                },
            }
        }
        return list.items;
    }

    fn namedAttribute(p: *Parser, start: u32, kind: Attribute.Kind) AllocError!Attribute {
        const name = p.since(start);
        try p.skipTrivia();
        if (p.peek() != '=') return .{ .kind = kind, .span = name, .name = name, .value = .none };
        p.pos += 1;
        try p.skipTrivia();
        const value: Attribute.Value = switch (p.peek()) {
            '{' => .{ .expr = try p.braced() },
            '"', '\'' => .{ .string = try p.string() },
            '`' => .{ .template = try p.template() },
            else => value: {
                try p.fail(p.here(), "expected a value for '{s}'", .{p.textOf(name)});
                break :value .none;
            },
        };
        return .{ .kind = kind, .span = p.since(start), .name = name, .value = value };
    }

    // `{name}`, `@{name}` or `{..expr}`, with `pos` at the brace.
    fn bracedAttribute(p: *Parser, start: u32) AllocError!?Attribute {
        const is_builtin = p.source[start] == '@';
        const brace = p.pos;
        p.pos += 1;
        try p.skipTrivia();
        const is_spread = !is_builtin and p.startsWith("..");
        p.pos = if (is_spread) p.pos + 2 else brace + 1;

        const expr = try p.bracedFrom(brace);
        const attribute: Attribute = .{
            .kind = if (is_spread) .spread else if (is_builtin) .builtin_shorthand else .shorthand,
            .span = p.since(start),
            .name = if (is_spread) .{ .start = start, .end = start } else expr.code.exprSpan(),
            .value = .{ .expr = expr },
        };
        if (is_spread) return attribute;

        const node = expr.code.expr() orelse return null;
        if (expr.code.ast.nodeTag(node) == .identifier and expr.code.blockOf(node) == null) return attribute;
        try p.fail(expr.span, "expected '{{name}}' or '{{..expr}}'", .{});
        return null;
    }

    fn braced(p: *Parser) AllocError!Braced {
        const start = p.pos;
        p.pos += 1;
        return p.bracedFrom(start);
    }

    fn bracedFrom(p: *Parser, brace: u32) AllocError!Braced {
        const zig = try p.code(p.pos, .zon);
        if (p.peek() == '}') {
            p.pos += 1;
        } else {
            try p.fail(.{ .start = brace, .end = brace + 1 }, "'{{' is never closed", .{});
        }
        return .{ .span = p.since(brace), .code = zig };
    }

    fn string(p: *Parser) AllocError!Span {
        const start = p.pos;
        const quote = p.source[start];
        if (std.mem.findScalarPos(u8, p.source[0..p.end], start + 1, quote)) |close| {
            p.pos = @intCast(close + 1);
        } else {
            p.pos = p.lineEnd();
            try p.fail(p.since(start), "string is never closed", .{});
        }
        return p.since(start);
    }

    fn template(p: *Parser) AllocError!Template {
        const start = p.pos;
        p.pos += 1;
        var parts: std.ArrayList(Template.Part) = .empty;
        while (p.pos < p.end) {
            switch (p.source[p.pos]) {
                '`' => {
                    p.pos += 1;
                    return .{ .span = p.since(start), .parts = parts.items };
                },
                '{' => try parts.append(p.arena, .{ .expr = try p.braced() }),
                else => {
                    const content = p.pos;
                    p.pos = @intCast(std.mem.findAnyPos(u8, p.source[0..p.end], content, "`{") orelse p.end);
                    try parts.append(p.arena, .{ .text = p.since(content) });
                },
            }
        }
        try p.fail(.{ .start = start, .end = start + 1 }, "template string is never closed", .{});
        return .{ .span = p.since(start), .parts = parts.items };
    }

    fn tagName(p: *Parser) Span {
        if (!isIdentifierStart(p.source[p.pos..p.end])) return .{ .start = p.pos, .end = p.pos };
        return p.scan(isTagNameChar);
    }

    fn scan(p: *Parser, comptime accepts: fn (u8) bool) Span {
        const start = p.pos;
        while (p.pos < p.end and accepts(p.source[p.pos])) p.pos += 1;
        return p.since(start);
    }

    fn skipTrivia(p: *Parser) AllocError!void {
        while (p.pos < p.end) {
            if (std.ascii.isWhitespace(p.source[p.pos])) {
                p.pos += 1;
            } else if (p.startsWith("//")) {
                const start = p.pos;
                p.pos = p.lineEnd();
                try p.comments.append(p.arena, p.since(start));
            } else return;
        }
    }

    fn lineEnd(p: *const Parser) u32 {
        return @intCast(std.mem.findScalarPos(u8, p.source[0..p.end], p.pos, '\n') orelse p.end);
    }

    fn peek(p: *const Parser) u8 {
        return if (p.pos < p.end) p.source[p.pos] else 0;
    }

    fn startsWith(p: *const Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.source[p.pos..p.end], prefix);
    }

    fn since(p: *const Parser, start: u32) Span {
        return .{ .start = start, .end = p.pos };
    }

    fn here(p: *const Parser) Span {
        return .{ .start = p.pos, .end = @min(p.pos + 1, p.end) };
    }

    fn textOf(p: *const Parser, span: Span) []const u8 {
        return p.source[span.start..span.end];
    }

    fn fail(p: *Parser, span: Span, comptime fmt: []const u8, args: anytype) AllocError!void {
        try p.errors.append(p.arena, .{ .span = span, .message = try p.arena.print(fmt, args) });
    }
};

fn isIdentifierStart(name: []const u8) bool {
    return name.len > 0 and (std.ascii.isAlphabetic(name[0]) or name[0] == '_');
}

fn isIdentifierChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn isTagNameChar(c: u8) bool {
    return isIdentifierChar(c) or c == '-' or c == '.';
}

fn isAttributeNameChar(c: u8) bool {
    return isTagNameChar(c) or c == ':';
}

fn orderOffset(offset: u32, line_start: u32) std.math.Order {
    return std.math.order(offset, line_start);
}
