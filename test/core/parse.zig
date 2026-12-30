const std = @import("std");
const testing = std.testing;
const lang = @import("lang");

fn expectFormatted(source: [:0]const u8, expected: []const u8) !void {
    var result = try lang.Ast.fmt(testing.allocator, source);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings(expected, result.source orelse return error.HasDiagnostics);
}

fn expectTranspiled(source: [:0]const u8, needles: []const []const u8) !void {
    const parsed = try lang.Ast.parse(testing.allocator, source, .{});
    defer parsed.deinit();
    const result = parsed.value;
    try testing.expectEqual(0, result.diagnostics.items.len);
    var zig: std.zig.Ast = try .parse(testing.allocator, result.zig_source, .{ .mode = .zig });
    defer zig.deinit(testing.allocator);
    try testing.expectEqual(0, zig.errors.len);
    for (needles) |needle| {
        if (std.mem.find(u8, result.zig_source, needle) != null) continue;
        std.debug.print("no `{s}` in:\n{s}\n", .{ needle, result.zig_source });
        return error.NotFound;
    }
}

test "an unclosed tag is one error and leaves the next declaration alone" {
    const source =
        \\fn A() zx.Component {
        \\    return (<div><p>a</p>);
        \\}
        \\fn B() zx.Component {
        \\    return (<b>b</b>);
        \\}
    ;
    var tree = try lang.Parse.parse(testing.allocator, source, .zx);
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(1, tree.errors.len);
    try testing.expectEqualStrings("'<div>' is never closed", tree.errors[0].message);
    try testing.expectEqualStrings("div", tree.text(tree.errors[0].span));
    try testing.expectEqual(2, tree.root.blocks.len);
    try testing.expectEqualStrings("(<b>b</b>)", tree.text(tree.root.blocks[1].span));
}

test "a syntax error in embedded Zig is positioned in the file" {
    const source = "const a = (<p>{x +}</p>);";
    var tree = try lang.Parse.parse(testing.allocator, source, .zx);
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(1, tree.errors.len);
    try testing.expectEqual(std.mem.find(u8, source, "+}").? + 1, tree.errors[0].span.start);
}

test "malformed tag and builtin names are one error each" {
    for ([_][3][:0]const u8{
        .{ "const a = (<Foo. />);", "invalid tag name 'Foo.'", "Foo." },
        .{ "const a = (<a..b></a..b>);", "invalid tag name 'a..b'", "a..b" },
        .{ "const a = (<p @ />);", "expected an attribute name after '@'", "@" },
        .{ "const a = (<p @1a={b} />);", "expected an attribute name after '@'", "@1a" },
    }) |case| {
        var tree = try lang.Parse.parse(testing.allocator, case[0], .zx);
        defer tree.deinit(testing.allocator);
        try testing.expectEqual(1, tree.errors.len);
        try testing.expectEqualStrings(case[1], tree.errors[0].message);
        try testing.expectEqualStrings(case[2], tree.text(tree.errors[0].span));
    }
}

test "markup may directly follow a keyword" {
    const source =
        \\fn A(x: bool) zx.Component {
        \\    if (x) return(<p>a</p>);
        \\    return(<p>{if (x)(<b>b</b>)else(<i>c</i>)}</p>);
        \\}
    ;
    try expectTranspiled(source, &.{ "return _zx", "else _zx" });
    try expectFormatted(source,
        \\fn A(x: bool) zx.Component {
        \\    if (x) return (<p>a</p>);
        \\    return (<p>{if (x) (<b>b</b>) else (<i>c</i>)}</p>);
        \\}
        \\
    );
}

test "markup in any expression is transpiled" {
    try expectTranspiled("const a = (<p>{(wrap(.{(<b>x</b>)}))}</p>);", &.{ "wrap(", ".b," });
    try expectTranspiled("const a = (<A b={pick(x, (<br />))} />);", &.{ "pick(", ".br," });
}

test "fmt keeps the whole loop" {
    const source =
        \\const a = (<ul>{inline for (xs) |x| (<li>{x}</li>)}</ul>);
        \\const b = (<ul>{for (xs) |x| (<li>{x}</li>) else (<p>none</p>)}</ul>);
        \\
    ;
    try expectFormatted(source, source);
}

test "fmt drops lines of whitespace" {
    const formatted =
        \\const a = (
        \\    <main>
        \\        <b>x</b> <i>y</i>
        \\    </main>
        \\);
        \\
    ;
    try expectFormatted("const a = (\n    <main> \n        <b>x</b> <i>y</i>\n   \n    </main>\n);\n", formatted);
    try expectFormatted(formatted, formatted);
}

test "highlight as html" {
    const html = try lang.Highlight.html(testing.allocator, "const a = (<p id=\"x\">{b}</p>); // c", .{ .class_prefix = "hl-" });
    defer testing.allocator.free(html);
    try testing.expectEqualStrings("<span class='hl-keyword'>const</span> <span class='hl-variable'>a</span> " ++
        "<span class='hl-operator'>=</span> <span class='hl-punctuation'>(</span>" ++
        "<span class='hl-punctuation'>&lt;</span><span class='hl-tag'>p</span> <span class='hl-attribute'>id</span>" ++
        "<span class='hl-punctuation'>=</span><span class='hl-string'>&quot;x&quot;</span>" ++
        "<span class='hl-punctuation'>&gt;</span><span class='hl-punctuation'>{</span>" ++
        "<span class='hl-variable'>b</span><span class='hl-punctuation'>}</span>" ++
        "<span class='hl-punctuation'>&lt;/</span><span class='hl-tag'>p</span>" ++
        "<span class='hl-punctuation'>&gt;</span><span class='hl-punctuation'>)</span>" ++
        "<span class='hl-punctuation'>;</span> <span class='hl-comment'>// c</span>", html);

    const unprefixed = try lang.Highlight.html(testing.allocator, "a", .{});
    defer testing.allocator.free(unprefixed);
    try testing.expectEqualStrings("<span class='variable'>a</span>", unprefixed);
}

fn expectKinds(source: []const u8, expected: []const u8) !void {
    const tokens = try lang.Highlight.tokens(testing.allocator, source);
    defer testing.allocator.free(tokens);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (tokens) |token| switch (token.kind) {
        .punctuation, .operator, .keyword => {},
        else => try out.writer.print("{s}:{t} ", .{ source[token.start..token.end], token.kind }),
    };
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.written(), " "));
}

test "highlight kinds" {
    try expectKinds("fn f(a: zx.Allocator, b: T) !u8 {}", "f:function a:parameter zx:variable Allocator:type b:parameter T:type u8:type");
    try expectKinds("const A = .{ .type = null, .b = .c, .d = e.type };", "A:type type:property null:literal b:property c:constant d:property e:variable type:property");
    try expectKinds("const a = b() catch |err| c.d(err, MAX);", "a:variable b:function err:parameter c:variable d:function err:variable MAX:variable");
    try expectKinds("const a = \"x\\n\\u{1f}y\" ++ '\\'';", "a:variable \"x:string \\n:escape \\u{1f}:escape y\":string ':string \\':escape ':string");
    try expectKinds("const a =\n    \\\\x \\n\n    \\\\\n;", "a:variable \\\\:delimiter x \\n:string \\\\:delimiter");
    try expectKinds("const a = blk: { break :blk @min(1, 2.5); };", "a:variable blk:label blk:label @min:builtin 1:number 2.5:number");
    try expectKinds("const a = (<ui.Card @client {b}><i /></ui.Card>);", "a:variable ui.Card:component @client:builtin b:variable i:tag ui.Card:component");
}
