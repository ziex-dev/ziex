pub const core = @import("core.zig");
pub const properties = @import("properties.zig");
pub const sheet = @import("sheet.zig");

pub const Unit = core.Unit;
pub const Dimension = core.Dimension;
pub const Calc = core.Calc;
pub const Any = core.Any;
pub const Variable = core.Variable;

pub const Style = properties.Style;
pub const Nested = properties.Nested;
pub const Prop = properties.Prop;
pub const Color = properties.Color;

pub const css = sheet.css;

// The URL of a library's stylesheet, named in the build's `app.styles`.
pub fn href(comptime name: []const u8) []const u8 {
    return @import("zx_styles").href(name);
}
