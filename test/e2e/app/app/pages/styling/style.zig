pub const card: zx.Style = .{
    .padding = .px(16),
    .hover = &.{ .padding = .px(20) },
    .nest = &.{.{ "> h2", .{ .margin = .px(0) } }},
};

const zx = @import("zx");
