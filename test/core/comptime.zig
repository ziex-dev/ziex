const std = @import("std");
const zx = @import("zx");

const testing = std.testing;
const Component = zx.Component;
const x = zx.x;
const tree = zx.server.tree;

// #230: comptime props on allocator components

const LabelProps = struct { label: []const u8 = "Count", key: ?u32 = null };
fn Labeled(allocator: std.mem.Allocator, p: LabelProps) Component {
    _ = allocator;
    return .{ .text = p.label };
}

test "comptime props > only the box is allocated" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const a = fa.allocator();
    var ctx = x.allocInit(a, .{});

    const c = ctx.cmp(Labeled, .{}, .{ .label = "static", .key = 1 });
    defer c.deinit(a);
    try testing.expectEqual(1, fa.allocations);
    try testing.expect(c.@"fn".vtable.static);
    try testing.expectEqualStrings("static", (try c.@"fn".call()).text);
}

test "comptime props > runtime props still allocate props and key" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const a = fa.allocator();
    var ctx = x.allocInit(a, .{});

    var label: []const u8 = "runtime";
    _ = &label;
    const c = ctx.cmp(Labeled, .{}, .{ .label = label, .key = 1 });
    defer c.deinit(a);
    try testing.expectEqual(3, fa.allocations);
    try testing.expect(!c.@"fn".vtable.static);
    try testing.expectEqualStrings("runtime", (try c.@"fn".call()).text);
}

test "comptime props > key matches the runtime key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = x.allocInit(arena.allocator(), .{});

    var label: []const u8 = "runtime";
    _ = &label;
    const static = ctx.cmp(Labeled, .{}, .{ .label = "a", .key = 42 });
    const runtime = ctx.cmp(Labeled, .{}, .{ .label = label, .key = 42 });
    try testing.expectEqualStrings(runtime.@"fn".key.?, static.@"fn".key.?);
}

test "comptime props > same props share one static value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = x.allocInit(arena.allocator(), .{});

    const first = ctx.cmp(Labeled, .{}, .{ .label = "same" });
    const second = ctx.cmp(Labeled, .{}, .{ .label = "same" });
    const other = ctx.cmp(Labeled, .{}, .{ .label = "other" });
    try testing.expectEqual(first.@"fn".data, second.@"fn".data);
    try testing.expect(first.@"fn".data != other.@"fn".data);
}

// #231: comptime components

fn Badge() Component {
    var _zx = x.init(.{});
    return _zx.ele(.span, .{
        .attributes = _zx.attrs(.{
            _zx.attr(null, "class", "badge"),
            _zx.attr(null, "hidden", false),
            _zx.attr(null, "data-n", 7),
        }),
        .children = _zx.chs(.{
            _zx.txt("hi"),
            _zx.fmt("{d}", .{42}),
        }),
    });
}

const CardProps = struct { title: []const u8, level: u8 = 2 };
fn Card(props: CardProps) Component {
    var _zx = x.init(.{});
    return _zx.ele(.section, .{
        .attributes = _zx.attrsM(.{
            _zx.attr(null, "id", "base"),
            _zx.attrSpr(.{ .id = props.title, .title = props.title }),
        }),
        .children = _zx.chs(.{
            _zx.expr(props.title),
            _zx.expr(props.level),
            _zx.cmp(Badge, .{}, .{}),
            _zx.expr([_]Component{ _zx.txt("a"), _zx.txt("b") }),
        }),
        .fallback = _zx.ptr(_zx.txt("loading")),
    });
}

fn Fallible() !?Component {
    var _zx = x.init(.{});
    return _zx.ele(.p, .{});
}

fn render(allocator: std.mem.Allocator, c: Component) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    try c.render(&aw.writer, .{});
    return aw.toOwnedSlice();
}

test "comptime component > builds the tree without allocating" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var ctx = x.allocInit(fa.allocator(), .{});

    const c = ctx.cmp(Badge, .{}, .{});
    try testing.expectEqual(0, fa.allocations);
    try testing.expectEqual(.span, c.element.tag);
    try testing.expectEqual(2, c.element.attributes.?.len);
    try testing.expectEqualStrings("42", c.element.children.?[1].text);
}

test "comptime component > tree is shared static data" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = x.allocInit(arena.allocator(), .{});

    const first = ctx.cmp(Card, .{}, .{ .title = "t" });
    const second = ctx.cmp(Card, .{}, .{ .title = "t" });
    try testing.expectEqual(first.element.children.?.ptr, second.element.children.?.ptr);
}

test "comptime component > props, nesting, spread and fallback render" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    const c = ctx.cmp(Card, .{}, .{ .title = "Hello" });
    try testing.expectEqualStrings("loading", c.element.fallback.?.text);
    try testing.expectEqualStrings(
        \\<section id="Hello" title="Hello">Hello2<span class="badge" data-n="7">hi42</span>ab</section>
    , try render(a, c));
}

test "comptime component > optional error return type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = x.allocInit(arena.allocator(), .{});

    const c = ctx.cmp(Fallible, .{}, .{});
    try testing.expectEqual(.p, c.element.tag);
}

// Copy-on-write tree lookup over static subtrees

fn Head(allocator: std.mem.Allocator) Component {
    var _zx = x.allocInit(allocator, .{});
    return _zx.ele(.head, .{});
}

test "tree > a miss in a static tree copies nothing" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var ctx = x.allocInit(fa.allocator(), .{});

    var root = ctx.cmp(Card, .{}, .{ .title = "t" });
    const children = root.element.children.?;
    try testing.expectEqual(null, tree.getElementByName(&root, fa.allocator(), testing.io, .body));
    try testing.expectEqual(0, fa.allocations);
    try testing.expectEqual(children.ptr, root.element.children.?.ptr);
}

test "tree > a hit in a static tree copies only the path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fa: std.testing.FailingAllocator = .init(arena.allocator(), .{});
    var ctx = x.allocInit(fa.allocator(), .{});

    var root = ctx.cmp(Card, .{}, .{ .title = "t" });
    const static_children = root.element.children.?;
    const found = tree.getElementByName(&root, fa.allocator(), testing.io, .span) orelse return error.NotFound;
    try testing.expectEqualStrings("badge", found.element.attributes.?[0].value.?);
    // The match is mutable (callers append to it), so its level is copied once.
    try testing.expectEqual(1, fa.allocations);
    try testing.expect(found == &root.element.children.?[2]);
    try testing.expect(static_children.ptr != root.element.children.?.ptr);
    try testing.expectEqual(static_children.ptr, ctx.cmp(Card, .{}, .{ .title = "t" }).element.children.?.ptr);
}

test "tree > resolves a function component on the path, keeps static siblings shared" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    const body = ctx.cmp(Badge, .{}, .{});
    var root = ctx.ele(.html, .{ .children = ctx.chs(.{ ctx.cmp(Head, .{}, .{}), body }) });
    const original = root.element.children.?;

    const head = tree.getElementByName(&root, a, testing.io, .head) orelse return error.NotFound;
    try testing.expectEqual(.head, head.element.tag);
    try testing.expect(head == &root.element.children.?[0]);
    // The changed level is a copy; the original slice and static sibling are untouched.
    try testing.expect(original.ptr != root.element.children.?.ptr);
    try testing.expect(original[0] == .@"fn");
    try testing.expectEqual(body.element.children.?.ptr, root.element.children.?[1].element.children.?.ptr);
}

test "tree > looking for head and body calls no component in the page" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    var page = ctx.ele(.main, .{ .children = ctx.chs(.{ctx.cmp(Head, .{}, .{})}) });
    try testing.expectEqual(null, tree.getElementByName(&page, a, testing.io, .body));
    try testing.expect(page.element.children.?[0] == .@"fn");

    var document = ctx.ele(.html, .{ .children = ctx.chs(.{ctx.ele(.body, .{ .children = ctx.chs(.{ctx.cmp(Head, .{}, .{})}) })}) });
    try testing.expectEqual(null, tree.getElementByName(&document, a, testing.io, .head));
    try testing.expect(document.element.children.?[0].element.children.?[0] == .@"fn");
}

// Comptime pages: `pub fn Page() zx.Component`

const fixture = @import("../data/component/comptime_page.zig");

test "comptime page > router builds it at compile time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The comptime branch never reads the context.
    const handler = zx.server.App.page(struct {
        pub const Page = fixture.StaticPage;
    });
    const first = try handler(undefined, null, null);
    const second = try handler(undefined, null, null);
    try testing.expectEqual(.html, first.element.tag);
    try testing.expectEqual(first.element.children.?.ptr, second.element.children.?.ptr);

    const html = try render(a, first);
    try testing.expect(std.mem.startsWith(u8, html, "<html lang=\"en\"><head><meta charset=\"utf-8\"><title>SSR benchmark</title></head>"));
    try testing.expect(std.mem.indexOf(u8, html, "<li class=\"item\"><span>Item 999</span><b>2997</b></li></ul></body></html>") != null);
    try testing.expectEqual(1000, std.mem.count(u8, html, "<li class=\"item\">"));
}

// Comptime layouts: `pub fn Layout(children: zx.Component) zx.Component`

fn Shell(children: Component) Component {
    var _zx = x.init(.{});
    return _zx.ele(.html, .{ .children = _zx.chs(.{
        _zx.ele(.head, .{ .children = _zx.chs(.{_zx.ele(.title, .{ .children = _zx.chs(.{_zx.txt("Site")}) })}) }),
        _zx.ele(.body, .{ .children = _zx.chs(.{
            _zx.ele(.nav, .{ .children = _zx.chs(.{_zx.txt("menu")}) }),
            _zx.ele(.main, .{ .children = _zx.chs(.{_zx.expr(children)}) }),
        }) }),
    }) });
}

fn Passthrough(children: Component) Component {
    return children;
}

test "comptime layout > records the path to children" {
    const s = comptime x.slotted(Shell);
    try testing.expectEqualSlices(usize, &.{ 1, 1, 0 }, s.paths[0]);
    try testing.expectEqual(0, (comptime x.slotted(Passthrough)).paths[0].len);
}

test "comptime layout > fill copies only the path, shares the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fa: std.testing.FailingAllocator = .init(arena.allocator(), .{});
    const a = fa.allocator();
    const s = comptime x.slotted(Shell);

    const one = x.fillSlot(a, s, .{ .text = "page one" });
    const two = x.fillSlot(a, s, .{ .text = "page two" });
    try testing.expectEqual(6, fa.allocations);
    try testing.expectEqual(s.tree.element.children.?[0].element.children.?.ptr, one.element.children.?[0].element.children.?.ptr);

    try testing.expectEqualStrings(
        "<html><head><title>Site</title></head><body><nav>menu</nav><main>page one</main></body></html>",
        try render(arena.allocator(), one),
    );
    try testing.expectEqualStrings(
        "<html><head><title>Site</title></head><body><nav>menu</nav><main>page two</main></body></html>",
        try render(arena.allocator(), two),
    );
    // The static tree still holds the placeholder.
    try testing.expect(s.tree.element.children.?[1].element.children.?[1].element.children.?[0] == .text);
}

test "comptime layout > router wrapper fills the page" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const handler = zx.server.App.layout(struct {
        pub const Layout = Shell;
    });
    var ctx: zx.Layout = undefined;
    ctx.arena = a;
    const out = try handler(ctx, .{ .text = "routed" }, null, null);
    try testing.expectEqualStrings(
        "<html><head><title>Site</title></head><body><nav>menu</nav><main>routed</main></body></html>",
        try render(a, out),
    );
}

// Slots: comptime components with runtime markup props

const Slot = Component.Slot;

const PanelProps = struct { title: []const u8, children: Slot };
fn Panel(props: PanelProps) Component {
    var _zx = x.init(.{});
    return _zx.ele(.section, .{
        .attributes = _zx.attrs(.{_zx.attr(null, "class", "panel")}),
        .children = _zx.chs(.{
            _zx.ele(.h2, .{ .children = _zx.chs(.{_zx.expr(props.title)}) }),
            _zx.ele(.div, .{ .children = _zx.chs(.{_zx.expr(props.children)}) }),
        }),
    });
}

const SplitProps = struct { left: Slot, right: Slot, gap: u8 = 1 };
fn Split(props: SplitProps) Component {
    var _zx = x.init(.{});
    return _zx.ele(.div, .{
        .attributes = _zx.attrs(.{_zx.attr(null, "data-gap", props.gap)}),
        .children = _zx.chs(.{ _zx.expr(props.left), _zx.ele(.hr, .{}), _zx.expr(props.right) }),
    });
}

fn StaticPanel() Component {
    var _zx = x.init(.{});
    return _zx.cmp(Panel, .{}, .{ .title = "Static", .children = _zx.txt("fixed") });
}

const BoxProps = struct { children: Slot };
fn Box(allocator: std.mem.Allocator, props: BoxProps) Component {
    var _zx = x.allocInit(allocator, .{});
    return _zx.ele(.div, .{ .children = _zx.chs(.{_zx.expr(props.children)}) });
}

fn runtimeText(text: []const u8) Component {
    var t = text;
    _ = &t;
    return .{ .text = t };
}

test "slot > runtime children fill a comptime tree" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fa: std.testing.FailingAllocator = .init(arena.allocator(), .{});
    var ctx = x.allocInit(fa.allocator(), .{});

    const one = ctx.cmp(Panel, .{}, .{ .title = "Hi", .children = runtimeText("one") });
    const two = ctx.cmp(Panel, .{}, .{ .title = "Hi", .children = runtimeText("two") });
    // Only the path to the hole (section, div) is copied.
    try testing.expectEqual(4, fa.allocations);
    try testing.expectEqual(one.element.children.?[0].element.children.?.ptr, two.element.children.?[0].element.children.?.ptr);
    try testing.expectEqualStrings("<section class=\"panel\"><h2>Hi</h2><div>one</div></section>", try render(arena.allocator(), one));
    try testing.expectEqualStrings("<section class=\"panel\"><h2>Hi</h2><div>two</div></section>", try render(arena.allocator(), two));
}

test "slot > named slots and defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = x.allocInit(arena.allocator(), .{});

    const c = ctx.cmp(Split, .{}, .{ .left = runtimeText("L"), .right = runtimeText("R") });
    try testing.expectEqualStrings("<div data-gap=\"1\">L<hr />R</div>", try render(arena.allocator(), c));
}

test "slot > comptime children make a fully static tree" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var ctx = x.allocInit(fa.allocator(), .{});

    const c = ctx.cmp(StaticPanel, .{}, .{});
    try testing.expectEqual(0, fa.allocations);
    try testing.expectEqualStrings("fixed", c.element.children.?[1].element.children.?[0].text);
}

test "slot > works on allocator components too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = x.allocInit(arena.allocator(), .{});

    const c = ctx.cmp(Box, .{}, .{ .children = runtimeText("boxed") });
    try testing.expectEqualStrings("<div>boxed</div>", try render(arena.allocator(), try c.@"fn".call()));
}

test "slot > coerce wraps a Component" {
    const p = zx.util.props.coerce(BoxProps, .{ .children = Component{ .text = "t" } });
    try testing.expectEqualStrings("t", p.children.inner.text);
}

// File structs (e.g. MDZX) as components: attributes fill the fields.

const Greeting = struct {
    name: []const u8,
    punct: []const u8 = "!",

    pub fn render(self: @This(), allocator: std.mem.Allocator) Component {
        var _zx = x.allocInit(allocator, .{});
        return _zx.ele(.p, .{ .children = _zx.chs(.{ _zx.expr(self.name), _zx.expr(self.punct) }) });
    }
};

const Static = struct {
    pub fn render(_: @This()) Component {
        var _zx = x.init(.{});
        return _zx.ele(.hr, .{});
    }
};

test "struct component > runtime render gets fields from attributes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    var name: []const u8 = "Ziex";
    _ = &name;
    const c = ctx.cmp(Greeting, .{}, .{ .name = name });
    try testing.expectEqualStrings("<p>Ziex!</p>", try render(a, c));
}

const Counter = struct {
    label: []const u8,

    pub fn render(self: *const @This(), allocator: std.mem.Allocator, _: std.Io, hooks: *zx.Hooks) Component {
        const count = hooks.state(u32, 3);
        var _zx = x.allocInit(allocator, .{});
        return _zx.ele(.p, .{ .children = _zx.chs(.{ _zx.expr(self.label), _zx.expr(count.get()) }) });
    }
};

test "struct component > render takes io and hooks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    const c = ctx.cmp(Counter, .{}, .{ .label = "n" });
    try testing.expectEqualStrings("<p>n3</p>", try render(a, c));
}

test "struct component > works as a client component" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const import = zx.client.ComponentMeta.init(Greeting);
    const c = try import(a, "Greeting", null);
    try testing.expectEqualStrings("<p></p>", try render(a, c));
}

test "struct component > render(self) builds at comptime" {
    var fa: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var ctx = x.allocInit(fa.allocator(), .{});

    const c = ctx.cmp(Static, .{}, .{});
    try testing.expectEqual(0, fa.allocations);
    try testing.expectEqual(.hr, c.element.tag);
}

// Baked static subtrees (server)

fn Markup() Component {
    var _zx = x.init(.{});
    return _zx.ele(.div, .{
        .attributes = _zx.attrs(.{
            _zx.attr(null, "title", "a<b & \"c\" 'd'"),
            _zx.attr(null, "hidden", true),
            _zx.attr(null, "href", "/docs"),
        }),
        .children = _zx.chs(.{
            _zx.txt("x < y & z"),
            _zx.ele(.input, .{ .attributes = _zx.attrs(.{_zx.attr(null, "defaultValue", "v")}) }),
            _zx.ele(.br, .{}),
            _zx.ele(.meta, .{}),
            _zx.ele(.custom, .{ .custom_tag = "my-el", .children = _zx.chs(.{_zx.txt("c")}) }),
            _zx.ele(.fragment, .{ .children = _zx.chs(.{ _zx.txt("f1"), _zx.txt("f2") }) }),
            _zx.ele(.script, .{ .escaping = .none, .children = _zx.chs(.{_zx.txt("a<b")}) }),
        }),
    });
}

fn unbaked(a: std.mem.Allocator, c: Component) !Component {
    if (c != .element) return c;
    var e = c.element;
    e.baked = null;
    if (e.children) |kids| {
        const copy = try a.alloc(Component, kids.len);
        for (kids, copy) |k, *d| d.* = try unbaked(a, k);
        e.children = copy;
    }
    return .{ .element = e };
}

fn renderWith(a: std.mem.Allocator, c: Component, base_path: ?[]const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    try c.render(&aw.writer, .{ .base_path = base_path });
    return aw.toOwnedSlice();
}

test "bake > matches the runtime walk" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    const c = ctx.cmp(Markup, .{}, .{});
    try testing.expect(c.element.static);
    const baked = c.element.baked orelse return error.NotBaked;
    const walked = try render(a, try unbaked(a, c));
    try testing.expectEqualStrings(walked, baked.markup);
    try testing.expectEqualStrings(walked, try render(a, c));
    try testing.expectEqualStrings(
        \\<div title="a&lt;b &amp; &quot;c&quot; &#x27;d&#x27;" hidden href="/docs">x &lt; y &amp; z<input value="v"><br /><meta><my-el>c</my-el>f1f2<script>a<b</script></div>
    , walked);
}

test "bake > another base path walks the tree" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    const c = ctx.cmp(Markup, .{}, .{});
    const out = try renderWith(a, c, "/base");
    try testing.expectEqualStrings(try renderWith(a, try unbaked(a, c), "/base"), out);
    try testing.expect(std.mem.indexOf(u8, out, "href=\"/base/docs\"") != null);
}

fn Document() Component {
    var _zx = x.init(.{});
    return _zx.ele(.html, .{ .children = _zx.chs(.{
        _zx.ele(.head, .{ .children = _zx.chs(.{_zx.ele(.title, .{ .children = _zx.chs(.{_zx.txt("Doc")}) })}) }),
        _zx.ele(.body, .{ .children = _zx.chs(.{_zx.ele(.p, .{ .children = _zx.chs(.{_zx.txt("hi")}) })}) }),
    }) });
}

test "bake > injecting into head keeps body baked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = x.allocInit(a, .{});

    var root = ctx.cmp(Document, .{}, .{});
    const head = tree.getElementByName(&root, a, testing.io, .head) orelse return error.NotFound;
    try tree.appendChild(head, a, .{ .text = "injected" });
    try testing.expectEqual(null, root.element.baked);
    try testing.expect(root.element.children.?[1].element.baked != null);
    try testing.expectEqualStrings(
        "<html><head><title>Doc</title>injected</head><body><p>hi</p></body></html>",
        try render(a, root),
    );
}

test "bake > slots keep their holes, static siblings are baked" {
    const s = comptime x.slotted(Shell);
    try testing.expectEqual(null, s.tree.element.baked);
    try testing.expect(s.tree.element.children.?[0].element.baked != null);
}
