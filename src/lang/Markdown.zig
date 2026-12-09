/// MDZX / MD → ZX transpile.
///
/// Uses the official tree-sitter-markdown dual-grammar model:
/// 1. Parse blocks with `mdzx` (opaque `inline` leaves)
/// 2. Re-parse each `inline` range with `mdzx_inline` via included ranges
///
/// A file is a struct: the frontmatter is its body and the markdown becomes
/// its one generated method, `render`. The body sees the file's fields as
/// constants. With fields, or with components in the body, it is
/// `render(self, allocator)`; otherwise `render(self)`, built at comptime.
const Markdown = @This();

const std = @import("std");
const ts = @import("tree_sitter");
const mdzx = @import("tree_sitter_mdzx");
const zx_grammar = @import("tree_sitter_zx");

const Writer = std.ArrayList(u8);

/// Tree-sitter node kinds used by the MDZX block + inline grammars.
pub const NodeKind = enum {
    // Document / frontmatter
    source_file,
    frontmatter,
    frontmatter_delimiter,
    frontmatter_body,

    // Blocks
    atx_heading,
    paragraph,
    thematic_break,
    fenced_code_block,
    indented_code_block,
    block_quote,
    list,
    list_item,
    link_reference_definition,
    pipe_table,
    pipe_table_header,
    pipe_table_row,
    pipe_table_delimiter_row,
    mdzx_component,
    @"inline",

    // Heading markers
    atx_h1_marker,
    atx_h2_marker,
    atx_h3_marker,
    atx_h4_marker,
    atx_h5_marker,
    atx_h6_marker,

    // Code fence
    info_string,
    language,
    code_fence_content,

    // Quotes / lists
    block_quote_marker,
    list_marker_dot,
    list_marker_parenthesis,
    list_marker_plus,
    list_marker_minus,
    list_marker_star,
    task_list_marker_checked,
    task_list_marker_unchecked,

    // Inline
    code_span,
    code_span_delimiter,
    code_span_content,
    emphasis,
    emphasis_content,
    strong_emphasis,
    strong_emphasis_content,
    bold_italic,
    bold_italic_content,
    strikethrough,
    strikethrough_content,
    inline_link,
    full_reference_link,
    image,
    autolink,
    backslash_escape,
    heading_id,
    inline_zx_element,
    link_text,
    link_destination,
    uri,
    text,
    whitespace,
    soft_line_break,

    /// Anonymous / unrecognized node kind
    anon,

    fn fromString(s: []const u8) NodeKind {
        return std.meta.stringToEnum(NodeKind, s) orelse .anon;
    }

    pub fn fromNode(node: ?ts.Node) NodeKind {
        if (node == null) return .anon;
        return fromString(node.?.kind());
    }

    fn isBlock(self: NodeKind) bool {
        return switch (self) {
            .atx_heading,
            .paragraph,
            .thematic_break,
            .fenced_code_block,
            .indented_code_block,
            .block_quote,
            .list,
            .pipe_table,
            .mdzx_component,
            .link_reference_definition,
            => true,
            else => false,
        };
    }

    fn isZxEmbed(self: NodeKind) bool {
        return self == .mdzx_component;
    }

    fn isListMarker(self: NodeKind) bool {
        return switch (self) {
            .list_marker_dot,
            .list_marker_parenthesis,
            .list_marker_plus,
            .list_marker_minus,
            .list_marker_star,
            => true,
            else => false,
        };
    }

    fn isOrderedListMarker(self: NodeKind) bool {
        return self == .list_marker_dot or self == .list_marker_parenthesis;
    }

    fn headingLevel(self: NodeKind) ?u8 {
        return switch (self) {
            .atx_h1_marker => 1,
            .atx_h2_marker => 2,
            .atx_h3_marker => 3,
            .atx_h4_marker => 4,
            .atx_h5_marker => 5,
            .atx_h6_marker => 6,
            else => null,
        };
    }
};

pub const TranspileOptions = struct {
    /// Pure markdown (`.md`): ZX embeds are forbidden and inline `{...}` / `<...>` stay text.
    pure_md: bool = false,
};

pub const TranspileError = error{
    UserDeclaredRender,
    PureMdEmbed,
    LoadingLang,
    ParseError,
    OutOfMemory,
};

/// Combined MDZX parse: block tree + per-`inline` trees.
const Parsed = struct {
    allocator: std.mem.Allocator,
    block: *ts.Tree,
    inline_trees: std.ArrayList(*ts.Tree),
    inline_by_id: std.AutoHashMap(usize, usize),
    pure_md: bool = false,
    recorder: ?*Recorder = null,

    fn deinit(self: *Parsed) void {
        for (self.inline_trees.items) |t| t.destroy();
        self.inline_trees.deinit(self.allocator);
        self.inline_by_id.deinit();
        self.block.destroy();
    }

    fn inlineRoot(self: *const Parsed, block_inline: ts.Node) ?ts.Node {
        const idx = self.inline_by_id.get(@intFromPtr(block_inline.id)) orelse return null;
        return self.inline_trees.items[idx].rootNode();
    }
};

fn parseMdzx(allocator: std.mem.Allocator, source: []const u8) !Parsed {
    const block_parser = ts.Parser.create();
    defer block_parser.destroy();
    block_parser.setLanguage(ts.Language.fromRaw(mdzx.language())) catch return error.LoadingLang;
    const block = block_parser.parseString(source, null) orelse return error.ParseError;

    var parsed: Parsed = .{
        .allocator = allocator,
        .block = block,
        .inline_trees = .empty,
        .inline_by_id = .init(allocator),
    };
    errdefer parsed.deinit();

    const inline_parser = ts.Parser.create();
    defer inline_parser.destroy();
    inline_parser.setLanguage(ts.Language.fromRaw(mdzx.inlineLanguage())) catch return error.LoadingLang;

    var cursor = block.walk();
    defer cursor.destroy();

    outer: while (true) {
        const node = while (true) {
            const kind = NodeKind.fromNode(cursor.node());
            if (kind == .@"inline" or !cursor.gotoFirstChild()) {
                while (!cursor.gotoNextSibling()) {
                    if (!cursor.gotoParent()) break :outer;
                }
            }
            if (NodeKind.fromNode(cursor.node()) == .@"inline") break cursor.node();
        };

        var range = node.range();
        var ranges = std.ArrayList(ts.Range).empty;
        defer ranges.deinit(allocator);

        if (cursor.gotoFirstChild()) {
            while (true) {
                const child = cursor.node();
                if (child.isNamed()) {
                    const child_range = child.range();
                    try ranges.append(allocator, .{
                        .start_byte = range.start_byte,
                        .start_point = range.start_point,
                        .end_byte = child_range.start_byte,
                        .end_point = child_range.start_point,
                    });
                    range.start_byte = child_range.end_byte;
                    range.start_point = child_range.end_point;
                }
                if (!cursor.gotoNextSibling()) break;
            }
            _ = cursor.gotoParent();
        }
        try ranges.append(allocator, range);

        var filtered = std.ArrayList(ts.Range).empty;
        defer filtered.deinit(allocator);
        for (ranges.items) |r| {
            if (r.start_byte < r.end_byte) try filtered.append(allocator, r);
        }

        if (filtered.items.len > 0) {
            try inline_parser.setIncludedRanges(filtered.items);
            const inline_tree = inline_parser.parseString(source, null) orelse return error.ParseError;
            const idx = parsed.inline_trees.items.len;
            try parsed.inline_trees.append(allocator, inline_tree);
            try parsed.inline_by_id.put(@intFromPtr(node.id), idx);
        }

        while (!cursor.gotoNextSibling()) {
            if (!cursor.gotoParent()) break :outer;
        }
    }

    try inline_parser.setIncludedRanges(null);
    return parsed;
}

pub fn transpile(allocator: std.mem.Allocator, source: []const u8) anyerror![]const u8 {
    return transpileWithOptions(allocator, source, .{});
}

pub fn transpileWithOptions(
    allocator: std.mem.Allocator,
    source: []const u8,
    options: TranspileOptions,
) anyerror![]const u8 {
    return transpileImpl(allocator, source, options, null);
}

/// A run of source copied verbatim into the transpiled output.
pub const Segment = struct {
    src: u32,
    out: u32,
    len: u32,
};

/// Transpiled output with the source runs it copies verbatim (frontmatter and
/// ZX), so editor positions can move between the two.
pub const Mapped = struct {
    source: []const u8,
    segments: []const Segment,

    pub fn deinit(self: *Mapped, allocator: std.mem.Allocator) void {
        allocator.free(self.source);
        allocator.free(self.segments);
    }

    /// Output offset of source offset `src`; an end offset maps too.
    pub fn toOut(self: Mapped, src: usize) ?usize {
        for (self.segments) |seg| {
            if (src >= seg.src and src < seg.src + seg.len) return seg.out + (src - seg.src);
        }
        for (self.segments) |seg| {
            if (src == seg.src + seg.len) return seg.out + seg.len;
        }
        return null;
    }

    /// Source offset of output offset `out`; an end offset maps too.
    pub fn toSrc(self: Mapped, out: usize) ?usize {
        for (self.segments) |seg| {
            if (out >= seg.out and out < seg.out + seg.len) return seg.src + (out - seg.out);
        }
        for (self.segments) |seg| {
            if (out == seg.out + seg.len) return seg.src + seg.len;
        }
        return null;
    }
};

pub fn transpileMapped(allocator: std.mem.Allocator, source: []const u8, options: TranspileOptions) anyerror!Mapped {
    var recorder: Recorder = .{};
    defer recorder.chunks.deinit(allocator);
    defer recorder.starts.deinit(allocator);
    const out = try transpileImpl(allocator, source, options, &recorder);
    errdefer allocator.free(out);

    var segments = std.ArrayList(Segment).empty;
    errdefer segments.deinit(allocator);
    for (recorder.chunks.items) |c| {
        const base: u32 = switch (c.place) {
            .out => |o| o,
            .block => |b| recorder.starts.items[b.index] + b.offset,
        };
        const insert = if (c.place == .block and c.place.block.index == 0) recorder.insert else null;
        if (insert) |ins| {
            const off = c.place.block.offset;
            if (ins.at > off and ins.at < off + c.len) {
                const head = ins.at - off;
                try segments.append(allocator, .{ .src = c.src, .out = base, .len = head });
                try segments.append(allocator, .{ .src = c.src + head, .out = base + head + ins.len, .len = c.len - head });
                continue;
            }
            const shift: u32 = if (ins.at <= off) ins.len else 0;
            try segments.append(allocator, .{ .src = c.src, .out = base + shift, .len = c.len });
            continue;
        }
        try segments.append(allocator, .{ .src = c.src, .out = base, .len = c.len });
    }
    return .{ .source = out, .segments = try segments.toOwnedSlice(allocator) };
}

/// Byte span of a block-level parse error.
pub const SyntaxError = struct {
    start: u32,
    end: u32,
};

/// Block-level parse errors (`ERROR` and missing nodes), outermost only.
pub fn syntaxErrors(allocator: std.mem.Allocator, source: []const u8) ![]SyntaxError {
    var parsed = try parseMdzx(allocator, source);
    defer parsed.deinit();
    var errors = std.ArrayList(SyntaxError).empty;
    errdefer errors.deinit(allocator);
    try collectErrors(allocator, parsed.block.rootNode(), &errors);
    return errors.toOwnedSlice(allocator);
}

fn collectErrors(allocator: std.mem.Allocator, node: ts.Node, errors: *std.ArrayList(SyntaxError)) !void {
    if (node.isError() or node.isMissing()) {
        try errors.append(allocator, .{ .start = node.startByte(), .end = node.endByte() });
        return;
    }
    if (!node.hasError()) return;
    var i: u32 = 0;
    while (i < node.childCount()) : (i += 1) {
        if (node.child(i)) |child| try collectErrors(allocator, child, errors);
    }
}

const Recorder = struct {
    const Chunk = struct {
        src: u32,
        len: u32,
        place: union(enum) {
            out: u32,
            block: struct { index: u32, offset: u32 },
        },
    };
    chunks: std.ArrayList(Chunk) = .empty,
    block: u32 = 0,
    /// Output offset of each block, filled by `writeRenderFn`.
    starts: std.ArrayList(u32) = .empty,
    /// Where `appendWithAllocator` added its attribute in block 0.
    insert: ?struct { at: u32, len: u32 } = null,
};

/// Notes that `text` (a slice of `source`) is about to be appended to `buf` as is.
fn record(parsed: *const Parsed, source: []const u8, buf: *const Writer, text: []const u8) !void {
    const rec = parsed.recorder orelse return;
    if (text.len == 0) return;
    try rec.chunks.append(parsed.allocator, .{
        .src = @intCast(@intFromPtr(text.ptr) - @intFromPtr(source.ptr)),
        .len = @intCast(text.len),
        .place = .{ .block = .{ .index = rec.block, .offset = @intCast(buf.items.len) } },
    });
}

fn transpileImpl(
    allocator: std.mem.Allocator,
    source: []const u8,
    options: TranspileOptions,
    recorder: ?*Recorder,
) anyerror![]const u8 {
    const owned_source: ?[]u8 = if (source.len == 0 or source[source.len - 1] != '\n') blk: {
        const buf = try allocator.alloc(u8, source.len + 1);
        @memcpy(buf[0..source.len], source);
        buf[source.len] = '\n';
        break :blk buf;
    } else null;
    defer if (owned_source) |buf| allocator.free(buf);
    const effective_source = owned_source orelse source;

    var parsed = try parseMdzx(allocator, effective_source);
    defer parsed.deinit();
    parsed.pure_md = options.pure_md;
    parsed.recorder = recorder;

    const root = parsed.block.rootNode();
    var out: Writer = .empty;
    errdefer out.deinit(allocator);

    var blocks = std.ArrayList([]const u8).empty;
    defer {
        for (blocks.items) |b| allocator.free(b);
        blocks.deinit(allocator);
    }

    var fields: Fields = .empty;
    defer fields.deinit(allocator);

    const child_count = root.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = root.child(i) orelse continue;
        const kind = NodeKind.fromNode(child);

        switch (kind) {
            .frontmatter => {
                const fm_text = frontmatterSource(effective_source, child);
                try readFrontmatter(allocator, fm_text, &fields);
                if (recorder) |rec| {
                    const trimmed = std.mem.trim(u8, fm_text, " \t\r\n");
                    if (trimmed.len > 0) try rec.chunks.append(allocator, .{
                        .src = @intCast(@intFromPtr(trimmed.ptr) - @intFromPtr(effective_source.ptr)),
                        .len = @intCast(trimmed.len),
                        .place = .{ .out = @intCast(out.items.len) },
                    });
                }
                try writeFrontmatter(allocator, &out, fm_text);
            },
            else => {
                if (!kind.isBlock()) continue;
                if (options.pure_md and kind.isZxEmbed()) return error.PureMdEmbed;
                var buf: Writer = .empty;
                errdefer buf.deinit(allocator);
                if (recorder) |rec| rec.block = @intCast(blocks.items.len);
                try writeBlock(allocator, &buf, effective_source, child, &parsed);
                if (buf.items.len > 0) {
                    try blocks.append(allocator, try buf.toOwnedSlice(allocator));
                } else {
                    buf.deinit(allocator);
                }
            },
        }
    }

    var usage: Usage = .{ .allocator = allocator, .fields = fields.items };
    if (!options.pure_md) usage.scan(effective_source, root, &parsed);

    if (blocks.items.len > 0) {
        try writeRenderFn(allocator, &out, blocks.items, fields.items, usage, recorder);
    }

    return try out.toOwnedSlice(allocator);
}

const Fields = std.ArrayList(Field);

const Field = struct {
    name: []const u8,
    used: bool = false,
};

/// Collects the frontmatter's top-level fields; `render` is reserved.
fn readFrontmatter(allocator: std.mem.Allocator, fm: []const u8, fields: *Fields) !void {
    const parser = ts.Parser.create();
    defer parser.destroy();
    parser.setLanguage(ts.Language.fromRaw(zx_grammar.language())) catch return error.LoadingLang;
    const tree = parser.parseString(fm, null) orelse return error.ParseError;
    defer tree.destroy();

    const root = tree.rootNode();
    var i: u32 = 0;
    while (i < root.childCount()) : (i += 1) {
        const decl = root.child(i) orelse continue;
        const kind = decl.kind();
        if (std.mem.eql(u8, kind, "container_field")) {
            const name_node = decl.childByFieldName("name") orelse continue;
            try fields.append(allocator, .{ .name = textOf(fm, name_node) });
        } else if (std.mem.eql(u8, kind, "function_declaration") or std.mem.eql(u8, kind, "variable_declaration")) {
            if (declName(fm, decl)) |name| {
                if (std.mem.eql(u8, name, "render")) return error.UserDeclaredRender;
            }
        }
    }
}

fn declName(source: []const u8, decl: ts.Node) ?[]const u8 {
    var i: u32 = 0;
    while (i < decl.childCount()) : (i += 1) {
        const child = decl.child(i) orelse continue;
        if (std.mem.eql(u8, child.kind(), "identifier")) return textOf(source, child);
    }
    return null;
}

/// Which fields the body names, and whether it renders components.
const Usage = struct {
    allocator: std.mem.Allocator,
    fields: []Field,
    has_component: bool = false,

    fn scan(self: *Usage, source: []const u8, root: ts.Node, parsed: *const Parsed) void {
        self.walkBlocks(source, root);
        for (parsed.inline_trees.items) |tree| self.walkInline(source, tree.rootNode());
    }

    fn walkBlocks(self: *Usage, source: []const u8, node: ts.Node) void {
        const kind = node.kind();
        if (std.mem.eql(u8, kind, "frontmatter") or std.mem.eql(u8, kind, "fenced_code_block") or
            std.mem.eql(u8, kind, "indented_code_block")) return;
        if (std.mem.eql(u8, kind, "identifier")) {
            const start = node.startByte();
            if (start == 0 or source[start - 1] != '.') self.mark(textOf(source, node));
        } else if (std.mem.eql(u8, kind, "zx_tag_name")) {
            if (isComponentTag(textOf(source, node))) self.has_component = true;
        }
        var i: u32 = 0;
        while (i < node.childCount()) : (i += 1) {
            if (node.child(i)) |child| self.walkBlocks(source, child);
        }
    }

    fn walkInline(self: *Usage, source: []const u8, node: ts.Node) void {
        switch (NodeKind.fromNode(node)) {
            .inline_zx_element => {
                const text = textOf(source, node);
                if (text.len > 1 and isComponentTag(tagName(text[1..]))) self.has_component = true;
                self.scanBraces(text);
            },
            .code_span => return,
            else => {
                var i: u32 = 0;
                while (i < node.childCount()) : (i += 1) {
                    if (node.child(i)) |child| self.walkInline(source, child);
                }
            },
        }
    }

    /// Scans the `{...}` parts of markup text, skipping string literals.
    fn scanBraces(self: *Usage, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] != '{') continue;
            var depth: usize = 0;
            var j = i;
            while (j < text.len) : (j += 1) {
                switch (text[j]) {
                    '{' => depth += 1,
                    '}' => {
                        depth -= 1;
                        if (depth == 0) break;
                    },
                    '"' => j = skipString(text, j),
                    else => {},
                }
            }
            self.scanCode(text[i..@min(j + 1, text.len)]);
            i = j;
        }
    }

    fn scanCode(self: *Usage, code: []const u8) void {
        const buf = self.allocator.dupeSentinel(u8, code, 0) catch return;
        defer self.allocator.free(buf);
        var tokenizer: std.zig.Tokenizer = .init(buf);
        var prev: std.zig.Token.Tag = .invalid;
        while (true) {
            const tok = tokenizer.next();
            if (tok.tag == .eof) break;
            if (tok.tag == .identifier and prev != .period) self.mark(buf[tok.loc.start..tok.loc.end]);
            prev = tok.tag;
        }
    }

    fn mark(self: *Usage, name: []const u8) void {
        for (self.fields) |*f| {
            if (std.mem.eql(u8, f.name, name)) f.used = true;
        }
    }
};

fn skipString(text: []const u8, start: usize) usize {
    var j = start + 1;
    while (j < text.len) : (j += 1) {
        if (text[j] == '\\') {
            j += 1;
        } else if (text[j] == '"') {
            return j;
        }
    }
    return j;
}

fn tagName(text: []const u8) []const u8 {
    var end: usize = 0;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '.')) end += 1;
    return text[0..end];
}

/// `Card`, `ui.Card`: anything but a lowercase HTML tag.
fn isComponentTag(name: []const u8) bool {
    if (name.len == 0) return false;
    return std.ascii.isUpper(name[0]) or std.mem.findScalar(u8, name, '.') != null;
}

fn writeRenderFn(
    allocator: std.mem.Allocator,
    out: *Writer,
    blocks: []const []const u8,
    fields: []const Field,
    usage: Usage,
    recorder: ?*Recorder,
) !void {
    const runtime = fields.len > 0 or usage.has_component;
    var any_used = false;
    for (fields) |f| any_used = any_used or f.used;

    const self_param = if (any_used) "self" else "_";
    if (runtime) {
        try out.print(allocator, "pub fn render({s}: @This(), " ++ allocator_param ++ ": @import(\"zx\").Allocator) @import(\"zx\").Component {{\n", .{self_param});
    } else {
        try out.print(allocator, "pub fn render({s}: @This()) @import(\"zx\").Component {{\n", .{self_param});
    }
    for (fields) |f| {
        if (f.used) try out.print(allocator, "    const {s} = self.{s};\n", .{ f.name, f.name });
    }

    if (blocks.len == 1) {
        try out.appendSlice(allocator, "    return (");
        if (recorder) |rec| try rec.starts.append(allocator, @intCast(out.items.len));
        if (runtime) {
            const start = out.items.len;
            const at = try appendWithAllocator(allocator, out, blocks[0]);
            if (recorder) |rec| if (at) |a| {
                rec.insert = .{ .at = @intCast(a), .len = @intCast(out.items.len - start - blocks[0].len) };
            };
        } else try out.appendSlice(allocator, blocks[0]);
        try out.appendSlice(allocator, ");\n");
    } else {
        try out.appendSlice(allocator, if (runtime) "    return (<div @allocator={" ++ allocator_param ++ "}>\n" else "    return (<div>\n");
        for (blocks) |block| {
            try out.appendSlice(allocator, "        ");
            if (recorder) |rec| try rec.starts.append(allocator, @intCast(out.items.len));
            try out.appendSlice(allocator, block);
            try out.append(allocator, '\n');
        }
        try out.appendSlice(allocator, "    </div>);\n");
    }
    try out.appendSlice(allocator, "}\n");
}

/// Internal: the body reaches the allocator through its fields (e.g. `ctx.arena`).
const allocator_param = "zx_allocator";

fn frontmatterSource(source: []const u8, node: ts.Node) []const u8 {
    if (node.childByFieldName("content")) |content| {
        return textOf(source, content);
    }
    return "";
}

fn writeFrontmatter(allocator: std.mem.Allocator, out: *Writer, content: []const u8) !void {
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len > 0) {
        try out.appendSlice(allocator, trimmed);
        try out.appendSlice(allocator, "\n\n");
    }
}

fn writeBlock(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    switch (NodeKind.fromNode(node)) {
        .atx_heading => try writeHeading(allocator, buf, source, node, parsed),
        .paragraph => try writeParagraph(allocator, buf, source, node, parsed),
        .thematic_break => try buf.appendSlice(allocator, "<hr />"),
        .fenced_code_block => try writeFencedCodeBlock(allocator, buf, source, node),
        .indented_code_block => try writeIndentedCodeBlock(allocator, buf, source, node),
        .block_quote => try writeBlockQuote(allocator, buf, source, node, parsed),
        .list => try writeList(allocator, buf, source, node, parsed),
        .pipe_table => try writeTable(allocator, buf, source, node, parsed),
        .mdzx_component => {
            const text = std.mem.trim(u8, textOf(source, node), "\n \t");
            try record(parsed, source, buf, text);
            try buf.appendSlice(allocator, text);
        },
        .link_reference_definition => {},
        else => {},
    }
}

fn writeHeading(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    const level = getHeadingLevel(node);
    const tag = switch (level) {
        1 => "h1",
        2 => "h2",
        3 => "h3",
        4 => "h4",
        5 => "h5",
        6 => "h6",
        else => "h1",
    };

    const content = node.childByFieldName("heading_content");
    const root = if (content) |c| parsed.inlineRoot(c) orelse c else null;

    // A trailing `{#id}` sets the heading id and links the heading to itself.
    var id: ?[]const u8 = null;
    var end: u32 = if (root) |r| r.childCount() else 0;
    if (root) |r| {
        var last = end;
        while (last > 0) : (last -= 1) {
            const child = r.child(last - 1) orelse break;
            const kind = NodeKind.fromNode(child);
            if (kind == .whitespace or kind == .soft_line_break) continue;
            if (kind == .heading_id) {
                // After an inline element the token can include the preceding space.
                const text = std.mem.trim(u8, textOf(source, child), " \t");
                id = text[2 .. text.len - 1];
                end = last - 1;
            }
            break;
        }
    }

    try buf.append(allocator, '<');
    try buf.appendSlice(allocator, tag);
    if (id) |i| {
        try buf.appendSlice(allocator, " id=\"");
        try buf.appendSlice(allocator, i);
        try buf.appendSlice(allocator, "\"><a href=\"#");
        try buf.appendSlice(allocator, i);
        try buf.appendSlice(allocator, "\" class=\"heading-anchor\"");
    }
    try buf.append(allocator, '>');

    if (content) |c| {
        if (id != null) {
            try writeInlineTrimmed(allocator, buf, source, root.?, 0, end, parsed);
        } else {
            try writeInline(allocator, buf, source, c, parsed);
        }
    }

    if (id != null) try buf.appendSlice(allocator, "</a>");
    try buf.appendSlice(allocator, "</");
    try buf.appendSlice(allocator, tag);
    try buf.append(allocator, '>');
}

fn getHeadingLevel(node: ts.Node) u8 {
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child).headingLevel()) |level| return level;
    }
    return 1;
}

fn writeParagraph(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    try buf.appendSlice(allocator, "<p>");
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) == .@"inline") {
            try writeInline(allocator, buf, source, child, parsed);
        }
    }
    try buf.appendSlice(allocator, "</p>");
}

fn writeFencedCodeBlock(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node) !void {
    var lang: ?[]const u8 = null;
    var content: ?[]const u8 = null;

    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        switch (NodeKind.fromNode(child)) {
            .info_string, .language => {
                if (lang == null) {
                    lang = std.mem.trim(u8, textOf(source, child), " \t\n");
                }
            },
            .code_fence_content => content = textOf(source, child),
            else => {},
        }
    }

    try buf.appendSlice(allocator, "<pre><code");
    if (lang) |l| {
        if (l.len > 0) {
            try buf.appendSlice(allocator, " class=\"language-");
            try buf.appendSlice(allocator, l);
            try buf.append(allocator, '"');
        }
    }
    try buf.append(allocator, '>');
    if (content) |c| {
        try appendText(allocator, buf, std.mem.trimEnd(u8, c, "\n"));
    }
    try buf.appendSlice(allocator, "</code></pre>");
}

fn writeIndentedCodeBlock(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node) !void {
    try buf.appendSlice(allocator, "<pre><code>");
    var content: Writer = .empty;
    defer content.deinit(allocator);
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        const line = textOf(source, child);
        const stripped = if (line.len >= 4 and std.mem.eql(u8, line[0..4], "    "))
            line[4..]
        else
            line;
        try content.appendSlice(allocator, std.mem.trimEnd(u8, stripped, "\n"));
        if (i + 1 < child_count) try content.append(allocator, '\n');
    }
    try appendText(allocator, buf, content.items);
    try buf.appendSlice(allocator, "</code></pre>");
}

const alerts = [_]struct { marker: []const u8, class: []const u8 }{
    .{ .marker = "[!NOTE]", .class = "note" },
    .{ .marker = "[!TIP]", .class = "tip" },
    .{ .marker = "[!IMPORTANT]", .class = "important" },
    .{ .marker = "[!WARNING]", .class = "warning" },
    .{ .marker = "[!CAUTION]", .class = "caution" },
};

fn alertClass(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    for (alerts) |a| {
        if (std.ascii.eqlIgnoreCase(trimmed, a.marker)) return a.class;
    }
    return null;
}

/// `> [!NOTE]` (GitHub alert) renders as `<div class="callout note">` with its
/// lines joined; any other quote is a `<blockquote>` with `<br />` between lines.
fn writeBlockQuote(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    var alert: ?[]const u8 = null;
    var opened = false;
    var first = true;
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) != .@"inline") continue;
        const text = textOf(source, child);
        if (std.mem.trim(u8, text, " \t\n").len == 0) continue;
        if (!opened) {
            opened = true;
            if (alertClass(text)) |class| {
                alert = class;
                try buf.appendSlice(allocator, "<div class=\"callout ");
                try buf.appendSlice(allocator, class);
                try buf.appendSlice(allocator, "\">");
                continue;
            }
            try buf.appendSlice(allocator, "<blockquote>");
        } else if (!first) {
            try buf.appendSlice(allocator, if (alert != null) "{\" \"}" else "<br />");
        }
        first = false;
        try writeInline(allocator, buf, source, child, parsed);
    }
    if (!opened) try buf.appendSlice(allocator, "<blockquote>");
    try buf.appendSlice(allocator, if (alert != null) "</div>" else "</blockquote>");
}

fn writeTable(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    try buf.appendSlice(allocator, "<table>");
    var in_body = false;
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const row = node.child(i) orelse continue;
        const cell_tag = switch (NodeKind.fromNode(row)) {
            .pipe_table_header => "th",
            .pipe_table_row => "td",
            else => continue,
        };
        if (cell_tag[1] == 'h') {
            try buf.appendSlice(allocator, "<thead>");
        } else if (!in_body) {
            in_body = true;
            try buf.appendSlice(allocator, "<tbody>");
        }
        try buf.appendSlice(allocator, "<tr>");
        const cell_count = row.childCount();
        var j: u32 = 0;
        while (j < cell_count) : (j += 1) {
            const cell = row.child(j) orelse continue;
            if (NodeKind.fromNode(cell) != .@"inline") continue;
            try buf.append(allocator, '<');
            try buf.appendSlice(allocator, cell_tag);
            try buf.append(allocator, '>');
            const root = parsed.inlineRoot(cell) orelse cell;
            try writeInlineTrimmed(allocator, buf, source, root, 0, root.childCount(), parsed);
            try buf.appendSlice(allocator, "</");
            try buf.appendSlice(allocator, cell_tag);
            try buf.append(allocator, '>');
        }
        try buf.appendSlice(allocator, "</tr>");
        if (cell_tag[1] == 'h') try buf.appendSlice(allocator, "</thead>");
    }
    if (in_body) try buf.appendSlice(allocator, "</tbody>");
    try buf.appendSlice(allocator, "</table>");
}

fn isInlineSpace(node: ?ts.Node) bool {
    const kind = NodeKind.fromNode(node);
    return kind == .whitespace or kind == .soft_line_break;
}

/// Children `start..end` of `root` without surrounding whitespace.
fn writeInlineTrimmed(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, root: ts.Node, start_: u32, end_: u32, parsed: *const Parsed) !void {
    var start = start_;
    var end = end_;
    while (start < end and isInlineSpace(root.child(start))) start += 1;
    while (end > start and isInlineSpace(root.child(end - 1))) end -= 1;
    var i = start;
    while (i < end) : (i += 1) {
        const child = root.child(i) orelse continue;
        if (NodeKind.fromNode(child) == .text and (i == start or i + 1 == end)) {
            var text = textOf(source, child);
            if (i == start) text = std.mem.trimStart(u8, text, " \t");
            if (i + 1 == end) text = std.mem.trimEnd(u8, text, " \t");
            if (text.len > 0) try appendText(allocator, buf, text);
        } else {
            try writeInlineElement(allocator, buf, source, child, parsed);
        }
    }
}

fn writeList(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    const is_ordered = isOrderedList(node);
    const tag = if (is_ordered) "ol" else "ul";

    try buf.append(allocator, '<');
    try buf.appendSlice(allocator, tag);
    try buf.append(allocator, '>');

    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) == .list_item) {
            try writeListItem(allocator, buf, source, child, parsed);
        }
    }

    try buf.appendSlice(allocator, "</");
    try buf.appendSlice(allocator, tag);
    try buf.append(allocator, '>');
}

fn isOrderedList(node: ts.Node) bool {
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) != .list_item) continue;
        const item_children = child.childCount();
        var j: u32 = 0;
        while (j < item_children) : (j += 1) {
            const item_child = child.child(j) orelse continue;
            const kind = NodeKind.fromNode(item_child);
            if (kind.isOrderedListMarker()) return true;
            if (kind.isListMarker()) return false;
        }
    }
    return false;
}

fn writeListItem(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    try buf.appendSlice(allocator, "<li>");
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        switch (NodeKind.fromNode(child)) {
            .task_list_marker_checked => try buf.appendSlice(allocator, "<input type=\"checkbox\" checked=\"\" disabled=\"\" /> "),
            .task_list_marker_unchecked => try buf.appendSlice(allocator, "<input type=\"checkbox\" disabled=\"\" /> "),
            .@"inline" => try writeInline(allocator, buf, source, child, parsed),
            else => {},
        }
    }
    try buf.appendSlice(allocator, "</li>");
}

fn writeInline(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, block_inline: ts.Node, parsed: *const Parsed) !void {
    const node = parsed.inlineRoot(block_inline) orelse block_inline;
    const child_count = node.childCount();
    if (child_count == 0) {
        try appendText(allocator, buf, textOf(source, block_inline));
        return;
    }
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        try writeInlineElement(allocator, buf, source, child, parsed);
    }
}

fn writeInlineElement(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, parsed: *const Parsed) !void {
    switch (NodeKind.fromNode(node)) {
        .code_span => try writeCodeSpan(allocator, buf, source, node),
        .emphasis => try writeTaggedContent(allocator, buf, source, node, .emphasis_content, "<em>", "</em>"),
        .strong_emphasis => try writeTaggedContent(allocator, buf, source, node, .strong_emphasis_content, "<strong>", "</strong>"),
        .bold_italic => try writeTaggedContent(allocator, buf, source, node, .bold_italic_content, "<strong><em>", "</em></strong>"),
        .strikethrough => try writeTaggedContent(allocator, buf, source, node, .strikethrough_content, "<s>", "</s>"),
        .inline_link => try writeInlineLink(allocator, buf, source, node),
        .full_reference_link => try writeReferenceLink(allocator, buf, source, node),
        .image => try writeImage(allocator, buf, source, node),
        .autolink => try writeAutolink(allocator, buf, source, node),
        .inline_zx_element => if (parsed.pure_md)
            try appendText(allocator, buf, textOf(source, node))
        else {
            try record(parsed, source, buf, textOf(source, node));
            try buf.appendSlice(allocator, textOf(source, node));
        },
        .backslash_escape => {
            const text = textOf(source, node);
            try appendText(allocator, buf, if (text.len >= 2) text[1..2] else text);
        },
        .soft_line_break => try buf.append(allocator, ' '),
        else => try appendText(allocator, buf, textOf(source, node)),
    }
}

fn writeCodeSpan(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node) !void {
    try buf.appendSlice(allocator, "<code>");
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) == .code_span_content) {
            try appendText(allocator, buf, textOf(source, child));
        }
    }
    try buf.appendSlice(allocator, "</code>");
}

fn writeTaggedContent(
    allocator: std.mem.Allocator,
    buf: *Writer,
    source: []const u8,
    node: ts.Node,
    content_kind: NodeKind,
    open: []const u8,
    close: []const u8,
) !void {
    try buf.appendSlice(allocator, open);
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) == content_kind) try appendText(allocator, buf, textOf(source, child));
    }
    try buf.appendSlice(allocator, close);
}

fn writeInlineLink(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node) !void {
    var href: ?[]const u8 = null;
    var link_text_node: ?ts.Node = null;

    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        switch (NodeKind.fromNode(child)) {
            .link_text => link_text_node = child,
            .link_destination, .uri => href = textOf(source, child),
            else => {},
        }
    }

    try buf.appendSlice(allocator, "<a");
    if (href) |h| {
        try writeAttr(allocator, buf, "href", h);
        if (isExternalUrl(h)) try buf.appendSlice(allocator, " target=\"_blank\" rel=\"noopener noreferrer\"");
    }
    try buf.append(allocator, '>');
    if (link_text_node) |lt| try writeLinkText(allocator, buf, source, lt, .body);
    try buf.appendSlice(allocator, "</a>");
}

fn writeAttr(allocator: std.mem.Allocator, buf: *Writer, name: []const u8, value: []const u8) !void {
    try buf.append(allocator, ' ');
    try buf.appendSlice(allocator, name);
    try buf.appendSlice(allocator, "=\"");
    try buf.appendSlice(allocator, value);
    try buf.append(allocator, '"');
}

/// Absolute URLs open in a new tab.
fn isExternalUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://");
}

fn writeReferenceLink(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node) !void {
    var link_text_node: ?ts.Node = null;
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) == .link_text) link_text_node = child;
    }

    try buf.appendSlice(allocator, "<a>");
    if (link_text_node) |lt| try writeLinkText(allocator, buf, source, lt, .body);
    try buf.appendSlice(allocator, "</a>");
}

const LinkTextMode = enum { body, attr };

fn writeLinkText(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node, mode: LinkTextMode) !void {
    const child_count = node.childCount();
    if (child_count == 0) {
        const raw = textOf(source, node);
        const inner = if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']')
            raw[1 .. raw.len - 1]
        else
            raw;
        try emitLinkText(allocator, buf, inner, mode);
        return;
    }
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (!child.isNamed()) {
            const text = textOf(source, child);
            if (std.mem.eql(u8, text, "[") or std.mem.eql(u8, text, "]")) continue;
            try emitLinkText(allocator, buf, text, mode);
        } else if (NodeKind.fromNode(child) == .backslash_escape) {
            const text = textOf(source, child);
            try emitLinkText(allocator, buf, if (text.len >= 2) text[1..2] else text, mode);
        } else if (NodeKind.fromNode(child) == .code_span and mode == .body) {
            try writeCodeSpan(allocator, buf, source, child);
        } else {
            try emitLinkText(allocator, buf, textOf(source, child), mode);
        }
    }
}

fn emitLinkText(allocator: std.mem.Allocator, buf: *Writer, text: []const u8, mode: LinkTextMode) !void {
    switch (mode) {
        .body => try appendText(allocator, buf, text),
        .attr => {
            for (text) |c| {
                switch (c) {
                    '"' => try buf.appendSlice(allocator, "&quot;"),
                    else => try buf.append(allocator, c),
                }
            }
        },
    }
}

fn writeImage(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node) !void {
    var src: ?[]const u8 = null;
    var alt_node: ?ts.Node = null;

    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        switch (NodeKind.fromNode(child)) {
            .link_text => alt_node = child,
            .link_destination, .uri => src = textOf(source, child),
            else => {},
        }
    }

    try buf.appendSlice(allocator, "<img");
    if (src) |s| try writeAttr(allocator, buf, "src", s);
    if (alt_node) |alt| {
        try buf.appendSlice(allocator, " alt=\"");
        try writeLinkText(allocator, buf, source, alt, .attr);
        try buf.append(allocator, '"');
    }
    try buf.appendSlice(allocator, " />");
}

fn writeAutolink(allocator: std.mem.Allocator, buf: *Writer, source: []const u8, node: ts.Node) !void {
    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) == .uri) {
            const uri = textOf(source, child);
            try buf.appendSlice(allocator, "<a href=\"");
            try buf.appendSlice(allocator, uri);
            try buf.appendSlice(allocator, "\">");
            try appendText(allocator, buf, uri);
            try buf.appendSlice(allocator, "</a>");
            return;
        }
    }
}

/// Adds `@allocator` to the root element; returns where it went in `zx_str`.
fn appendWithAllocator(allocator: std.mem.Allocator, out: *Writer, zx_str: []const u8) !?usize {
    for (zx_str, 0..) |c, idx| {
        if (c == '>' or (c == '/' and idx + 1 < zx_str.len and zx_str[idx + 1] == '>')) {
            try out.appendSlice(allocator, zx_str[0..idx]);
            try out.appendSlice(allocator, " @allocator={" ++ allocator_param ++ "}");
            try out.appendSlice(allocator, zx_str[idx..]);
            return idx;
        }
    }
    try out.appendSlice(allocator, zx_str);
    return null;
}

fn textOf(source: []const u8, node: ts.Node) []const u8 {
    const start = node.startByte();
    const end = node.endByte();
    if (start < end and end <= source.len) return source[start..end];
    return "";
}

fn appendText(allocator: std.mem.Allocator, buf: *Writer, text: []const u8) !void {
    try buf.appendSlice(allocator, "{\"");
    for (text) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => try buf.append(allocator, c),
        }
    }
    try buf.appendSlice(allocator, "\"}");
}
