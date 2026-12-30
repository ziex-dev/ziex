// The shadow of a `style.zig` (see `shadow.zig`): a string field for each class.
const std = @import("std");

const Ast = std.zig.Ast;

pub fn fields(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    const tree: Ast = try .parse(arena, try arena.dupeSentinel(u8, source, 0), .{ .mode = .zig });
    var out: std.ArrayList(u8) = .empty;
    var line: usize = 0;
    var line_start: usize = 0;
    for (tree.rootDecls()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        if (decl.visib_token == null) continue;
        const token = decl.ast.mut_token + 1;
        const name = tree.tokenSlice(token);
        if (std.mem.eql(u8, name, "prefix")) continue;

        const at = tree.tokenLocation(0, token);
        while (line < at.line) : (line += 1) {
            try out.append(arena, '\n');
            line_start = out.items.len;
        }
        try out.appendNTimes(arena, ' ', at.column -| (out.items.len - line_start));
        try out.print(arena, "{s}: []const u8,", .{name});
    }
    return out.items;
}
