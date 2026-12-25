// docs_sql <out.zig> [<file>]...
//
// Tokens of the SQL in the docs' snippets, from tree-sitter. Built ahead because the grammar
// is 13 MB of tables, which every edge instance would load.
const std = @import("std");
const lang = @import("lang");
const sql = @import("sql");
const sql_strings = @import("sql_strings");
const Token = lang.Highlight.Token;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.Usage;

    var texts: std.array_hash_map.String(void) = .empty;
    for (args[2..]) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        for (try sql_strings.texts(arena, source)) |text| try texts.put(arena, text, {});
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll(
        \\const std = @import("std");
        \\const Token = @import("lang").Highlight.Token;
        \\
        \\pub const tokens: std.StaticStringMap([]const Token) = .initComptime(.{
        \\
    );
    for (texts.keys()) |text| {
        try w.print("    .{{ \"{f}\", &[_]Token{{\n", .{std.zig.fmtString(text)});
        for (try tokenize(arena, text)) |token|
            try w.print("        .{{ .start = {d}, .end = {d}, .kind = .{t} }},\n", .{ token.start, token.end, token.kind });
        try w.writeAll("    } },\n");
    }
    try w.writeAll("});\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = out.written() });
}

fn tokenize(arena: std.mem.Allocator, text: []const u8) ![]const Token {
    const parsed = try sql.tokens(arena, text);
    var out: std.ArrayList(Token) = .empty;
    for (parsed) |token| {
        var end: usize = token.end;
        const kind: lang.Highlight.Kind = switch (token.kind) {
            // SQLite words that the grammar doesn't know, e.g. `OR REPLACE`.
            .plain => if (isWord(text[token.start..token.end])) .keyword else continue,
            .keyword => .keyword,
            .string => .string,
            .number => .number,
            .comment => .comment,
            .operator => .operator,
            // `?1`: the grammar leaves the number out.
            .param => param: {
                while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
                break :param .constant;
            },
            .table => .type,
            .column, .alias => .variable,
            .function => .function,
        };
        if (out.items.len > 0 and token.start < out.items[out.items.len - 1].end) continue;
        try out.append(arena, .{ .start = token.start, .end = end, .kind = kind });
    }
    return out.items;
}

fn isWord(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isUpper(c)) return false;
    return text.len > 1;
}
