const std = @import("std");
const names_filename = @import("shared/constant.zig").style_names_filename;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

// The names-only version of a `style.zig`, or null if it has a syntax error.
pub fn names(gpa: Allocator, source: []const u8) !?[]u8 {
    const source_z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(source_z);
    var ast: Ast = try .parse(gpa, source_z, .{ .mode = .zig });
    defer ast.deinit(gpa);
    if (ast.errors.len > 0) return null;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (ast.rootDecls()) |node| {
        const decl = ast.fullVarDecl(node) orelse continue;
        if (decl.visib_token == null) continue;
        const name = ast.tokenSlice(decl.ast.mut_token + 1);
        if (!std.mem.eql(u8, name, "prefix")) {
            try out.writer.print("pub const {s} = {{}};\n", .{name});
            continue;
        }
        const init = decl.ast.init_node.unwrap() orelse continue;
        const value = if (ast.nodeTag(init) == .string_literal)
            ast.tokenSlice(ast.nodeMainToken(init))
        else
            "@import(\"style.zig\").prefix";
        try out.writer.print("pub const prefix = {s};\n", .{value});
    }
    return try out.toOwnedSlice();
}

// The source of `ast`, with `zx.css(@import("style.zig"))` importing the names-only file.
pub fn importNames(gpa: Allocator, ast: *const Ast) ![]u8 {
    comptime std.debug.assert(names_filename.len == "style.zig".len);
    const source = try gpa.dupe(u8, ast.source);
    for (0..ast.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (ast.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }
        const token = ast.nodeMainToken(node);
        if (!std.mem.eql(u8, ast.tokenSlice(token), "@import")) continue;
        if (!std.mem.endsWith(u8, ast.source[0..ast.tokenStart(token)], "zx.css(")) continue;
        const arg = ast.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse continue;
        if (ast.nodeTag(arg) != .string_literal) continue;
        const literal = ast.nodeMainToken(arg);
        const path = std.mem.trim(u8, ast.tokenSlice(literal), "\"");
        if (!std.mem.eql(u8, std.Io.Dir.path.basename(path), "style.zig")) continue;
        const end = ast.tokenStart(literal) + 1 + path.len;
        @memcpy(source[end - names_filename.len .. end], names_filename);
    }
    return source;
}
