/// Test: Components with error union of optional return type (!?Component)
pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .main,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.cmp(
                    MaybeContent,
                    .{ .src = @src() },
                    .{ .name = "MaybeContent" },
                    .{ .show = true },
                ),
                _zx.cmp(
                    MaybeContent,
                    .{ .src = @src() },
                    .{ .name = "MaybeContent" },
                    .{ .show = false },
                ),
            }),
        },
    );
}

/// Error union of optional - !?Component
const MaybeProps = struct { show: bool };
pub fn MaybeContent(allocator: zx.Allocator, props: MaybeProps) !?zx.Component {
    if (!props.show) return null;
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .allocator = allocator,
            .children = _zx.chs(.{
                _zx.txt("Shown Content"),
            }),
        },
    );
}

const zx = @import("zx");
