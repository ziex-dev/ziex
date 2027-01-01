pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .main,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.cmp(
                    Button,
                    .{ .src = @src(), .name = "Button", .caching = comptime .tag("10s:button") },
                    .{ .title = "Custom Button" },
                ),
                _zx.cmp(
                    Button,
                    .{ .src = @src(), .name = "Button", .caching = comptime .tag("10s") },
                    .{ .title = "Custom Button" },
                ),
            }),
        },
    );
}

const ButtonProps = struct { title: []const u8 };
pub fn Button(allocator: zx.Allocator, props: ButtonProps) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .button,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.expr(props.title),
            }),
        },
    );
}

const zx = @import("zx");
