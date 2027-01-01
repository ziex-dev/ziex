const std = @import("std");
const testing = std.testing;
const lang = @import("lang");
const html = @import("html_hover");
const html_hover = html.hover;
const html_complete = html.complete;

fn parse(arena: std.mem.Allocator, src: []const u8) !lang.Parse {
    return .parse(arena, try arena.dupeSentinel(u8, src, 0), .zx);
}

fn hoverMarkdown(arena: std.mem.Allocator, src: []const u8, offset: u32) !?[]const u8 {
    const hover = try html_hover.hover(arena, &try parse(arena, src), offset) orelse return null;
    return hover.markdown;
}

fn completeAt(arena: std.mem.Allocator, src: []const u8, offset: u32) !?html_complete.CompletionResult {
    return html_complete.complete(arena, &try parse(arena, src), offset, null);
}

fn offsetOf(src: []const u8, needle: []const u8, into: u32) u32 {
    const idx = std.mem.find(u8, src, needle).?;
    return @intCast(idx + into);
}

test "hover > element tag name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<div class="x">hi</div>);
        \\}
    ;
    // Point at the "div" in the start tag.
    const off = offsetOf(src, "<div", 1);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "<div>") != null);
    try testing.expect(std.mem.find(u8, md, "no special meaning") != null);
    try testing.expect(std.mem.find(u8, md, "MDN Reference") != null);
}

test "hover > global attribute name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<div class="x">hi</div>);
        \\}
    ;
    const off = offsetOf(src, "class=", 1);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "class") != null);
    try testing.expect(std.mem.find(u8, md, "space-separated list of the classes") != null);
}

test "hover > element-specific attribute name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<a href="/x">link</a>);
        \\}
    ;
    const off = offsetOf(src, "href=", 1);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "href") != null);
    try testing.expect(std.mem.find(u8, md, "hyperlink points to") != null);
    // The enclosing tag should be reflected.
    try testing.expect(std.mem.find(u8, md, "<a>") != null);
}

test "hover > unknown element returns null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<Foo />);
        \\}
    ;
    const off = offsetOf(src, "<Foo", 1);
    try testing.expect((try hoverMarkdown(arena, src, off)) == null);
}

test "hover > cursor outside tag returns null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<div>hi</div>);
        \\}
    ;
    const off = offsetOf(src, "Page", 1);
    try testing.expect((try hoverMarkdown(arena, src, off)) == null);
}

test "hover > void element self-closing tag" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<div><br /></div>);
        \\}
    ;
    const off = offsetOf(src, "<br", 1);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "<br>") != null);
}

test "hover > builtin attribute @allocator" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<div @allocator={a}>hi</div>);
        \\}
    ;
    const off = offsetOf(src, "@allocator", 1);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "@allocator") != null);
    try testing.expect(std.mem.find(u8, md, "builtin") != null);
}

test "hover > builtin shorthand @{allocator}" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(allocator: zx.Allocator) zx.Component {
        \\    return (<div @{allocator}>hi</div>);
        \\}
    ;
    const off = offsetOf(src, "@{allocator}", 2);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "@allocator") != null);
}

test "hover > attribute shorthand {class}" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<div {class}>hi</div>);
        \\}
    ;
    const off = offsetOf(src, "{class}", 1);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "class") != null);
}

test "completion > tag name after <" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<di
    ;
    const off: u32 = @intCast(src.len);
    const result = (try completeAt(arena, src, off)) orelse return error.NoCompletion;
    const items = switch (result) {
        .completion_list => |list| list.items,
        .completion_items => |items| items,
    };
    var found_div = false;
    for (items) |item| {
        if (std.mem.eql(u8, item.label, "div")) found_div = true;
    }
    try testing.expect(found_div);
}

test "completion > builtin attribute after @" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<div @
    ;
    const off: u32 = @intCast(src.len);
    const result = (try completeAt(arena, src, off)) orelse return error.NoCompletion;
    const items = switch (result) {
        .completion_list => |list| list.items,
        .completion_items => |items| items,
    };
    var found_allocator = false;
    for (items) |item| {
        if (std.mem.eql(u8, item.label, "@allocator")) found_allocator = true;
    }
    try testing.expect(found_allocator);
}

test "completion > outside zx block returns null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    const x = a < b;
    ;
    const off = offsetOf(src, "a < b", 2);
    try testing.expect((try completeAt(arena, src, off)) == null);
}

test "completion > tag snippet wraps with end tag" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<di
    ;
    const off: u32 = @intCast(src.len);
    const result = (try completeAt(arena, src, off)) orelse return error.NoCompletion;
    const items = switch (result) {
        .completion_list => |list| list.items,
        .completion_items => |items| items,
    };
    var found = false;
    for (items) |item| {
        if (!std.mem.eql(u8, item.label, "div")) continue;
        try testing.expect(item.insertTextFormat == .Snippet);
        try testing.expectEqualStrings("div>$0</div>", item.insertText.?);
        found = true;
    }
    try testing.expect(found);
}

test "completion > void tag completes without end tag" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<br
    ;
    const off: u32 = @intCast(src.len);
    const result = (try completeAt(arena, src, off)) orelse return error.NoCompletion;
    const items = switch (result) {
        .completion_list => |list| list.items,
        .completion_items => |items| items,
    };
    var found = false;
    for (items) |item| {
        if (!std.mem.eql(u8, item.label, "br")) continue;
        try testing.expectEqualStrings("br />", item.insertText.?);
        found = true;
    }
    try testing.expect(found);
}

test "hover > custom component does not use html element docs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<Button>hi</Button>);
        \\}
    ;
    const off = offsetOf(src, "<Button", 1);
    try testing.expect((try hoverMarkdown(arena, src, off)) == null);
}

test "completion > custom component does not suggest html attributes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<Button 
    ;
    const off: u32 = @intCast(src.len);
    const result = try completeAt(arena, src, off);
    if (result) |r| {
        const items = switch (r) {
            .completion_list => |list| list.items,
            .completion_items => |items| items,
        };
        for (items) |item| {
            // Builtins (@…) are fine; plain HTML attrs are not.
            try testing.expect(item.label.len > 0 and item.label[0] == '@');
        }
    }
}

test "hover > lowercase button still shows html docs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<button>hi</button>);
        \\}
    ;
    const off = offsetOf(src, "<button", 1);
    const md = (try hoverMarkdown(arena, src, off)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, md, "<button>") != null);
}

fn completionLabels(arena: std.mem.Allocator, src: []const u8, offset: u32) ![]const []const u8 {
    const result = (try completeAt(arena, src, offset)) orelse return &.{};
    const items = switch (result) {
        .completion_list => |list| list.items,
        .completion_items => |items| items,
    };
    const labels = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, i| labels[i] = item.label;
    return labels;
}

fn hasLabel(labels: []const []const u8, want: []const u8) bool {
    for (labels) |label| {
        if (std.mem.eql(u8, label, want)) return true;
    }
    return false;
}

test "completion > tag name after element text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>hello <b
    ;
    const labels = try completionLabels(arena, src, @intCast(src.len));
    try testing.expect(hasLabel(labels, "b"));
    try testing.expect(hasLabel(labels, "br"));
}

test "completion > tag name after expression block" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>{name} <str
    ;
    const labels = try completionLabels(arena, src, @intCast(src.len));
    try testing.expect(hasLabel(labels, "strong"));
}

test "completion > bare < after element text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>hello <
    ;
    const labels = try completionLabels(arena, src, @intCast(src.len));
    try testing.expect(hasLabel(labels, "span"));
}

test "completion > attribute after element text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>hello <a hr
    ;
    const labels = try completionLabels(arena, src, @intCast(src.len));
    try testing.expect(hasLabel(labels, "href"));
    try testing.expect(hasLabel(labels, "hreflang"));
}

test "completion > builtin attribute after element text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>hello <Counter @cl
    ;
    const labels = try completionLabels(arena, src, @intCast(src.len));
    try testing.expect(hasLabel(labels, "@client"));
}

test "completion > closing tag after element text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>hello </
    ;
    const labels = try completionLabels(arena, src, @intCast(src.len));
    try testing.expect(hasLabel(labels, "p"));
}

test "completion > components and imports as tags" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\const std = @import("std");
        \\const kit = @import("kit");
        \\const Card = kit.Card;
        \\const limit = 3;
        \\fn helper() void {}
        \\pub fn Counter(a: zx.Allocator) !zx.Component {
        \\    return (<
        \\    );
        \\}
    ;
    const tree = try parse(arena, src);
    var resolver: html.props.Resolver = try .init(arena, "", &tree, .{});
    const result = (try html_complete.complete(arena, &tree, offsetOf(src, "(<", 2), &resolver)).?;
    var labels: std.ArrayList([]const u8) = .empty;
    for (result.completion_list.items) |item| try labels.append(arena, item.label);
    for ([_][]const u8{ "kit", "Card", "Counter", "div" }) |name| try testing.expect(hasLabel(labels.items, name));
    for ([_][]const u8{ "std", "limit", "helper" }) |name| try testing.expect(!hasLabel(labels.items, name));
}

test "completion > a closing tag gets its element's name first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][3][]const u8{
        .{ "<kit.Card>hi</", "kit.Card", "" },
        .{ "<kit.Card>hi</kit.", "Card", "" },
        .{ "<div>hi</d", "div", "" },
        .{ "<main><kit.Card>hi</kit.", "Card", "</main>" },
    }) |case| {
        const before = try std.mem.concat(arena, u8, &.{ "pub fn Page(a: zx.Allocator) zx.Component {\n    return (", case[0] });
        const src = try std.mem.concat(arena, u8, &.{ before, "\n", case[2], ");\n}\n" });
        const labels = try completionLabels(arena, src, @intCast(before.len));
        try testing.expect(labels.len > 0);
        try testing.expectEqualStrings(case[1], labels[0]);
    }
}

test "completion > only components and namespaces of a module are tags" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = (try html_complete.onlyTags(arena, .{ .completion_items = &.{
        .{ .label = "Card", .kind = .Function, .detail = "fn (props: Props) !Component", .insertText = "Card(${1:props: Props})", .insertTextFormat = .Snippet },
        .{ .label = "init", .kind = .Function, .detail = "fn () void" },
        .{ .label = "auth", .kind = .Struct, .detail = "type" },
        .{ .label = "version", .kind = .Constant },
    } })).?;
    const items = result.completion_list.items;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("Card", items[0].label);
    try testing.expect(items[0].insertText == null);
    try testing.expectEqualStrings("auth", items[1].label);
}

test "completion > ZLS sees a half-typed component" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "<kit.", "<kit.>", "<p><kit.</p>", "<kit.Card></kit.>" }) |markup| {
        const src = try std.mem.concat(arena, u8, &.{ "pub fn Page(a: zx.Allocator) zx.Component {\n    return (", markup, ");\n}\n" });
        const tree = try parse(arena, src);
        const view = try html.text.zlsView(arena, &tree);
        const at = std.mem.findLast(u8, src, "kit.").?;
        try testing.expectEqual(src.len, view.len);
        try testing.expectEqualStrings("kit.", view[at..][0.."kit.".len]);
    }
}

test "completion > zig less-than after markup stays null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A `<` used as a comparison must not be mistaken for a tag, even in a file
    // that also contains ZX markup.
    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>hi</p>);
        \\}
        \\
        \\fn lt(x: usize, y: usize) bool {
        \\    return x <y
    ;
    try testing.expect((try completeAt(arena, src, @intCast(src.len))) == null);
}

test "completion > zig less-than inside expression block stays null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>{if (x <y
    ;
    try testing.expect((try completeAt(arena, src, @intCast(src.len))) == null);
}

const lsp_text = html.text;

test "text > pos to offset counts utf-16 code units" {
    // `é` is two bytes but one utf-16 code unit, so the byte offset of the
    // character after "Café" is 5 while its utf-16 column is 4.
    const src = "Café x\nsecond\n";

    try testing.expectEqual(
        @as(usize, 5),
        lsp_text.positionToOffset(src, .{ .line = 0, .character = 4 }, .@"utf-16"),
    );
    try testing.expectEqual(
        @as(usize, 4),
        lsp_text.positionToOffset(src, .{ .line = 0, .character = 4 }, .@"utf-8"),
    );
    try testing.expectEqual(
        @as(usize, 5),
        lsp_text.positionToOffset(src, .{ .line = 0, .character = 4 }, .@"utf-32"),
    );
}

test "text > pos to offset handles surrogate pairs" {
    // `🠁` is four bytes and two utf-16 code units.
    const src = "a🠁b\n";

    try testing.expectEqual(
        @as(usize, 5),
        lsp_text.positionToOffset(src, .{ .line = 0, .character = 3 }, .@"utf-16"),
    );
    try testing.expectEqual(
        @as(usize, 5),
        lsp_text.positionToOffset(src, .{ .line = 0, .character = 2 }, .@"utf-32"),
    );
}

test "text > pos to offset clamps to the end of the line" {
    const src = "ab\ncdef\n";

    // A column past the end of line 0 must not spill into line 1.
    try testing.expectEqual(
        @as(usize, 2),
        lsp_text.positionToOffset(src, .{ .line = 0, .character = 40 }, .@"utf-16"),
    );
    try testing.expectEqual(
        @as(usize, 3),
        lsp_text.positionToOffset(src, .{ .line = 1, .character = 0 }, .@"utf-16"),
    );
}

test "text > offset to pos counts utf-16 code units" {
    const src = "Café x\nsecond\n";

    const pos = lsp_text.offsetToPosition(src, 5, .@"utf-16");
    try testing.expectEqual(@as(u32, 0), pos.line);
    try testing.expectEqual(@as(u32, 4), pos.character);

    const bytes = lsp_text.offsetToPosition(src, 5, .@"utf-8");
    try testing.expectEqual(@as(u32, 5), bytes.character);

    // Byte 7 is the newline that ends line 0; line 1 starts at byte 8.
    const eol = lsp_text.offsetToPosition(src, 7, .@"utf-16");
    try testing.expectEqual(@as(u32, 0), eol.line);
    try testing.expectEqual(@as(u32, 6), eol.character);

    const second = lsp_text.offsetToPosition(src, 8, .@"utf-16");
    try testing.expectEqual(@as(u32, 1), second.line);
    try testing.expectEqual(@as(u32, 0), second.character);
}

test "text > offset to pos roundtrips through pos to offset" {
    const src = "<p>Café ↉ x</p>\n<b>🠁</b>\n";

    var offset: usize = 0;
    while (offset <= src.len) : (offset += 1) {
        // Only round-trip codepoint boundaries.
        if (offset < src.len and src[offset] & 0xC0 == 0x80) continue;
        const pos = lsp_text.offsetToPosition(src, offset, .@"utf-16");
        try testing.expectEqual(offset, lsp_text.positionToOffset(src, pos, .@"utf-16"));
    }
}

test "text > byte col to pos counts utf-16 code units" {
    const src = "a🠁b\nCafé x\n";

    const pos = lsp_text.byteColumnToPosition(src, 1, 5, .@"utf-16");
    try testing.expectEqual(@as(u32, 1), pos.line);
    try testing.expectEqual(@as(u32, 4), pos.character);

    try testing.expectEqual(@as(u32, 3), lsp_text.byteColumnToPosition(src, 0, 5, .@"utf-16").character);
    try testing.expectEqual(@as(u32, 2), lsp_text.byteColumnToPosition(src, 0, 5, .@"utf-32").character);
    try testing.expectEqual(@as(u32, 5), lsp_text.byteColumnToPosition(src, 0, 5, .@"utf-8").character);
}

test "text > diagnostic columns are re-encoded" {
    const allocator = testing.allocator;

    const src: [:0]const u8 =
        \\pub fn Page(a: zx.Allocator) zx.Component {
        \\    return (<p @allocator={a}>Café <blnk>x</blnk></p>);
        \\}
    ;
    const parsed = try lang.Ast.parse(allocator, src, .{});
    defer parsed.deinit();
    const result = parsed.value;

    try testing.expect(result.diagnostics.items.len > 0);
    const d = result.diagnostics.items[0];
    try testing.expect(std.mem.find(u8, d.message, "blnk") != null);

    // Columns count bytes; `é` makes them one ahead of utf-16.
    const tag_col: u32 = @intCast(std.mem.find(u8, src, "blnk").? - (std.mem.find(u8, src, "\n").? + 1));
    try testing.expectEqual(tag_col, d.start_column);

    const start = lsp_text.byteColumnToPosition(src, d.start_line, d.start_column, .@"utf-16");
    const end = lsp_text.byteColumnToPosition(src, d.end_line, d.end_column, .@"utf-16");
    try testing.expectEqual(@as(u32, 1), start.line);
    try testing.expectEqual(tag_col - 1, start.character);
    try testing.expectEqual(tag_col - 1 + 4, end.character);
}

test "text > incremental change edits at the utf-16 position" {
    const allocator = testing.allocator;

    const src = "pub fn Page() zx.Component {\n    return (<p>Café </p>);\n}\n";
    // A client using utf-16 asks to insert "x" right before `</p>`. On line 1
    // that is column 20 in utf-16 code units, but byte 21 because of `é`.
    const edited = try lsp_text.applyIncrementalChange(
        allocator,
        src,
        .{
            .start = .{ .line = 1, .character = 20 },
            .end = .{ .line = 1, .character = 20 },
        },
        "x",
        .@"utf-16",
    );
    defer allocator.free(edited);

    try testing.expectEqualStrings(
        "pub fn Page() zx.Component {\n    return (<p>Café x</p>);\n}\n",
        edited,
    );
}

test "text > incremental change replaces a range" {
    const allocator = testing.allocator;

    const src = "<p>Café</p>\n";
    const edited = try lsp_text.applyIncrementalChange(
        allocator,
        src,
        .{
            .start = .{ .line = 0, .character = 3 },
            .end = .{ .line = 0, .character = 7 },
        },
        "Tea",
        .@"utf-16",
    );
    defer allocator.free(edited);

    try testing.expectEqualStrings("<p>Tea</p>\n", edited);
}

test "text > incremental change rejects an inverted range" {
    const allocator = testing.allocator;

    try testing.expectError(error.InvalidRange, lsp_text.applyIncrementalChange(
        allocator,
        "abcdef\n",
        .{
            .start = .{ .line = 0, .character = 4 },
            .end = .{ .line = 0, .character = 1 },
        },
        "x",
        .@"utf-16",
    ));
}

fn zlsView(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    return html.text.zlsView(arena, &try parse(arena, src));
}

test "zlsView of a half-typed tag still shows its code to ZLS" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "const c = (<p id=`i{i}` style=`{card}{if (d) \"x\" else y}`>);", "const c = (.{       i,          card, if (d) \"x\" else y,   }" },
        .{ "fn a() C {\n    return (<p>{pro\n}\nfn b() void {}", "fn a() C {\n    return (.{  pro\n}\nfn b() void {}" },
        .{ "const s = \"a`b`c\"; // `x`", "const s = \"a`b`c\"; // `x`" },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c[0].len, c[1].len);
        try std.testing.expectEqualStrings(c[1], try zlsView(arena, c[0]));
    }
}

test "zlsView turns markup blocks into tuples of their Zig code" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "const c = (<p a={x}>{y}</p>);", "const c = (.{    x,  y,   });" },
        .{ "const c = (<div @{allocator} {class} {..rest}>hi</div>);", "const c = (.{     allocator,  class,    rest,        });" },
        .{ "const c = (<A n=`i{t}` />);", "const c = ( A{     t,   });" },
        .{ "const c = (<ul>{for (xs) |x| (<li>{x}</li>)}</ul>);", "const c = (.{   for (xs) |x| (.{   x,    }),    });" },
        .{ "const c = (<A/>);", "const c = ( A{});" },
        .{ "const c = (<p><A\nb={x}/><ui.Card>{y}</ui.Card></p>);", "const c = (.{  A\n,  x,   ui.Card, y,  ui.Card,   });" },
        .{ "const c = (<\nA />);", "const c = ( \nA{ });" },
        .{ "const c = (<A>{x}</A>);", "const c = ( A{ x,  A});" },
        .{ "const c = (<p>\n  a\n</p>);", "const c = (.{ \n   \n   });" },
    };
    for (cases) |c| {
        const got = try zlsView(arena, c[0]);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

test "styles > ZLS sees the fields of an imported style.zig" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        \\const css = classes(@import("../__css.zig"));
        \\const style = @import("style.zig");
        \\const other = zx.style.css(@import("my_style.zig"));
        \\const both = f(@import("style.zig"), 1);
    , try zlsView(arena_state.allocator(),
        \\const css = classes(@import("../style.zig"));
        \\const style = @import("style.zig");
        \\const other = zx.style.css(@import("my_style.zig"));
        \\const both = f(@import("style.zig"), 1);
    ));
}

test "styles > a class is a string field at the same place" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        \\
        \\          btn: []const u8,
        \\
        \\
        \\          card: []const u8,
    , try html.shadow.Kind.style.shadow(arena_state.allocator(),
        \\pub const prefix = "kit-";
        \\pub const btn: zx.Style = .{
        \\    .display = .flex,
        \\};
        \\pub const card: zx.Style = .{};
        \\const zx = @import("zx");
    ));
}

test "styles > results name the style.zig" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var hover: ?struct { value: []const u8 } = .{ .value = "@import(\"__css.zig\") (__css) [__css](file:///a/__css.zig#L1) block__css" };
    try html.shadow.toOriginal(arena_state.allocator(), &hover);
    try testing.expectEqualStrings("@import(\"style.zig\") (style) [style](file:///a/style.zig#L1) block__css", hover.?.value);
}

test "workers > ZLS sees the functions of a worker.zig given to Worker.of" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        \\const notes = zx.client.Worker.of(@import("../__work.zig"));
        \\const Notes = @import("worker.zig");
        \\const link = zx.client.Worker.preload(@import("worker.zig"));
        \\const other = start(@import("worker.zig"));
    , try zlsView(arena_state.allocator(),
        \\const notes = zx.client.Worker.of(@import("../worker.zig"));
        \\const Notes = @import("worker.zig");
        \\const link = zx.client.Worker.preload(@import("worker.zig"));
        \\const other = start(@import("worker.zig"));
    ));
}

test "workers > a function is a field on the same line, as the page calls it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        \\const Notes = @This();
        \\const zx = @import("zx");
        \\pub const Error = error{SaveFailed};
        \\
        \\pub fn init() !Notes {
        \\    return .{ .db = undefined };
        \\}
        \\/// Adds one.
        \\       add: fn (io: std.Io, body: []const u8) (Error || zx.client.Worker.Error || error{Canceled})!i64,
        \\
        \\
        \\       list: fn (
        \\
        \\gpa: Allocator,
        \\) (error{ A, B } || zx.client.Worker.Error)![]const Note,
        \\       count: fn () zx.client.Worker.Error!u32,
        \\       wait: fn (io: std.Io) (zx.client.Worker.Error || error{Canceled})!void,
        \\
        \\pub fn generic(x: anytype) void {}
        \\
    , try html.shadow.Kind.worker.shadow(arena_state.allocator(),
        \\const Notes = @This();
        \\const zx = @import("zx");
        \\pub const Error = error{SaveFailed};
        \\db: zx.Db,
        \\pub fn init() !Notes {
        \\    return .{ .db = undefined };
        \\}
        \\/// Adds one.
        \\pub fn add(self: *Notes, io: std.Io, body: []const u8) Error!i64 {
        \\    return self.insert(io, body);
        \\}
        \\pub fn list(
        \\    self: *const Notes,
        \\    gpa: Allocator,
        \\) error{ A, B }![]const Note {}
        \\pub fn count(_: Notes) u32 {}
        \\pub fn wait(io: std.Io) void {}
        \\fn insert(self: *Notes) !i64 {}
        \\pub fn generic(x: anytype) void {}
        \\
    ));
}

test "zlsView of a component parses as Zig" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\pub fn Counter(allocator: zx.Allocator, hooks: *zx.Hooks, props: CounterProps) ?zx.Component {
        \\    const count = hooks.state(i32, props.initial);
        \\    return (
        \\        <div @{allocator}>
        \\            <button onclick={hooks.bind(increment, .{count})}>+</button>
        \\            <button>{count}</button>
        \\            <Counter @client initial={0} @fallback={(<p>don't</p>)} />
        \\            {switch (count) { 0 => (<i>zero</i>), else => (<>{count}</>) }}
        \\        </div>
        \\    );
        \\}
        \\pub fn ProductList(allocator: zx.Allocator) zx.Component {
        \\    const products = [_][]const u8{ "Apple", "Banana", "Orange" };
        \\    return (<main @allocator={allocator}><ul>{for (products) |product| (<li>{product}</li>)}</ul></main>);
        \\}
    ;
    const got = try zlsView(arena, src);
    try std.testing.expectEqual(src.len, got.len);
    const got_z = try arena.dupeSentinel(u8, got, 0);
    const tree = try std.zig.Ast.parse(arena, got_z, .{});
    try std.testing.expectEqual(0, tree.errors.len);
}

test "codeAt separates markup from the Zig inside it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\pub fn A(allocator: zx.Allocator) zx.Component {
        \\    const count = 1;
        \\    return (<div @{allocator} class="c" onclick={hooks.bind(inc, .{count})}>Home {count}{for (xs) |x| (<i>{x} item</i>)}</div>);
        \\}
    ;
    const cases = [_]struct { []const u8, u32, bool }{
        .{ "count = 1", 0, false },
        .{ "div @", 1, true },
        .{ "@{allocator}", 2, false },
        .{ "class=", 1, true },
        .{ "onclick", 2, true },
        .{ "hooks.bind", 2, false },
        .{ "Home", 1, true },
        .{ "{count}", 1, false },
        .{ "{count}", 6, false },
        .{ "for (xs)", 6, false },
        .{ "{x}", 1, false },
        .{ "item", 1, true },
    };
    const tree = try parse(arena, src);
    for (cases) |c| {
        const off = offsetOf(src, c[0], c[1]);
        std.testing.expectEqual(c[2], tree.codeAt(off) == null) catch |err| {
            std.debug.print("at \"{s}\"+{d}\n", .{ c[0], c[1] });
            return err;
        };
    }
    const partial = "const c = (<p>{fo";
    try std.testing.expect((try parse(arena, partial)).codeAt(partial.len) != null);
}

test "markup tokens cover the Zig inside .zx markup" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\pub fn A(allocator: zx.Allocator) zx.Component {
        \\    return (<ul @allocator={allocator}>{for (items) |t| (<li id=`i{t}`>{t}</li>)}</ul>);
        \\}
    ;
    const tokens = try html.markup_tokens.markupTokens(arena, &try parse(arena, src));
    var seen: std.ArrayList([]const u8) = .empty;
    for (tokens) |t| try seen.append(arena, try arena.print("{s}:{t}", .{ src[t.start..t.end], t.kind }));
    const joined = try std.mem.join(arena, " ", seen.items);
    try testing.expectEqualStrings("allocator:variable for:keyword items:variable t:parameter t:variable t:variable", joined);
}

test "markup tokens mark comments inside .zx markup" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\// top
        \\const c = (
        \\    <div>
        \\        // <p class="x">{name}</p>
        \\        <b>{x}</b>
        \\    </div>
        \\);
    ;
    const tokens = try html.markup_tokens.markupTokens(arena, &try parse(arena, src));
    var seen: std.ArrayList([]const u8) = .empty;
    for (tokens) |t| try seen.append(arena, try arena.print("{s}:{t}", .{ src[t.start..t.end], t.kind }));
    const joined = try std.mem.join(arena, " ", seen.items);
    try testing.expectEqualStrings("// <p class=\"x\">{name}</p>:comment x:variable", joined);
}

const mdzx_lsp = html.mdzx;
const lsp_types = html.types;

fn mdzxDoc(src: []const u8) !mdzx_lsp.Doc {
    return .{ .source = src, .mapped = try lang.Markdown.transpileMapped(testing.allocator, src, .{}), .encoding = .@"utf-16" };
}

const mdzx_src =
    \\---
    \\name: []const u8,
    \\---
    \\
    \\# Hi <b>{name}</b>
    \\
    \\<Card title={name} />
    \\
;

test "mdzx > positions move between the source and its view" {
    var doc = try mdzxDoc(mdzx_src);
    defer doc.mapped.deinit(testing.allocator);
    const src_pos = html.text.offsetToPosition(mdzx_src, std.mem.find(u8, mdzx_src, "title=").?, .@"utf-16");
    const view_pos = doc.toViewPosition(src_pos).?;
    const view_off = html.text.positionToOffset(doc.view(), view_pos, .@"utf-16");
    try testing.expect(std.mem.startsWith(u8, doc.view()[view_off..], "title="));
    try testing.expectEqual(src_pos, doc.toSourcePosition(view_pos).?);
    // Prose has no view position.
    try testing.expect(doc.toViewPosition(.{ .line = 4, .character = 2 }) == null);
}

test "mdzx > a field use in the body leads back to the field" {
    var doc = try mdzxDoc(mdzx_src);
    defer doc.mapped.deinit(testing.allocator);
    const binding = std.mem.find(u8, doc.view(), "const name = self.name;").?;
    const name_off = binding + "const ".len;
    const r: lsp_types.Range = .{
        .start = html.text.offsetToPosition(doc.view(), name_off, .@"utf-16"),
        .end = html.text.offsetToPosition(doc.view(), name_off + 4, .@"utf-16"),
    };
    const field = mdzx_lsp.bindingField(&doc, r).?;
    const field_off = html.text.positionToOffset(doc.view(), field, .@"utf-16");
    try testing.expect(std.mem.startsWith(u8, doc.view()[field_off..], "name;"));
}

test "mdzx > ranges in generated code are dropped from results" {
    var doc = try mdzxDoc(mdzx_src);
    defer doc.mapped.deinit(testing.allocator);
    const uri = "file:///p.mdzx";
    const fm = std.mem.find(u8, doc.view(), "name: []").?;
    const gen = std.mem.find(u8, doc.view(), "pub fn render").?;
    const loc = struct {
        fn at(d: *const mdzx_lsp.Doc, u: []const u8, off: usize) lsp_types.Location {
            const p = html.text.offsetToPosition(d.view(), off, .@"utf-16");
            return .{ .uri = u, .range = .{ .start = p, .end = p } };
        }
    };
    const items = [_]lsp_types.Location{ loc.at(&doc, uri, fm), loc.at(&doc, uri, gen), loc.at(&doc, "file:///other.zig", gen) };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const kept = try mdzx_lsp.keepMapped(arena_state.allocator(), &doc, uri, lsp_types.Location, &items, true);
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expectEqual(@as(u32, 1), kept[0].range.start.line);
    try testing.expectEqualStrings("file:///other.zig", kept[1].uri);
}

test "mdzx > semantic tokens move to source lines" {
    var doc = try mdzxDoc(mdzx_src);
    defer doc.mapped.deinit(testing.allocator);
    // One token on `title` in the view.
    const off = std.mem.find(u8, doc.view(), "title=").?;
    const p = html.text.offsetToPosition(doc.view(), off, .@"utf-16");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try mdzx_lsp.remapTokens(arena_state.allocator(), &doc, &.{ p.line, p.character, 5, 1, 0 });
    try testing.expectEqualSlices(u32, &.{ 6, 6, 5, 1, 0 }, out);
}

test "mdzx > frontmatter content range" {
    const fm = lang.Markdown.frontmatterSpan(mdzx_src).?;
    try testing.expectEqualStrings("name: []const u8,\n", mdzx_src[fm.start..fm.end]);
    try testing.expect(lang.Markdown.frontmatterSpan("# no frontmatter\n") == null);
}

// -- Component props --

const props_src =
    \\const zx = @import("zx");
    \\const ui = @import("ui.zx");
    \\const CardProps = struct {
    \\    /// Shown in bold.
    \\    title: []const u8,
    \\    count: i32 = 0,
    \\    children: zx.Component,
    \\};
    \\pub fn Card(allocator: zx.Allocator, props: CardProps) zx.Component {
    \\    return (<div @{allocator}>{props.title}</div>);
    \\}
    \\fn Badge(props: struct { label: []const u8 }) zx.Component {
    \\    _ = props;
    \\    return .none;
    \\}
    \\pub fn Page(allocator: zx.Allocator) zx.Component {
    \\    return (<main @{allocator}>
;

const ui_src =
    \\const zx = @import("zx");
    \\pub fn Button(allocator: zx.Allocator, hooks: *zx.Hooks, props: struct { label: []const u8, disabled: bool = false }) zx.Component {
    \\    _ = hooks;
    \\    return (<button @{allocator}>{props.label}</button>);
    \\}
;

fn readUi(_: *anyopaque, _: std.mem.Allocator, path: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, path, "/app/ui.zx")) ui_src else null;
}

fn propsResolver(arena: std.mem.Allocator, src: []const u8) !html.props.Resolver {
    return html.props.Resolver.init(arena, "/app/page.zx", &try parse(arena, src), .{ .readFn = readUi });
}

fn propLabels(arena: std.mem.Allocator, src: []const u8) ![]const []const u8 {
    var r = try propsResolver(arena, src);
    const result = (try html_complete.complete(arena, &try parse(arena, src), @intCast(src.len), &r)) orelse return &.{};
    var labels: std.ArrayList([]const u8) = .empty;
    for (result.completion_list.items) |item| if (item.kind == .Field) try labels.append(arena, item.label);
    return labels.items;
}

test "props > completion lists a component's props, not children" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const labels = try propLabels(arena, props_src ++ "<Card ");
    try testing.expectEqual(2, labels.len);
    try testing.expect(hasLabel(labels, "title") and hasLabel(labels, "count"));
}

test "props > completion reads inline props and imported components" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(hasLabel(try propLabels(arena, props_src ++ "<Badge l"), "label"));
    const ui = try propLabels(arena, props_src ++ "<ui.Button ");
    try testing.expect(hasLabel(ui, "label") and hasLabel(ui, "disabled"));
}

test "props > components of a module" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const module = struct {
        fn read(_: *anyopaque, _: std.mem.Allocator, path: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, path, "/pkg/kit.zig")) return "pub const Button = @import(\"ui.zx\").Button;";
            return if (std.mem.eql(u8, path, "/pkg/ui.zx")) ui_src else null;
        }
        fn modulePath(_: *anyopaque, name: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, name, "kit")) "/pkg/kit.zig" else null;
        }
    };
    const src =
        \\const kit = @import("kit");
        \\const other = @import("other");
        \\pub fn Page(allocator: zx.Allocator) zx.Component {
        \\    return (<main @{allocator}><kit.Button /><other.Button /></main>);
        \\}
    ;
    const tree = try parse(arena, src);
    var r: html.props.Resolver = try .init(arena, "/app/page.zx", &tree, .{ .readFn = module.read, .modulePathFn = module.modulePath });
    const diags = try html.props.check(arena, &r, &tree);
    try testing.expectEqual(1, diags.len);
    try testing.expectEqualStrings("missing required prop `label: []const u8` of `kit.Button`", diags[0].message);
}

fn propMessages(arena: std.mem.Allocator, markup: []const u8) ![]const []const u8 {
    const src = try std.mem.concat(arena, u8, &.{ props_src, markup, "</main>);\n}\n" });
    var r = try propsResolver(arena, src);
    const diags = try html.props.check(arena, &r, &try parse(arena, src));
    const out = try arena.alloc([]const u8, diags.len);
    for (diags, out) |d, *o| o.* = d.message;
    return out;
}

test "props > missing required prop and unknown prop" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(0, (try propMessages(arena, "<Card title=\"a\">x</Card><ui.Button label=\"b\" />")).len);
    // A spread may carry any prop.
    try testing.expectEqual(0, (try propMessages(arena, "<Card {..rest}>x</Card>")).len);
    try testing.expectEqual(0, (try propMessages(arena, "<Card title=\"a\" key={1}>x</Card>")).len);

    const msgs = try propMessages(arena, "<Card titel=\"a\" /><ui.Button />");
    try testing.expectEqual(4, msgs.len);
    try testing.expectEqualStrings("`Card` has no prop `titel`", msgs[0]);
    try testing.expectEqualStrings("missing required prop `title: []const u8` of `Card`", msgs[1]);
    try testing.expectEqualStrings("missing required prop `children: zx.Component` of `Card`", msgs[2]);
    try testing.expectEqualStrings("missing required prop `label: []const u8` of `ui.Button`", msgs[3]);
}

test "props > unresolvable components are left alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(0, (try propMessages(arena, "<Missing a={1} /><zx.Other />")).len);
}

test "props > hover shows the prop's type and doc" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = props_src ++ "<Card title=\"a\">x</Card></main>);\n}\n";
    var r = try propsResolver(arena, src);
    const at = html.props.propAt(&r, &try parse(arena, src), offsetOf(src, "title=\"a\"", 1)) orelse return error.NoHover;
    const md = try at.component.fieldMarkdown(arena, at.field);
    try testing.expect(std.mem.find(u8, md, "title: []const u8") != null);
    try testing.expect(std.mem.find(u8, md, "Shown in bold.") != null);
}
