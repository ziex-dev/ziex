// docs_mdzx <out.zig> [<file>]...
//
// Tokens of the `.mdzx` files the docs show, by their text: tree-sitter for the Markdown, `lang` for the ZX.
const std = @import("std");
const lang = @import("lang");
const ts = @import("tree_sitter");
const ts_mdzx = @import("tree_sitter_mdzx");
const Token = lang.Highlight.Token;
const Kind = lang.Highlight.Kind;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.Usage;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll(
        \\const std = @import("std");
        \\const Token = @import("lang").Highlight.Token;
        \\
        \\pub const tokens: std.StaticStringMap([]const Token) = .initComptime(.{
        \\
    );
    for (args[2..]) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        try w.print("    .{{ \"{f}\", &[_]Token{{\n", .{std.zig.fmtString(source)});
        for (try tokenize(arena, source)) |token|
            try w.print("        .{{ .start = {d}, .end = {d}, .kind = .{t} }},\n", .{ token.start, token.end, token.kind });
        try w.writeAll("    } },\n");
    }
    try w.writeAll("});\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = out.written() });
}

fn tokenize(arena: std.mem.Allocator, source: []const u8) ![]const Token {
    const parser: *ts.Parser = .create();
    defer parser.destroy();
    var painter: Painter = .{ .arena = arena, .source = source, .kinds = try arena.alloc(?Kind, source.len) };
    @memset(painter.kinds, null);
    try parser.setLanguage(ts.Language.fromRaw(ts_mdzx.language()));
    const tree = parser.parseString(source, null) orelse return error.ParseFailed;
    defer tree.destroy();
    try painter.block(tree.rootNode());

    try parser.setLanguage(ts.Language.fromRaw(ts_mdzx.inlineLanguage()));
    for (painter.inlines.items) |range| {
        try parser.setIncludedRanges(&.{range});
        const inline_tree = parser.parseString(source, null) orelse return error.ParseFailed;
        defer inline_tree.destroy();
        try painter.text(inline_tree.rootNode());
    }
    return painter.tokens();
}

const Painter = struct {
    arena: std.mem.Allocator,
    source: []const u8,
    // Of each byte.
    kinds: []?Kind,
    inlines: std.ArrayList(ts.Range) = .empty,

    const Rule = struct { []const u8, Kind };

    const blocks = [_]Rule{
        .{ "frontmatter_delimiter", .punctuation },
        .{ "atx_heading", .keyword },
        .{ "fenced_code_block_delimiter", .string },
        .{ "language", .label },
        .{ "code_fence_content", .string },
        .{ "indented_code_block", .string },
        .{ "block_quote_marker", .operator },
        .{ "list_marker_minus", .operator },
        .{ "list_marker_plus", .operator },
        .{ "list_marker_star", .operator },
        .{ "list_marker_dot", .operator },
        .{ "list_marker_parenthesis", .operator },
        .{ "task_list_marker_checked", .operator },
        .{ "task_list_marker_unchecked", .operator },
        .{ "thematic_break", .punctuation },
        .{ "pipe_table_delimiter_row", .punctuation },
        .{ "link_label", .function },
        .{ "link_destination", .string },
    };

    const inlines_rules = [_]Rule{
        .{ "code_span", .string },
        .{ "strong_emphasis", .constant },
        .{ "bold_italic", .constant },
        .{ "emphasis", .constant },
        .{ "link_text", .function },
        .{ "link_destination", .string },
        .{ "uri", .string },
        .{ "heading_id", .label },
        .{ "backslash_escape", .escape },
    };

    fn block(p: *Painter, node: ts.Node) !void {
        const name = node.kind();
        if (std.mem.eql(u8, name, "inline")) return p.inlines.append(p.arena, node.range());
        if (std.mem.eql(u8, name, "frontmatter_body")) return p.zx(node, "", "");
        if (std.mem.eql(u8, name, "mdzx_component")) return p.zx(node, "const _ = (", ");");
        p.paint(node, &blocks);
        var i: u32 = 0;
        while (i < node.childCount()) : (i += 1) try p.block(node.child(i).?);
    }

    fn text(p: *Painter, node: ts.Node) !void {
        if (std.mem.eql(u8, node.kind(), "inline_zx_element")) return p.zx(node, "const _ = (", ");");
        p.paint(node, &inlines_rules);
        var i: u32 = 0;
        while (i < node.childCount()) : (i += 1) try p.text(node.child(i).?);
    }

    fn paint(p: *Painter, node: ts.Node, rules: []const Rule) void {
        for (rules) |rule| if (std.mem.eql(u8, rule[0], node.kind())) return @memset(p.kinds[node.startByte()..node.endByte()], rule[1]);
    }

    // `before` and `after` make a file of it.
    fn zx(p: *Painter, node: ts.Node, before: []const u8, after: []const u8) !void {
        const start = node.startByte();
        const code = p.source[start..node.endByte()];
        for (try lang.Highlight.tokens(p.arena, try std.mem.concat(p.arena, u8, &.{ before, code, after }))) |token| {
            if (token.start < before.len or token.end > before.len + code.len) continue;
            @memset(p.kinds[start + token.start - before.len .. start + token.end - before.len], token.kind);
        }
    }

    // Spaces take no color.
    fn tokens(p: *const Painter) ![]const Token {
        var out: std.ArrayList(Token) = .empty;
        var i: usize = 0;
        while (i < p.kinds.len) {
            const start = i;
            while (i < p.kinds.len and p.kinds[i] == p.kinds[start]) i += 1;
            const kind = p.kinds[start] orelse continue;
            const left = std.mem.trimStart(u8, p.source[start..i], &std.ascii.whitespace);
            const trimmed = std.mem.trimEnd(u8, left, &std.ascii.whitespace);
            if (trimmed.len > 0) try out.append(p.arena, .{ .start = i - left.len, .end = i - left.len + trimmed.len, .kind = kind });
        }
        return out.items;
    }
};
