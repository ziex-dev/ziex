/// Test: CSR Zig component with props passed from server to client
pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .main,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.cmp(
                    Counter,
                    .{ .src = @src(), .client = true },
                    .{ .name = "Counter", .client = .{ .name = "Counter", .id = "c24eadf" } },
                    .{ .initial = 5, .label = "Main Counter" },
                ),
                _zx.cmp(
                    Counter,
                    .{ .src = @src(), .client = true },
                    .{ .name = "Counter", .client = .{ .name = "Counter", .id = "cd768fc" } },
                    .{ .initial = 10, .label = "Secondary" },
                ),
                _zx.cmp(
                    Counter,
                    .{ .src = @src(), .client = true },
                    .{ .name = "Counter", .client = .{ .name = "Counter", .id = "c9e599a" } },
                    .{ .initial = 0 },
                ),
            }),
        },
    );
}

const CounterProps = struct { initial: i32 = 0, label: []const u8 = "Count" };
pub fn Counter(allocator: zx.Allocator, props: CounterProps) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .allocator = allocator,
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", "counter"),
            }),
            .children = _zx.chs(.{
                _zx.ele(
                    .span,
                    .{
                        .attributes = _zx.attrs(.{
                            _zx.attr(@src(), "class", "label"),
                        }),
                        .children = _zx.chs(.{
                            _zx.expr(props.label),
                        }),
                    },
                ),
                _zx.ele(
                    .span,
                    .{
                        .attributes = _zx.attrs(.{
                            _zx.attr(@src(), "class", "value"),
                        }),
                        .children = _zx.chs(.{
                            _zx.expr(props.initial),
                        }),
                    },
                ),
            }),
        },
    );
}

const zx = @import("zx");
