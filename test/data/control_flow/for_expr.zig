pub fn Page(allocator: zx.Allocator) zx.Component {
    const n: usize = 2;
    const items = [_]u32{ 10, 20, 30 };
    const maybe: ?[]const u32 = null;
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .main,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx_for_blk_0: {
                    const __zx_children_0 = _zx.chsN((n + 1) - 0);
                    for (0..n + 1, 0..) |i, _zx_i_0| {
                        __zx_children_0[_zx_i_0] = _zx.ele(
                            .i,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(i),
                                }),
                            },
                        );
                    }
                    break :_zx_for_blk_0 _zx.ele(.fragment, .{ .children = __zx_children_0 });
                },
                _zx_for_blk_1: {
                    const __zx_children_1 = _zx.chsN((n * 2) - (n - 1));
                    for (n - 1..n * 2, 0..) |i, _zx_i_1| {
                        __zx_children_1[_zx_i_1] = _zx.ele(
                            .b,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(i),
                                }),
                            },
                        );
                    }
                    break :_zx_for_blk_1 _zx.ele(.fragment, .{ .children = __zx_children_1 });
                },
                _zx_for_blk_2: {
                    const __zx_children_2 = _zx.chsN(items.len);
                    for (0.., items, 0..) |i, item, _zx_i_2| {
                        __zx_children_2[_zx_i_2] = _zx.ele(
                            .s,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(i),
                                    _zx.txt(":"),
                                    _zx.expr(item),
                                }),
                            },
                        );
                    }
                    break :_zx_for_blk_2 _zx.ele(.fragment, .{ .children = __zx_children_2 });
                },
                _zx_for_blk_3: {
                    const __zx_children_3 = _zx.chsN(items[0 .. n - 1].len);
                    for (items[0 .. n - 1], 0..) |item, _zx_i_3| {
                        __zx_children_3[_zx_i_3] = _zx.ele(
                            .u,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(item),
                                }),
                            },
                        );
                    }
                    break :_zx_for_blk_3 _zx.ele(.fragment, .{ .children = __zx_children_3 });
                },
                _zx_for_blk_4: {
                    const __zx_children_4 = _zx.chsN((maybe orelse &items).len);
                    for (maybe orelse &items, 0..) |item, _zx_i_4| {
                        __zx_children_4[_zx_i_4] = _zx.ele(
                            .em,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(item),
                                }),
                            },
                        );
                    }
                    break :_zx_for_blk_4 _zx.ele(.fragment, .{ .children = __zx_children_4 });
                },
                _zx_for_blk_5: {
                    const __zx_children_5 = _zx.chsN((&items).len);
                    for (&items, 0..) |*item, _zx_i_5| {
                        __zx_children_5[_zx_i_5] = _zx.ele(
                            .q,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(item.*),
                                }),
                            },
                        );
                    }
                    break :_zx_for_blk_5 _zx.ele(.fragment, .{ .children = __zx_children_5 });
                },
                _zx_for_blk_6: {
                    const __zx_children_6 = _zx.chsN(items.len);
                    for (items, 0..) |item, _zx_i_6| {
                        __zx_children_6[_zx_i_6] = _zx.expr(item);
                    }
                    break :_zx_for_blk_6 _zx.ele(.fragment, .{ .children = __zx_children_6 });
                },
                _zx_for_blk_7: {
                    const __zx_children_7 = _zx.chsN(items.len);
                    for (items, 0..) |item, _zx_i_7| {
                        __zx_children_7[_zx_i_7] = if (item > 10) _zx.ele(
                            .p,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(item),
                                }),
                            },
                        ) else _zx.ele(.fragment, .{});
                    }
                    break :_zx_for_blk_7 _zx.ele(.fragment, .{ .children = __zx_children_7 });
                },
                _zx_for_blk_8: {
                    const __zx_children_8 = _zx.chsN(items[0..0].len + 1);
                    for (items[0..0], 0..) |item, _zx_i_8| {
                        __zx_children_8[_zx_i_8] = _zx.ele(
                            .p,
                            .{
                                .children = _zx.chs(.{
                                    _zx.expr(item),
                                }),
                            },
                        );
                    }
                    __zx_children_8[__zx_children_8.len - 1] = _zx.ele(
                        .p,
                        .{
                            .children = _zx.chs(.{
                                _zx.txt("end"),
                            }),
                        },
                    );
                    break :_zx_for_blk_8 _zx.ele(.fragment, .{ .children = __zx_children_8 });
                },
            }),
        },
    );
}

const zx = @import("zx");
