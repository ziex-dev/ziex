const std = @import("std");
const zx = @import("zx");

const S = zx.Style;

test "formatting" {
    const style: S = .{
        .display = .flex,
        .flex_direction = .column,
        .background_color = .hex(0xff0000),
        .padding_top = .px(10),
        .width = .px(100),
    };

    const result = try std.testing.allocator.print("{f}", .{style});
    defer std.testing.allocator.free(result);

    // std.debug.print("\nGenerated CSS: {s}\n", .{result});

    try std.testing.expect(std.mem.find(u8, result, "display: flex;") != null);
    try std.testing.expect(std.mem.find(u8, result, "flex-direction: column;") != null);
    try std.testing.expect(std.mem.find(u8, result, "background-color: #ff0000;") != null);
    try std.testing.expect(std.mem.find(u8, result, "padding-top: 10px;") != null);
    try std.testing.expect(std.mem.find(u8, result, "width: 100px;") != null);
}

test "in component" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var ctx = zx.x.allocInit(arena_allocator, .{});

    const style: S = .{
        .color = .hex(0x0000ff),
        .margin_top = .px(20),
    };

    const comp = ctx.ele(.div, .{
        .attributes = ctx.attrs(.{
            ctx.attr(@src(), "style", style).?,
            ctx.attr(@src(), "class", "my-div").?,
        }),
        .children = ctx.chs(.{
            ctx.txt("Hello with style"),
        }),
    });
    defer comp.deinit(arena_allocator);

    try std.testing.expectEqual(zx.Element.Tag.div, comp.element.tag);

    var found_style = false;
    for (comp.element.attributes.?) |attr| {
        if (std.mem.eql(u8, attr.name, "style")) {
            const expected_style = "color: #0000ff; margin-top: 20px; ";
            try std.testing.expectEqualStrings(expected_style, attr.value.?);
            found_style = true;
        }
    }
    try std.testing.expect(found_style);
}

fn expectCss(expected: []const u8, style: S) !void {
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{style}));
}

test "nested rules" {
    try expectCss("color: red; &:hover { color: blue; } ", .{ .color = .red, .hover = &.{ .color = .blue } });
    try expectCss("&::before { content: \"\"; } ", .{ .before = &.{ .content = .raw("\"\"") } });
    try expectCss("> svg { &:hover { opacity: 0.5; } } @media print { display: none; } @media (min-width: 768px) { display: flex; } ", .{
        .md = &.{ .display = .flex },
        .nest = &.{
            .{ "> svg", .{ .hover = &.{ .opacity = .number(0.5) } } },
            .{ "@media print", .{ .display = .none } },
        },
    });
}

test "none is a value, and unset properties are skipped" {
    try expectCss("display: none; ", .{ .display = .none });
    try expectCss("", .{});
}

test "values" {
    try expectCss("border: 1px solid var(--border); ", .{ .border = .join(&.{ .px(1), .solid, .variable("border") }) });
    try expectCss("transition: opacity 200ms ease, color 1s; ", .{ .transition = .list(&.{
        .join(&.{ .raw("opacity"), .ms(200), .ease }),
        .join(&.{ .raw("color"), .s(1) }),
    }) });
    try expectCss("grid-template-columns: 1fr min-content; ", .{ .grid_template_columns = .join(&.{ .fr(1), .min_content }) });
    try expectCss("margin: 0px auto; ", .{ .margin = .join(&.{ .px(0), .auto }) });
    try expectCss("color: rgba(0, 0, 0, 0.16); ", .{ .color = .rgba(0, 0, 0, 0.16) });
    try expectCss("color: currentColor; ", .{ .color = .currentcolor });
    try expectCss("width: 40cqw; ", .{ .width = .unit(40, .cqw) });
    try expectCss("-webkit-box-flex: 1; ", .{ .webkit_box_flex = .number(1) });
}

test "custom properties" {
    try expectCss("--tone: var(--success); --gap: 4px; color: var(--tone); ", .{
        .vars = &.{ .{ "tone", .variable("success") }, .{ "gap", .px(4) } },
        .color = .variable("tone"),
    });
}

test "a shorthand comes before what it resets" {
    try expectCss("inset: 0px; bottom: 4px; ", .{ .bottom = .px(4), .inset = .px(0) });
    try expectCss("border: none; border-color: red; border-bottom-color: blue; ", .{
        .border_bottom_color = .blue,
        .border_color = .red,
        .border = .none,
    });
}

test "at comptime" {
    const css = comptime css: {
        @setEvalBranchQuota(100_000);
        var buffer: [256]u8 = undefined;
        const style: S = .{ .width = .calc(.sub(.percent(100), .px(48))), .hover = &.{ .display = .none } };
        break :css (std.fmt.bufPrint(&buffer, "{f}", .{style}) catch unreachable)[0..].*;
    };
    try std.testing.expectEqualStrings("width: calc(100% - 48px); &:hover { display: none; } ", &css);
}

const card: S = .{ .width = .px(4), .hover = &.{ .display = .none } };

test "a comptime-known style attribute isn't allocated" {
    var fa: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var ctx = zx.x.allocInit(fa.allocator(), .{});

    const known = ctx.attr(@src(), "style", card).?;
    try std.testing.expectEqualStrings("width: 4px; &:hover { display: none; } ", known.value.?);
    const literal = ctx.attr(@src(), "style", comptime zx.Style{ .height = .px(8) }).?;
    try std.testing.expectEqualStrings("height: 8px; ", literal.value.?);
    try std.testing.expect(!fa.has_induced_failure);
}

test "a runtime style attribute is formatted at runtime" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx = zx.x.allocInit(arena.allocator(), .{});

    var width: f32 = 6;
    _ = &width;
    const attr = ctx.attr(@src(), "style", zx.Style{ .width = .px(width) }).?;
    try std.testing.expectEqualStrings("width: 6px; ", attr.value.?);
}

test "a property on its own" {
    const Prop = zx.style.Prop;
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("-webkit-box-flex: 1; ", try std.fmt.bufPrint(&buffer, "{f}", .{Prop{ .webkit_box_flex = .number(1) }}));
    try std.testing.expect(@sizeOf(Prop) <= 64);
}

test "a list of styles is written in order" {
    const Prop = zx.style.Prop;
    var ctx = zx.x.allocInit(std.testing.allocator, .{});
    var width: f32 = 6;
    _ = &width;

    const attr = ctx.attr(@src(), "style", .{ Prop{ .width = .px(width) }, card, zx.Style{ .height = .px(width) } }).?;
    defer std.testing.allocator.free(attr.value.?);
    try std.testing.expectEqualStrings("width: 6px; width: 4px; &:hover { display: none; } height: 6px; ", attr.value.?);
}

test "a list of styles skips null" {
    const Prop = zx.style.Prop;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx = zx.x.allocInit(arena.allocator(), .{});

    for ([_]bool{ true, false }, [_][]const u8{ "width: 4px; &:hover { display: none; } left: 1px; ", "" }) |active, expected| {
        const attr = ctx.attr(@src(), "style", .{
            if (active) card else null,
            if (active) Prop{ .left = .px(1) } else null,
        }).?;
        try std.testing.expectEqualStrings(expected, attr.value.?);
    }

    const known = ctx.attr(@src(), "style", .{ @as(?S, card), @as(?S, null), null }).?;
    try std.testing.expectEqualStrings("width: 4px; &:hover { display: none; } ", known.value.?);
}

test "a comptime-known list of styles isn't allocated" {
    var fa: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var ctx = zx.x.allocInit(fa.allocator(), .{});

    const attr = ctx.attr(@src(), "style", .{ comptime zx.Style{ .height = .px(8) }, comptime zx.style.Prop{ .width = .px(5) } }).?;
    try std.testing.expectEqualStrings("height: 8px; width: 5px; ", attr.value.?);
    try std.testing.expect(!fa.has_induced_failure);
}

fn Card() zx.Component {
    var ctx = zx.x.init(.{ .src = @src() });
    return ctx.ele(.div, .{ .attributes = ctx.attrs(.{ctx.attr(@src(), "style", card)}) });
}

test "a comptime component can have a style" {
    const c = comptime Card();
    try std.testing.expectEqualStrings("width: 4px; &:hover { display: none; } ", c.element.attributes.?[0].value.?);
}

test "shorthands" {
    const style: S = .{
        .padding = .px2(10, 20),
        .margin = .px4(5, 10, 15, 20),
    };

    const result = try std.testing.allocator.print("{f}", .{style});
    defer std.testing.allocator.free(result);

    try std.testing.expect(std.mem.find(u8, result, "padding: 10px 20px;") != null);
    try std.testing.expect(std.mem.find(u8, result, "margin: 5px 10px 15px 20px;") != null);
}

test "viewport units and calc" {
    const Calc = zx.style.Calc;
    const style: S = .{
        .min_height = .vh(60),
        .width = .vw(100),
        .max_width = .calc(Calc.px(960).sub(Calc.px(48))),
    };

    const result = try std.testing.allocator.print("{f}", .{style});
    defer std.testing.allocator.free(result);

    try std.testing.expect(std.mem.find(u8, result, "min-height: 60vh;") != null);
    try std.testing.expect(std.mem.find(u8, result, "width: 100vw;") != null);
    try std.testing.expect(std.mem.find(u8, result, "max-width: calc(912px);") != null);
}

const sheet = struct {
    pub const prefix = "kit-";
    pub const base: []const zx.style.Nested = &.{
        .{ "body", .{ .margin = .px(0) } },
        .{ "@keyframes spin", .{ .nest = &.{.{ "to", .{ .rotate = .raw("1turn") } }} } },
        .{ "@font-face", .{ .extra = "font-family: Inter; src: url(/inter.woff2); " } },
    };
    pub const btn_primary: zx.Style = .{
        .hover = &.{ .opacity = .number(0.9) },
        .display = .flex,
        .nest = &.{
            .{ "&:focus, > :is(a, b)", .{ .color = .red } },
            .{ "@media print", .{ .display = .none, .hover = &.{ .color = .red } } },
        },
        .md = &.{ .display = .grid },
    };
};

test "a stylesheet has every rule in full" {
    var css: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer css.deinit();
    try zx.style.sheet.write(std.testing.allocator, sheet, &css.writer);
    try std.testing.expectEqualStrings(
        \\body { margin: 0px; }
        \\@keyframes spin {
        \\to { rotate: 1turn; }
        \\}
        \\@font-face {
        \\font-family: Inter; src: url(/inter.woff2);}
        \\.kit-btn-primary { display: flex; }
        \\.kit-btn-primary:hover { opacity: 0.9; }
        \\.kit-btn-primary:focus, .kit-btn-primary > :is(a, b) { color: red; }
        \\@media print {
        \\.kit-btn-primary { display: none; }
        \\.kit-btn-primary:hover { color: red; }
        \\}
        \\@media (min-width: 768px) {
        \\.kit-btn-primary { display: grid; }
        \\}
        \\
    , css.written());
}

test "css gives a declaration's class" {
    try std.testing.expectEqualStrings("kit-btn-primary", zx.style.css(sheet).btn_primary);
    try std.testing.expect(!@hasField(@TypeOf(zx.style.css(sheet)), "prefix"));
}
