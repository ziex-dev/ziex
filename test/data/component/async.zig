pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .main,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.cmpAsync(
                    Orders,
                    .{ .src = @src(), .name = "Orders" },
                    .{ .async = .stream, .fallback = _zx.ptr(_zx.ele(
                        .p,
                        .{
                            .children = _zx.chs(.{
                                _zx.txt("Loading"),
                            }),
                        },
                    )) },
                    .{ .id = 1 },
                ),
                _zx.cmpAsync(
                    Orders,
                    .{ .src = @src(), .name = "Orders", .caching = comptime .tag("10s") },
                    .{ .async = .stream },
                    .{ .id = 2 },
                ),
            }),
        },
    );
}

fn Orders(allocator: zx.Allocator, props: struct { id: u32 }) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .p,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.txt("Order "),
                _zx.expr(props.id),
            }),
        },
    );
}

const zx = @import("zx");
