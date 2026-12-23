const std = @import("std");
const styles = @import("cli_styles");
const allocator = std.testing.allocator;

fn expectNames(expected: []const u8, source: []const u8) !void {
    const names = (try styles.names(allocator, source)).?;
    defer allocator.free(names);
    try std.testing.expectEqualStrings(expected, names);
}

test "names leave out the rules" {
    try expectNames("pub const btn = {};\npub const prefix = \"kit-\";\n",
        \\pub const btn: zx.Style = .{ .display = .flex };
        \\pub const prefix = "kit-";
        \\pub fn helper() void {}
        \\const zx = @import("zx");
    );
    try expectNames("pub const prefix = @import(\"style.zig\").prefix;\n", "pub const prefix = options.prefix;");
    try std.testing.expectEqual(null, try styles.names(allocator, "pub const btn = .{"));
}

test "only zx.css imports the names" {
    var ast: std.zig.Ast = try .parse(allocator,
        \\const css = zx.css(@import("../style.zig"));
        \\const style = @import("style.zig");
        \\const other = zx.css(@import("my_style.zig"));
        \\const text =
        \\    \\\\zx.css(@import("style.zig"))
        \\;
    , .{ .mode = .zig });
    defer ast.deinit(allocator);
    const source = try styles.importNames(allocator, &ast);
    defer allocator.free(source);
    try std.testing.expectEqualStrings(
        \\const css = zx.css(@import("../__css.zig"));
        \\const style = @import("style.zig");
        \\const other = zx.css(@import("my_style.zig"));
        \\const text =
        \\    \\\\zx.css(@import("style.zig"))
        \\;
    , source);
}
