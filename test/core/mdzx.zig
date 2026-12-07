const std = @import("std");
const testing = std.testing;

const lang = @import("lang");
const Markdown = @import("lang").Markdown;
const ts = @import("tree_sitter");
const mdzx = @import("tree_sitter_mdzx");

fn transpile(source: []const u8) ![]const u8 {
    return Markdown.transpile(testing.allocator, source);
}

test "heading transpiles to h1" {
    const out = try transpile("# Hello\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<h1") != null);
    try testing.expect(std.mem.find(u8, out, "Hello") != null);
}

test "paragraph with emphasis" {
    const out = try transpile("This is *italic* text.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<em>") != null);
    try testing.expect(std.mem.find(u8, out, "italic") != null);
    try testing.expect(std.mem.find(u8, out, "</em>") != null);
}

test "strong emphasis" {
    const out = try transpile("Say **bold** please.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<strong>") != null);
    try testing.expect(std.mem.find(u8, out, "bold") != null);
}

test "strikethrough" {
    const out = try transpile("Not ~~gone~~ yet.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<s>") != null);
    try testing.expect(std.mem.find(u8, out, "gone") != null);
}

test "inline code" {
    const out = try transpile("Use `code` here.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<code>") != null);
    try testing.expect(std.mem.find(u8, out, "code") != null);
}

test "inline link" {
    const out = try transpile("Go [home](https://example.com).\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<a href=\"https://example.com\" target=\"_blank\" rel=\"noopener noreferrer\">") != null);
    try testing.expect(std.mem.find(u8, out, "home") != null);
}

test "image" {
    const out = try transpile("![alt](https://example.com/a.png)\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<img") != null);
    try testing.expect(std.mem.find(u8, out, "src=\"https://example.com/a.png\"") != null);
    try testing.expect(std.mem.find(u8, out, "alt=\"alt\"") != null);
}

test "thematic break" {
    const out = try transpile("***\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<hr") != null);
}

test "fenced code block" {
    const out = try transpile(
        \\```zig
        \\const x = 1;
        \\```
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<pre") != null);
    try testing.expect(std.mem.find(u8, out, "language-zig") != null);
    try testing.expect(std.mem.find(u8, out, "const x = 1;") != null);
    // Closing fence must not appear inside the code element
    try testing.expect(std.mem.find(u8, out, "1;```") == null);
    try testing.expect(std.mem.find(u8, out, "1;\n```") == null);
}

test "markdown without fields renders at comptime" {
    const out = try transpile("# Hi\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "pub fn render(_: @This()) @import(\"zx\").Component {") != null);
    try testing.expect(std.mem.find(u8, out, "@allocator") == null);
    try testing.expect(std.mem.find(u8, out, "pub fn Page(") == null);
}

test "fields bind as constants and render takes an allocator" {
    const out = try transpile(
        \\---
        \\title: []const u8,
        \\unused: u8 = 0,
        \\---
        \\
        \\# Hi
        \\
        \\<>{title}</>
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "pub fn render(self: @This(), zx_allocator: @import(\"zx\").Allocator) @import(\"zx\").Component {") != null);
    try testing.expect(std.mem.find(u8, out, "    const title = self.title;\n") != null);
    try testing.expect(std.mem.find(u8, out, "const unused") == null);
    try testing.expect(std.mem.find(u8, out, "<div @allocator={zx_allocator}>") != null);
}

test "fields the body never names leave self unnamed" {
    const out = try transpile("---\nctx: u8,\n---\n\nPlain `ctx` and <b>ctx</b> text.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "pub fn render(_: @This(), zx_allocator:") != null);
    try testing.expect(std.mem.find(u8, out, "const ctx") == null);
}

test "member access and field initializers are not bindings" {
    const out = try transpile("---\nname: u8,\n---\n\n<Card title={other.name} v={.{ .name = 1 }} />\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "const name") == null);
}

test "fields used in inline elements and attributes bind" {
    const out = try transpile(
        \\---
        \\a: u8,
        \\b: u8,
        \\c: u8,
        \\d: u8,
        \\---
        \\
        \\Inline <>{a}</>, <code>{b}</code>, <a href={c}>link</a> and
        \\
        \\<ul>
        \\    {for (d) |item| (<li>{item}</li>)}
        \\</ul>
        \\
    );
    defer testing.allocator.free(out);
    for ([_][]const u8{ "a", "b", "c", "d" }) |name| {
        const line = try std.fmt.allocPrint(testing.allocator, "const {s} = self.{s};", .{ name, name });
        defer testing.allocator.free(line);
        try testing.expect(std.mem.find(u8, out, line) != null);
    }
}

test "components make render take an allocator" {
    const out = try transpile("<Button label=\"Go\" />\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "pub fn render(_: @This(), zx_allocator:") != null);
    try testing.expect(std.mem.find(u8, out, "@allocator={zx_allocator}") != null);
}

test "inline components make render take an allocator" {
    const out = try transpile("## Title <Badge /> {#title}\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "zx_allocator") != null);
}

test "author Page is kept and calls render" {
    const out = try transpile(
        \\---
        \\const zx = @import("zx");
        \\ctx: zx.PageContext,
        \\pub fn Page(ctx: zx.PageContext) zx.Component {
        \\    return (@This(){ .ctx = ctx }).render(ctx.arena);
        \\}
        \\---
        \\
        \\<>{ctx.request.pathname}</>
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "pub fn Page(ctx: zx.PageContext)") != null);
    try testing.expect(std.mem.find(u8, out, "const ctx = self.ctx;") != null);
}

test "user-declared render is an error" {
    const result = transpile(
        \\---
        \\pub fn render(allocator: @import("zx").Allocator) @import("zx").Component {
        \\    _ = allocator;
        \\    return undefined;
        \\}
        \\---
        \\
        \\# Hi
        \\
    );
    try testing.expectError(error.UserDeclaredRender, result);
}

test "pure md rejects zx embeds" {
    const result = Markdown.transpileWithOptions(testing.allocator,
        \\# Hi
        \\
        \\<Button />
        \\
    , .{ .pure_md = true });
    try testing.expectError(error.PureMdEmbed, result);
}

test "pure md keeps inline braces and tags as text" {
    const out = try Markdown.transpileWithOptions(testing.allocator, "Use {expressions} or <b>tags</b>.\n", .{ .pure_md = true });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "{\"{\"}{\"expressions} or \"}") != null);
    try testing.expect(std.mem.find(u8, out, "{\"<b>tags</b>\"}") != null);
    try testing.expect(std.mem.find(u8, out, "pub fn render(_: @This())") != null);
}

test "unordered list" {
    const out = try transpile(
        \\- one
        \\- two
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<ul") != null);
    try testing.expect(std.mem.find(u8, out, "<li") != null);
    try testing.expect(std.mem.find(u8, out, "one") != null);
}

test "ordered list" {
    const out = try transpile(
        \\1. first
        \\2. second
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<ol") != null);
    try testing.expect(std.mem.find(u8, out, "first") != null);
}

test "block quote" {
    const out = try transpile(
        \\> quoted
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<blockquote") != null);
    try testing.expect(std.mem.find(u8, out, "quoted") != null);
}

test "multiple headings" {
    const out = try transpile("# A\n\n## B\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<h1") != null);
    try testing.expect(std.mem.find(u8, out, "<h2") != null);
}

test "zx component block" {
    const out = try transpile("<Button label=\"Go\" />\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<Button") != null);
    try testing.expect(std.mem.find(u8, out, "label=\"Go\"") != null);
}

test "frontmatter zig decls preserved" {
    const src =
        \\---
        \\pub const title = "Hi";
        \\---
        \\
        \\# Body
        \\
    ;
    const out = try transpile(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "pub const title = \"Hi\";") != null);
    try testing.expect(std.mem.find(u8, out, "<h1") != null);
    try testing.expect(std.mem.find(u8, out, "Body") != null);
}

test "dual grammar, block leaves opaque inline, inline parses emphasis" {
    const source = "Hello *world*.\n";
    const parser = ts.Parser.create();
    defer parser.destroy();

    parser.setLanguage(ts.Language.fromRaw(mdzx.language())) catch unreachable;
    const block = parser.parseString(source, null) orelse unreachable;
    defer block.destroy();

    const root = block.rootNode();
    try testing.expectEqualStrings("source_file", root.kind());

    var found_inline: ?ts.Node = null;
    var i: u32 = 0;
    while (i < root.childCount()) : (i += 1) {
        const child = root.child(i) orelse continue;
        if (std.mem.eql(u8, child.kind(), "paragraph")) {
            var j: u32 = 0;
            while (j < child.childCount()) : (j += 1) {
                const gc = child.child(j) orelse continue;
                if (std.mem.eql(u8, gc.kind(), "inline")) {
                    found_inline = gc;
                    break;
                }
            }
        }
    }
    const inline_node = found_inline orelse return error.NoInlineNode;

    var has_emphasis_in_block = false;
    var k: u32 = 0;
    while (k < inline_node.childCount()) : (k += 1) {
        const c = inline_node.child(k) orelse continue;
        if (std.mem.eql(u8, c.kind(), "emphasis")) has_emphasis_in_block = true;
    }
    try testing.expect(!has_emphasis_in_block);

    parser.setLanguage(ts.Language.fromRaw(mdzx.inlineLanguage())) catch unreachable;
    const range = inline_node.range();
    try parser.setIncludedRanges(&.{range});
    const inline_tree = parser.parseString(source, null) orelse unreachable;
    defer inline_tree.destroy();

    const inline_root = inline_tree.rootNode();
    var saw_emphasis = false;
    var n: u32 = 0;
    while (n < inline_root.childCount()) : (n += 1) {
        const c = inline_root.child(n) orelse continue;
        if (std.mem.eql(u8, c.kind(), "emphasis")) saw_emphasis = true;
    }
    try testing.expect(saw_emphasis);
}

test "fixture basic.mdzx" {
    const source = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "test/data/mdzx/basic.mdzx",
        testing.allocator,
        .limited(64 * 1024),
    );
    defer testing.allocator.free(source);
    const out = try transpile(source);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<h1") != null);
}

test "braces in fenced code stay literal" {
    const out = try transpile(
        \\```ts
        \\type Point = { x: number };
        \\```
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "type Point") != null);
    try testing.expect(std.mem.find(u8, out, "<pre") != null);
    try testing.expect(std.mem.find(u8, out, "language-ts") != null);
    // Whole fence content wrapped as a ZX string expression
    try testing.expect(std.mem.find(u8, out, "{\"type Point") != null);
}

test "braces in inline code are zx-escaped" {
    const out = try transpile("Use `{expressions}` here.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<code>") != null);
    try testing.expect(std.mem.find(u8, out,
        \\{"{expressions}"}
    ) != null);
    try testing.expect(std.mem.find(u8, out, "<code>{expressions}</code>") == null);
}

test "paragraph keeps plain text around markup" {
    const out = try transpile("Use **bold**, *italic*, and `code`.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "Use ") != null);
    try testing.expect(std.mem.find(u8, out, "<strong>") != null);
    try testing.expect(std.mem.find(u8, out, ", ") != null);
    try testing.expect(std.mem.find(u8, out, "<em>") != null);
    try testing.expect(std.mem.find(u8, out, " and ") != null);
    try testing.expect(std.mem.find(u8, out, "<code>") != null);
}

test "backslash escapes preserve surrounding text" {
    const out = try transpile("Escaped: \\*not emphasis\\*\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "Escaped: ") != null);
    try testing.expect(std.mem.find(u8, out, "not emphasis") != null);
    try testing.expect(std.mem.find(u8, out, "<em>") == null);
}

test "ampersand in heading is not double-escaped" {
    const out = try transpile("## Quote & break\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<h2") != null);
    // Emitted as a ZX string expr with a raw `&` (runtime escapes once)
    try testing.expect(std.mem.find(u8, out, "Quote & break") != null);
    try testing.expect(std.mem.find(u8, out, "&amp;amp;") == null);
    try testing.expect(std.mem.find(u8, out, "{\"Quote & break\"}") != null);
}

test "block quote keeps nested lines without leaking markers" {
    const out = try transpile(
        \\> first line
        \\>
        \\> second line
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<blockquote") != null);
    try testing.expect(std.mem.find(u8, out, "first line") != null);
    try testing.expect(std.mem.find(u8, out, "second line") != null);
    try testing.expect(std.mem.find(u8, out, "&amp;gt;") == null);
    // Contiguous quote lines should not leave a marker glued to body text
    try testing.expect(std.mem.find(u8, out, "> second") == null);
}

test "inline link at line start is not a link-ref definition" {
    const out = try transpile("[Back to MDZX example](/examples/md)\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<a href=\"/examples/md\">") != null);
    try testing.expect(std.mem.find(u8, out, "Back to MDZX example") != null);
}

test "task list markers become checkboxes" {
    const out = try transpile(
        \\- [x] Task done
        \\- [ ] Task open
        \\
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "type=\"checkbox\"") != null);
    try testing.expect(std.mem.find(u8, out, "checked=\"\"") != null);
    try testing.expect(std.mem.find(u8, out, "Task done") != null);
    try testing.expect(std.mem.find(u8, out, "Task open") != null);
    try testing.expect(std.mem.find(u8, out, "[x] Task") == null);
}

test "multiple fenced blocks" {
    const out = try transpile(
        \\```js
        \\console.log(1);
        \\```
        \\
        \\```ts
        \\type Point = { x: number };
        \\```
        \\
    );
    defer testing.allocator.free(out);
    var n: usize = 0;
    var rest: []const u8 = out;
    while (std.mem.find(u8, rest, "<pre")) |i| {
        n += 1;
        rest = rest[i + 4 ..];
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(std.mem.find(u8, out, "language-js") != null);
    try testing.expect(std.mem.find(u8, out, "language-ts") != null);
    try testing.expect(std.mem.find(u8, out, "console.log(1);") != null);
    try testing.expect(std.mem.find(u8, out, "type Point") != null);
}

// Ensure lang module exports Markdown
comptime {
    _ = lang;
}

test "heading id adds anchor link" {
    const out = try transpile("## Components {#creating-components}\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<h2 id=\"creating-components\"") != null);
    try testing.expect(std.mem.find(u8, out, "<a href=\"#creating-components\" class=\"heading-anchor\">{\"Components\"}</a></h2>") != null);
}

test "heading id keeps inline elements" {
    const out = try transpile("#### Server Actions <Experimental /> {#server-actions}\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<Experimental />") != null);
    try testing.expect(std.mem.find(u8, out, "{#") == null);
    try testing.expect(std.mem.find(u8, out, "<h4 id=\"server-actions\"") != null);
    try testing.expect(std.mem.find(u8, out, "<a href=\"#server-actions\"") != null);
}

test "inline elements and fragments pass through" {
    const out = try transpile("Ziex <code>{zx.info.version}</code> needs <>{ctx.name}</>, not `{x}`.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<code>{zx.info.version}</code>") != null);
    try testing.expect(std.mem.find(u8, out, "<>{ctx.name}</>") != null);
    try testing.expect(std.mem.find(u8, out, "<code>{\"{x}\"}</code>") != null);
}

test "braces in prose are plain text" {
    const out = try transpile("---\nname: u8,\n---\n\nUse {name} or {#not-an-id} here.\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "const name") == null);
    try testing.expect(std.mem.find(u8, out, "{\"name}") != null);
    try testing.expect(std.mem.find(u8, out, "{\"{#not-an-id}\"}") != null);
}

test "block fragment is zx" {
    const out = try transpile("---\nname: u8,\n---\n\n<>{name}</>\n\n{name}\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "const name = self.name;") != null);
    try testing.expect(std.mem.find(u8, out, "<>{name}</>") != null);
    try testing.expect(std.mem.find(u8, out, "<p>") != null);
}

test "link text keeps code spans" {
    const out = try transpile("[`page.zx`](#file-page)\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<a href=\"#file-page\"><code>{\"page.zx\"}</code></a>") != null);
}

test "lone bang before a link stays text" {
    const out = try transpile("Done! See [home](/).\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<img") == null);
    try testing.expect(std.mem.find(u8, out, "<a href=\"/\">") != null);
}

test "external links open in a new tab, braces in urls are literal" {
    const out = try transpile("---\nbase: u8,\n---\n\n[a](https://x.dev) [b](/users/{base}) [c](/local)\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<a href=\"https://x.dev\" target=\"_blank\" rel=\"noopener noreferrer\">") != null);
    try testing.expect(std.mem.find(u8, out, "<a href=\"/users/{base}\">") != null);
    try testing.expect(std.mem.find(u8, out, "const base") == null);
    try testing.expect(std.mem.find(u8, out, "<a href=\"/local\">") != null);
}

test "pipe table" {
    const out = try transpile("| A | B |\n| --- | :-: |\n| `x` | y z |\n| 1 | 2 |\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<thead><tr><th>{\"A\"}</th><th>{\"B\"}</th></tr></thead><tbody>") != null);
    try testing.expect(std.mem.find(u8, out, "<td><code>{\"x\"}</code></td><td>{\"y z\"}</td>") != null);
    try testing.expect(std.mem.find(u8, out, "<td>{\"2\"}</td></tr></tbody></table>") != null);
}

test "alert becomes callout" {
    const out = try transpile("> [!NOTE]\n> **Note:** one\n> two\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.find(u8, out, "<div class=\"callout note\"") != null);
    try testing.expect(std.mem.find(u8, out, "<strong>{\"Note:\"}</strong>{\" \"}{\"one\"}{\" \"}{\"two\"}</div>") != null);
    try testing.expect(std.mem.find(u8, out, "<blockquote>") == null);
    try testing.expect(std.mem.find(u8, out, "<br />") == null);
}

fn expectMapped(m: Markdown.Mapped, src: []const u8, needle: []const u8) !void {
    const s = std.mem.find(u8, src, needle).?;
    const o = m.toOut(s) orelse return error.Unmapped;
    try testing.expectEqualStrings(needle, m.source[o..][0..needle.len]);
    try testing.expectEqual(s, m.toSrc(o).?);
}

test "mapped transpile tracks frontmatter, blocks and inline elements" {
    const src =
        \\---
        \\name: []const u8,
        \\---
        \\
        \\# Hi <b>{name}</b>
        \\
        \\<Card title={name} />
        \\
    ;
    var m = try Markdown.transpileMapped(testing.allocator, src, .{});
    defer m.deinit(testing.allocator);
    try expectMapped(m, src, "name: []const u8");
    try expectMapped(m, src, "<b>{name}</b>");
    try expectMapped(m, src, "<Card title={name}");
    try testing.expect(m.toOut(std.mem.find(u8, src, "# Hi").?) == null);
}

test "mapped transpile splits around the injected allocator" {
    const src = "<Card title=\"x\" />\n";
    var m = try Markdown.transpileMapped(testing.allocator, src, .{});
    defer m.deinit(testing.allocator);
    try expectMapped(m, src, "<Card title=\"x\" ");
    try expectMapped(m, src, "/>");
    try testing.expect(std.mem.find(u8, m.source, "@allocator={zx_allocator}") != null);
}
