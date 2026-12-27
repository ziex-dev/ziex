const std = @import("std");
const zx = @import("zx");

const testing = std.testing;
const Component = zx.Component;

const LabelProps = struct {
    label: []const u8 = "Count",
    initial: i32 = 0,
};

fn Alone(allocator: std.mem.Allocator) Component {
    _ = allocator;
    return .{ .text = "alone" };
}

fn WithProps(allocator: std.mem.Allocator, p: LabelProps) Component {
    _ = allocator;
    return .{ .text = p.label };
}

fn WithHooks(allocator: std.mem.Allocator, hooks: *zx.Hooks, props: LabelProps) Component {
    _ = allocator;
    _ = hooks;
    return .{ .text = props.label };
}

fn AllocIoProps(allocator: std.mem.Allocator, io: std.Io, props: LabelProps) Component {
    _ = allocator;
    _ = io;
    return .{ .text = props.label };
}

fn AllocIo(allocator: std.mem.Allocator, io: std.Io) Component {
    _ = io;
    return .{ .text = allocator.dupe(u8, "alloc-io") catch unreachable };
}

fn Wrap(props: LabelProps, children: Component) Component {
    _ = props;
    return children;
}

test "fn > allocator-only call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fn_comp = Component.Fn.init(Alone, "Alone", a, .{});
    try testing.expect(!fn_comp.isIsland());
    const out = try fn_comp.call();
    try testing.expectEqualStrings("alone", out.text);
}

test "fn > props call uses coerced defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fn_comp = Component.Fn.init(WithProps, "WithProps", a, .{ .initial = 9 });
    const out = try fn_comp.call();
    try testing.expectEqualStrings("Count", out.text);
}

test "fn > hooks call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fn_comp = Component.Fn.init(WithHooks, "WithHooks", a, .{ .label = "hooks-label" });
    const out = try fn_comp.callOwned("owner-1");
    try testing.expectEqualStrings("hooks-label", out.text);

    // Owner id is stamped onto the hooks before invoke.
    const D = Component.Fn.Data(comptime .of(WithHooks));
    const data: *const D = @ptrCast(@alignCast(fn_comp.data.?));
    try testing.expectEqualStrings("owner-1", data.hooks.id);
}

test "fn > signature takes parameters in order, each optional" {
    const sig = comptime Component.Fn.Signature.of(WithHooks);
    try testing.expectEqualSlices(Component.Fn.Signature.Kind, &.{ .allocator, .hooks, .props }, sig.kinds);
    try testing.expect(sig.Props.? == LabelProps);
    try testing.expect(comptime Component.Fn.Signature.of(WithProps).has(.allocator));
    try testing.expect(comptime Component.Fn.Signature.of(Wrap).has(.children));
    try testing.expect(comptime !Component.Fn.Signature.of(AllocIo).isComptime());
}

test "fn > allocator + io, allocator + io + props" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("p", (try Component.Fn.init(AllocIoProps, "AllocIoProps", a, .{ .label = "p" }).call()).text);
    try testing.expectEqualStrings("alloc-io", (try Component.Fn.init(AllocIo, "AllocIo", a, .{}).call()).text);
}

test "fn > children come from the children prop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fn_comp = Component.Fn.init(Wrap, "Wrap", a, .{ .children = Component{ .text = "inner" } });
    try testing.expectEqualStrings("inner", (try fn_comp.call()).text);
    const empty = Component.Fn.init(Wrap, "Wrap", a, .{});
    try testing.expect((try empty.call()) == .none);
}

test "island > cmp builds hydrate_id + zxon props, ssr runs at render" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var zx_ctx = zx.x.allocInit(a, .{});
    const island = zx_ctx.cmp(
        WithHooks,
        .{},
        .{ .name = "WithHooks", .client = .{ .name = "WithHooks", .id = "hid123" } },
        .{ .label = "Main Counter", .initial = 5 },
    );

    try testing.expect(island == .@"fn");
    const cf = island.@"fn";
    try testing.expect(cf.isIsland());
    try testing.expectEqualStrings("hid123", cf.island.?.id);
    try testing.expectEqualStrings("WithHooks", cf.name);
    try testing.expectEqualStrings("[\"Main Counter\",5]", cf.island.?.props.?);

    var aw = std.Io.Writer.Allocating.init(a);
    try Component.render(island, &aw.writer, .{ .io = std.testing.io });
    try testing.expectEqualStrings("<!--$hid123 [\"Main Counter\",5]-->Main Counter<!--/$hid123-->", aw.written());
}

test "island > render emits comment markers and ssr body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var zx_ctx = zx.x.allocInit(a, .{});
    const island = zx_ctx.cmp(
        WithProps,
        .{},
        .{ .name = "WithProps", .client = .{ .name = "WithProps", .id = "abc" } },
        .{ .label = "Hi", .initial = 2 },
    );

    var aw = std.Io.Writer.Allocating.init(a);
    try Component.render(island, &aw.writer, .{});
    try testing.expectEqualStrings("<!--$abc [\"Hi\",2]-->Hi<!--/$abc-->", aw.written());
}

test "island > empty props omits zxon payload in marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var zx_ctx = zx.x.allocInit(a, .{});
    const island = zx_ctx.cmp(
        Alone,
        .{},
        .{ .name = "Alone", .client = .{ .name = "Alone", .id = "z" } },
        .{},
    );

    try testing.expect(island.@"fn".island.?.props == null);

    var aw = std.Io.Writer.Allocating.init(a);
    try Component.render(island, &aw.writer, .{});
    try testing.expectEqualStrings("<!--$z-->alone<!--/$z-->", aw.written());
}

test "plain > not an island" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var zx_ctx = zx.x.allocInit(a, .{});
    const comp = zx_ctx.cmp(Alone, .{}, .{ .name = "Alone" }, .{});
    try testing.expect(comp == .@"fn");
    try testing.expect(!comp.@"fn".isIsland());
}

test "devtool > serialize includes props via dump_props" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var zx_ctx = zx.x.allocInit(a, .{});
    const comp = zx_ctx.cmp(
        WithHooks,
        .{},
        .{ .name = "WithHooks" },
        .{ .label = "Hello", .initial = 42 },
    );

    var aw = std.Io.Writer.Allocating.init(a);
    try zx.util.devtool.formatWithOptions(comp, &aw.writer, .{});
    const out = aw.written();
    try testing.expect(std.mem.find(u8, out, "WithHooks") != null);
    try testing.expect(std.mem.find(u8, out, "Hello") != null);
    try testing.expect(std.mem.find(u8, out, "42") != null);
    try testing.expect(std.mem.find(u8, out, "label") != null);
}

test "devtool > outline has a line per component" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var zx_ctx = zx.x.allocInit(a, .{});
    const island = zx_ctx.cmp(
        WithHooks,
        .{},
        .{ .name = "WithHooks", .client = .{ .name = "WithHooks", .id = "z" } },
        .{ .label = "Hello", .initial = 42 },
    );

    var aw = std.Io.Writer.Allocating.init(a);
    try zx.util.devtool.outline(island, &aw.writer, .{});
    const line = std.mem.sliceTo(aw.written(), '\n');
    try testing.expect(std.mem.startsWith(u8, line, "WithHooks @client "));
    try testing.expectEqual(1, std.mem.count(u8, line, "@client"));
    try testing.expect(std.mem.find(u8, line, "Hello") != null);
}

test "fn > dump_props returns json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fn_comp = Component.Fn.init(WithHooks, "WithHooks", a, .{ .label = "Hello", .initial = 42 });
    const json = fn_comp.dev.dump_props(a, fn_comp.data).?;
    try testing.expect(std.mem.find(u8, json, "Hello") != null);
    try testing.expect(std.mem.find(u8, json, "42") != null);
    try testing.expect(std.mem.find(u8, json, "label") != null);
}

const JsxCounter = zx.client.jsx("Counter", struct { initial: i32, label: []const u8 = "Clicks" });

test "jsx > is an island whose props the browser reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var _zx = zx.x.allocInit(arena.allocator(), .{ .src = @src() });
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try _zx.cmp(
        JsxCounter,
        .{ .src = @src(), .client = true },
        .{ .name = "JsxCounter", .client = .{ .name = "JsxCounter", .id = "hid123" } },
        .{ .initial = 3 },
    ).render(&aw.writer, .{});
    try testing.expectEqualStrings(
        "<!--$hid123 [3,\"Clicks\"]--><jsx-counter></jsx-counter><!--/$hid123-->",
        aw.written(),
    );
}
