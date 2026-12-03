pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .main,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.cmp(
                    Logo,
                    .{ .src = @src() },
                    .{ .name = "Logo" },
                    .{},
                ),
                _zx.cmp(
                    Badge,
                    .{ .src = @src() },
                    .{ .name = "Badge" },
                    .{ .label = "new", .count = 3 },
                ),
                _zx.cmp(
                    Badge,
                    .{ .src = @src() },
                    .{ .name = "Badge" },
                    .{ .label = "warn", .tone = .warn },
                ),
                _zx.cmp(
                    Icon,
                    .{ .src = @src() },
                    .{ .name = "Icon" },
                    .{ .name = "star", .size = 16 },
                ),
                _zx.cmp(
                    Card,
                    .{ .src = @src() },
                    .{ .name = "Card" },
                    .{ .title = "Static" },
                ),
                _zx.cmp(
                    Nav,
                    .{ .src = @src() },
                    .{ .name = "Nav" },
                    .{},
                ),
            }),
        },
    );
}

pub fn Logo() zx.Component {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .span,
        .{
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", "logo"),
            }),
            .children = _zx.chs(.{
                _zx.txt("ziex"),
            }),
        },
    );
}

const Tone = enum { info, warn };
const BadgeProps = struct { label: []const u8, count: u32 = 0, tone: Tone = .info };
pub fn Badge(props: BadgeProps) zx.Component {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .span,
        .{
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", props.tone),
                _zx.attr(@src(), "data-count", props.count),
            }),
            .children = _zx.chs(.{
                _zx.expr(props.label),
                _zx.cmp(
                    Logo,
                    .{ .src = @src() },
                    .{ .name = "Logo" },
                    .{},
                ),
                _zx.expr(props.count),
            }),
        },
    );
}

const IconProps = struct { name: []const u8, size: comptime_int = 24 };
pub fn Icon(comptime props: IconProps) zx.Component {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .i,
        .{
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", props.name),
                _zx.attr(@src(), "width", props.size),
            }),
        },
    );
}

const CardProps = struct { title: []const u8 };
pub fn Card(allocator: zx.Allocator, props: CardProps) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .section,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.ele(
                    .h2,
                    .{
                        .children = _zx.chs(.{
                            _zx.expr(props.title),
                        }),
                    },
                ),
                _zx.cmp(
                    Badge,
                    .{ .src = @src() },
                    .{ .name = "Badge" },
                    .{ .label = "inner" },
                ),
            }),
        },
    );
}

const links = [_][]const u8{ "home", "docs", "blog" };
pub fn Nav() zx.Component {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .nav,
        .{
            .children = _zx.chs(.{
                _zx_for_blk_0: {
                    const __zx_children_0 = _zx.chsN(links.len);
                    for (links, 0.., 0..) |link, i, _zx_i_0| {
                        __zx_children_0[_zx_i_0] = _zx.ele(
                            .a,
                            .{
                                .attributes = _zx.attrs(.{
                                    _zx.attr(@src(), "href", link),
                                    _zx.attr(@src(), "data-i", i),
                                }),
                                .children = _zx.chs(.{
                                    _zx.expr(link),
                                    _zx.cmp(
                                        Logo,
                                        .{ .src = @src() },
                                        .{ .name = "Logo" },
                                        .{},
                                    ),
                                }),
                            },
                        );
                    }
                    break :_zx_for_blk_0 _zx.ele(.fragment, .{ .children = __zx_children_0 });
                },
            }),
        },
    );
}

const zx = @import("zx");
