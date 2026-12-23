//! Writes the stylesheet of the `style.zig` files in the `styles` module:
//!
//!     zx-styles <out.css>
const std = @import("std");
const zx = @import("zx");
const files = @import("styles").files;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    comptime checkNames();
    var css: std.Io.Writer.Allocating = .init(arena);
    inline for (files) |file| try zx.style.sheet.write(arena, file, &css.writer);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = css.written() });
}

fn checkNames() void {
    @setEvalBranchQuota(10_000_000);
    var seen: []const struct { []const u8, []const u8 } = &.{};
    for (files) |file| {
        const start = seen;
        for (@typeInfo(file).@"struct".decl_names) |decl| {
            const name = zx.style.sheet.className(file, decl);
            for (start) |other| if (std.mem.eql(u8, name, other[0]) and !std.mem.eql(u8, decl, "prefix")) {
                @compileError("class " ++ name ++ " is in both " ++ other[1] ++ " and " ++ @typeName(file) ++
                    "; give one of them a `pub const prefix`");
            };
            seen = seen ++ .{.{ name, @typeName(file) }};
        }
    }
}
