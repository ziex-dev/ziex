pub const card: zx.Style = .{
    .padding = .px(16),
    .border = .join(&.{ .px(1), .solid, .variable("border") }),
    .hover = &.{ .border_color = .variable("accent") },
    .md = &.{ .padding = .px(24) },
    .nest = &.{.{ "> h2", .{ .margin = .px(0) } }},
};

const zx = @import("zx");
