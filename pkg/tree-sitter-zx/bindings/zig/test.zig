const std = @import("std");
const testing = std.testing;
const ts = @import("tree_sitter");
const Parse = @import("lang").Parse;
const root = @import("tree_sitter_zx");

const Kind = enum { zx_element, zx_self_closing_element, zx_fragment, zx_regular_attribute, zx_builtin_attribute, zx_shorthand_attribute, zx_builtin_shorthand_attribute, zx_spread_attribute, zx_string_literal, zx_template_string, zx_expression_block, zx_text };

const Item = struct {
    start: u32,
    end: u32,
    kind: Kind,

    fn before(_: void, a: Item, b: Item) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end > b.end;
        return @backingInt(a.kind) < @backingInt(b.kind);
    }
};

// All markup of one parser's tree, or null when it found an error.
const Markup = struct {
    arena: std.mem.Allocator,
    source: []const u8,
    items: std.ArrayList(Item) = .empty,

    fn add(m: *Markup, kind: Kind, start: u32, end: u32) !void {
        var item: Item = .{ .kind = kind, .start = start, .end = end };
        if (kind == .zx_text) {
            // The two split the whitespace around text differently.
            const text = std.mem.trimStart(u8, m.source[start..end], &std.ascii.whitespace);
            if (text.len == 0) return;
            item.start = end - @as(u32, @intCast(text.len));
            item.end = item.start + @as(u32, @intCast(std.mem.trimEnd(u8, text, &std.ascii.whitespace).len));
        }
        try m.items.append(m.arena, item);
    }

    fn sorted(m: *Markup) []const Item {
        std.mem.sort(Item, m.items.items, {}, Item.before);
        return m.items.items;
    }

    fn ofTreeSitter(m: *Markup, node: ts.Node) !void {
        if (std.meta.stringToEnum(Kind, node.kind())) |kind| try m.add(kind, node.startByte(), node.endByte());
        for (0..node.childCount()) |i| try m.ofTreeSitter(node.child(@intCast(i)).?);
    }

    fn ofCompiler(m: *Markup, tree: *const Parse) !void {
        for (tree.elements) |element| {
            try m.add(switch (element.kind) {
                .element => .zx_element,
                .self_closing => .zx_self_closing_element,
                .fragment => .zx_fragment,
            }, element.span.start, element.span.end);
            for (element.attributes) |attribute| {
                try m.add(switch (attribute.kind) {
                    inline else => |kind| @field(Kind, "zx_" ++ @tagName(kind) ++ "_attribute"),
                }, attribute.span.start, attribute.span.end);
                if (attribute.kind != .regular and attribute.kind != .builtin) continue;
                const value = attribute.value.span() orelse continue;
                try m.add(switch (attribute.value) {
                    .none => unreachable,
                    .string => .zx_string_literal,
                    .template => .zx_template_string,
                    .expr => .zx_expression_block,
                }, value.start, value.end);
            }
            for (element.children) |child| switch (child) {
                .element, .comment => {},
                .expr => |expr| try m.add(.zx_expression_block, expr.span.start, expr.span.end),
                .text => |text| try m.add(.zx_text, text.start, text.end),
            };
        }
    }
};

// Whether both parsers accept `source`, and as the same markup, or both reject it.
fn agree(parser: *ts.Parser, name: []const u8, source: [:0]const u8) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var compiler = try Parse.parse(testing.allocator, source, .zx);
    defer compiler.deinit(testing.allocator);
    const tree = parser.parseString(source, null).?;
    defer tree.destroy();

    const is_rejected = compiler.errors.len > 0;
    if (is_rejected != tree.rootNode().hasError()) {
        std.debug.print("{s}: only {s} rejects it\n", .{ name, if (is_rejected) "the compiler" else "tree-sitter" });
        return false;
    }
    if (is_rejected) return true;

    var expected: Markup = .{ .arena = arena, .source = source };
    try expected.ofCompiler(&compiler);
    var actual: Markup = .{ .arena = arena, .source = source };
    try actual.ofTreeSitter(tree.rootNode());
    const a = expected.sorted();
    const b = actual.sorted();
    for (0..@max(a.len, b.len)) |i| {
        if (i < a.len and i < b.len and std.meta.eql(a[i], b[i])) continue;
        std.debug.print("{s}: the trees differ\n", .{name});
        for ([_][]const Item{ a, b }, [_][]const u8{ "compiler", "tree-sitter" }) |items, who| {
            if (i < items.len) std.debug.print("  {s}: {t} `{s}`\n", .{ who, items[i].kind, source[items[i].start..items[i].end] });
        }
        return false;
    }
    return true;
}

fn createParser() !*ts.Parser {
    const parser = ts.Parser.create();
    try parser.setLanguage(ts.Language.fromRaw(root.language()));
    return parser;
}

test "agrees with the compiler on every .zx file of the repo" {
    const io = testing.io;
    const parser = try createParser();
    defer parser.destroy();

    var repo = try std.Io.Dir.cwd().openDir(io, "../..", .{ .iterate = true });
    defer repo.close(io);
    var walker = try repo.walkSelectively(testing.allocator);
    defer walker.deinit(io);

    var count: usize = 0;
    var failed: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            // Build outputs and dependencies; `grammars` are Zed's checkouts of this repo.
            const is_ignored = entry.basename[0] == '.' or std.mem.startsWith(u8, entry.basename, "zig-") or
                std.mem.eql(u8, entry.basename, "node_modules") or std.mem.eql(u8, entry.basename, "grammars");
            if (!is_ignored) try walker.enter(io, entry);
            continue;
        }
        if (!std.mem.endsWith(u8, entry.basename, ".zx")) continue;
        const source = try entry.dir.readFileAllocOptions(io, entry.basename, testing.allocator, .unlimited, .of(u8), 0);
        defer testing.allocator.free(source);
        count += 1;
        if (!try agree(parser, entry.path, source)) failed += 1;
    }
    try testing.expect(count > 100);
    try testing.expectEqual(0, failed);
}

test "agrees with the compiler on edge cases" {
    const parser = try createParser();
    defer parser.destroy();

    var failed: usize = 0;
    for ([_][:0]const u8{
        "< >a</ >",
        "<></>",
        "< div >a</ div >",
        "<a.b.C-d />",
        "<_a />",
        "<p\n  // c\n  id=\"x\" // d\n/>",
        "<p>\n  // c > {\n  a // b\n  http://x\n</p>",
        "<p a = \"x\" b='y' c={z} d=`a{b}c` e />",
        "<p @a @b={c} @{d} {e} {..f} { g } { ..h } {@\"i-j\"} />",
        "<p :a.b-c=\"\" />",
        "<p a=\"x\ny\" />",
        "<p a=`// {b}\n` />",
        "<p a=\"// x\" />",
        "<p>{a}{ b }</p>",
        "<p>{if (a) (<b />) else (<i>c</i>)}</p>",
        "<p>it's \"a\" `b` @c \\ é &amp; = / ) ( ;</p>",
        "// c\n<p />",
        "<p /> // c\n",
        // Rejected. Left out: `<a></b>`, which only the compiler rejects.
        "<p>",
        "<p",
        "</p>",
        "<p>}</p>",
        "<p>></p>",
        "<p>{}</p>",
        "<p>{a</p>",
        "<p a= />",
        "<p a=b />",
        "<p @{a.b} />",
        "<p {a.b} />",
        "<p {..} />",
        "<p @ />",
        "<p @1a />",
        "<Foo. />",
        "<Foo.></Foo.>",
        "<a..b />",
        "<a.1 />",
        "<a.-b />",
        "<p 1a />",
        "<1a />",
        "<p / >",
        "<p a=`x />",
        "<a /><b />",
        "",
    }) |markup| {
        const source = try testing.allocator.printSentinel("const a = ({s});\n", .{markup}, 0);
        defer testing.allocator.free(source);
        if (!try agree(parser, markup, source)) failed += 1;
    }
    try testing.expectEqual(0, failed);
}
