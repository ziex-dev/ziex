pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .ul,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx_for_blk_0: {
                    const __zx_children_0 = _zx.chsN(3 - 0);
                    @setEvalBranchQuota(1_000_000);
                    inline for (0..3, 0..) |index, _zx_i_0| {
                        __zx_children_0[_zx_i_0] = _zx.cmp(
                            Row,
                            .{ .src = @src() },
                            .{ .name = "Row" },
                            .{ .index = index },
                        );
                    }
                    break :_zx_for_blk_0 _zx.ele(.fragment, .{ .children = __zx_children_0 });
                },
            }),
        },
    );
}

pub fn StaticPage() zx.Component {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .html,
        .{
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "lang", "en"),
            }),
            .children = _zx.chs(.{
                _zx.ele(
                    .head,
                    .{
                        .children = _zx.chs(.{
                            _zx.ele(
                                .meta,
                                .{
                                    .attributes = _zx.attrs(.{
                                        _zx.attr(@src(), "charset", "utf-8"),
                                    }),
                                },
                            ),
                            _zx.ele(
                                .title,
                                .{
                                    .children = _zx.chs(.{
                                        _zx.txt("SSR benchmark"),
                                    }),
                                },
                            ),
                        }),
                    },
                ),
                _zx.ele(
                    .body,
                    .{
                        .children = _zx.chs(.{
                            _zx.ele(
                                .h1,
                                .{
                                    .children = _zx.chs(.{
                                        _zx.txt("Items"),
                                    }),
                                },
                            ),
                            _zx.ele(
                                .ul,
                                .{
                                    .children = _zx.chs(.{
                                        _zx_for_blk_1: {
                                            const __zx_children_1 = _zx.chsN(1000 - 0);
                                            for (0..1000, 0..) |index, _zx_i_1| {
                                                __zx_children_1[_zx_i_1] = _zx.cmp(
                                                    Row,
                                                    .{ .src = @src() },
                                                    .{ .name = "Row" },
                                                    .{ .index = index },
                                                );
                                            }
                                            break :_zx_for_blk_1 _zx.ele(.fragment, .{ .children = __zx_children_1 });
                                        },
                                    }),
                                },
                            ),
                        }),
                    },
                ),
            }),
        },
    );
}

const RowProps = struct { index: u32 };

fn Row(comptime props: RowProps) zx.Component {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .li,
        .{
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", "item"),
            }),
            .children = _zx.chs(.{
                _zx.ele(
                    .span,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Item "),
                            _zx.expr(props.index),
                        }),
                    },
                ),
                _zx.ele(
                    .b,
                    .{
                        .children = _zx.chs(.{
                            _zx.expr(props.index * 3),
                        }),
                    },
                ),
            }),
        },
    );
}

const zx = @import("zx");
