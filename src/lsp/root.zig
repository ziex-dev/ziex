pub const hover = @import("features/hover.zig");
pub const complete = @import("features/autocomplete.zig");
pub const props = @import("features/props.zig");
pub const docs = @import("data/elements.zig");
pub const shadow = @import("features/shadow.zig");
pub const text = @import("text.zig");
pub const markup_tokens = @import("features/markup_tokens.zig");
pub const mdzx = @import("mdzx.zig");
pub const types = @import("lsp").types.flat;

test {
    _ = hover;
    _ = complete;
}
