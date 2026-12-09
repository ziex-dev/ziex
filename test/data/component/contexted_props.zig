pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .main,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.cmp(
                    Button,
                    .{ .src = @src() },
                    .{ .name = "Button" },
                    .{ .title = "Click me" },
                ),
                _zx.cmp(
                    Alert,
                    .{ .src = @src() },
                    .{ .name = "Alert" },
                    .{ .message = "This is an alert", .level = "warning" },
                ),
                _zx.cmp(
                    Panel,
                    .{ .src = @src() },
                    .{ .name = "Panel" },
                    .{ .title = "Panel Title", .children = _zx.ele(.fragment, .{ .children = _zx.chs(.{
                        _zx.ele(
                            .p,
                            .{
                                .children = _zx.chs(.{
                                    _zx.txt("Panel content here"),
                                }),
                            },
                        ),
                    }) }) },
                ),
            }),
        },
    );
}

/// Component using Instance with props (no children)
const ButtonProps = struct { title: []const u8 };
pub fn Button(allocator: zx.Allocator, props: ButtonProps) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .button,
        .{
            .allocator = allocator,
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", "btn"),
            }),
            .children = _zx.chs(.{
                _zx.expr(props.title),
            }),
        },
    );
}

/// Component with multiple props
const AlertProps = struct { message: []const u8, level: []const u8 };
fn Alert(allocator: zx.Allocator, props: AlertProps) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .allocator = allocator,
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", "alert"),
                _zx.attr(@src(), "data-level", props.level),
            }),
            .children = _zx.chs(.{
                _zx.expr(props.message),
            }),
        },
    );
}

/// Component with props AND children
const PanelProps = struct { title: []const u8 };
fn Panel(allocator: zx.Allocator, props: PanelProps, children: zx.Component) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .section,
        .{
            .allocator = allocator,
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "class", "panel"),
            }),
            .children = _zx.chs(.{
                _zx.ele(
                    .h2,
                    .{
                        .children = _zx.chs(.{
                            _zx.expr(props.title),
                        }),
                    },
                ),
                _zx.ele(
                    .div,
                    .{
                        .attributes = _zx.attrs(.{
                            _zx.attr(@src(), "class", "panel-content"),
                        }),
                        .children = _zx.chs(.{
                            _zx.expr(children),
                        }),
                    },
                ),
            }),
        },
    );
}

const zx = @import("zx");
