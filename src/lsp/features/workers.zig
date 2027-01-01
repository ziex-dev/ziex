// The shadow of a `worker.zig` (see `shadow.zig`): its functions are fields, as the page calls them.
const std = @import("std");

const Ast = std.zig.Ast;

pub fn fields(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    const tree: Ast = try .parse(arena, try arena.dupeSentinel(u8, source, 0), .{ .mode = .zig });
    var file: File = .{ .arena = arena, .tree = &tree };

    var zx: ?[]const u8 = null;
    for (tree.rootDecls()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        const init = tree.getNodeSource(decl.ast.init_node.unwrap() orelse continue);
        const name = tree.tokenSlice(decl.ast.mut_token + 1);
        if (std.mem.eql(u8, init, "@This()")) try file.self_names.append(arena, name);
        if (std.mem.eql(u8, init, "@import(\"zx\")")) zx = name;
    }
    file.zx = zx orelse "zx";

    for (tree.rootDecls()) |node| {
        if (tree.fullContainerField(node) != null) {
            const last = tree.lastToken(node);
            const end = if (last + 1 < tree.tokens.len and tree.tokenTag(last + 1) == .comma) last + 1 else last;
            try file.replace(tree.tokenStart(tree.firstToken(node)), file.tokenEnd(end), "");
        } else if (tree.nodeTag(node) == .fn_decl) try file.function(node);
    }
    try file.out.appendSlice(arena, source[file.pos..]);
    if (zx == null) try file.out.appendSlice(arena, "\nconst zx = @import(\"zx\");\n");
    return file.out.items;
}

const File = struct {
    arena: std.mem.Allocator,
    tree: *const Ast,
    out: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    self_names: std.ArrayList([]const u8) = .empty,
    zx: []const u8 = "zx",

    // Line breaks stay.
    fn replace(file: *File, start: usize, end: usize, text: []const u8) !void {
        const source = file.tree.source;
        try file.out.appendSlice(file.arena, source[file.pos..start]);
        try file.out.appendSlice(file.arena, text);
        try file.out.appendNTimes(file.arena, '\n', std.mem.countScalar(u8, source[start..end], '\n'));
        file.pos = end;
    }

    fn tokenEnd(file: *const File, token: Ast.TokenIndex) usize {
        return file.tree.tokenStart(token) + file.tree.tokenSlice(token).len;
    }

    // `pub fn add(self: *Notes, body: []const u8) E!i64 {...}` becomes
    // `       add: fn (body: []const u8) (E || zx.client.Worker.Error)!i64,`.
    fn function(file: *File, node: Ast.Node.Index) !void {
        const tree = file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node) orelse return;
        const name_token = proto.name_token orelse return;
        const result = proto.ast.return_type.unwrap() orelse return;
        const name = tree.tokenSlice(name_token);

        var takes_self = false;
        var takes_io = false;
        var is_generic = false;
        var rest: ?usize = null;
        var count: usize = 0;
        var params = proto.iterate(tree);
        while (params.next()) |param| : (count += 1) {
            const type_expr = param.type_expr orelse {
                is_generic = true;
                continue;
            };
            if (param.comptime_noalias) |token| is_generic = is_generic or tree.tokenTag(token) == .keyword_comptime;
            const text = tree.getNodeSource(type_expr);
            if (count == 0) takes_self = file.isSelf(text);
            if (count == 1) rest = tree.tokenStart(param.name_token orelse tree.firstToken(type_expr));
            if (std.mem.eql(u8, text, "std.Io") or std.mem.eql(u8, text, "Io")) takes_io = true;
        }

        const start = tree.tokenStart(tree.firstToken(node));
        const end = file.tokenEnd(tree.lastToken(node));
        const is_hidden = proto.visib_token == null or is_generic or
            std.mem.eql(u8, name, "init") or std.mem.eql(u8, name, "deinit");
        if (is_hidden) {
            // ZLS would offer it as a method.
            if (takes_self) try file.replace(start, end, "");
            return;
        }

        const name_start = tree.tokenStart(name_token);
        const indent = try file.arena.alloc(u8, name_start - start);
        @memset(indent, ' ');
        try file.replace(start, name_start, indent);
        try file.replace(file.tokenEnd(name_token), tree.tokenStart(proto.lparen), ": fn ");
        const after_paren = file.tokenEnd(proto.lparen);
        const result_first = tree.firstToken(result);
        const is_inferred = tree.tokenTag(result_first - 1) == .bang;
        if (takes_self) {
            const rparen = tree.tokenStart(file.rparenBefore(if (is_inferred) result_first - 1 else result_first));
            try file.replace(after_paren, rest orelse rparen, "");
        }

        const errors = try file.arena.print("{s}.client.Worker.Error{s}", .{ file.zx, if (takes_io) " || error{Canceled}" else "" });
        const result_start = tree.tokenStart(result_first);
        if (tree.nodeTag(result) == .error_union) {
            const set, _ = tree.nodeData(result).node_and_node;
            const set_end = file.tokenEnd(tree.lastToken(set));
            try file.replace(result_start, set_end, try file.arena.print("({s} || {s})", .{ tree.source[result_start..set_end], errors }));
        } else {
            const from = if (is_inferred) tree.tokenStart(result_first - 1) else result_start;
            const format: []const u8 = if (takes_io) try file.arena.print("({s})!", .{errors}) else try file.arena.print("{s}!", .{errors});
            try file.replace(from, result_start, format);
        }
        try file.replace(file.tokenEnd(tree.lastToken(result)), end, ",");
    }

    fn rparenBefore(file: *const File, token: Ast.TokenIndex) Ast.TokenIndex {
        var i = token - 1;
        while (file.tree.tokenTag(i) != .r_paren) i -= 1;
        return i;
    }

    fn isSelf(file: *const File, type_text: []const u8) bool {
        const pointee = std.mem.cutPrefix(u8, type_text, "*") orelse type_text;
        const name = std.mem.cutPrefix(u8, pointee, "const ") orelse pointee;
        if (std.mem.eql(u8, name, "@This()")) return true;
        return for (file.self_names.items) |own| {
            if (std.mem.eql(u8, own, name)) break true;
        } else false;
    }
};
