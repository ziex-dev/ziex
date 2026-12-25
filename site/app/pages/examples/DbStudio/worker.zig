// Tree-sitter SQL tokens for the studio editor, off the page's main thread (see `zx.worker`).
const std = @import("std");
const DbStudio = @import("../DbStudio.zig");
const sql = @import("sql.zig");

var parser: ?*sql.Parser = null;

pub fn tokenize(gpa: std.mem.Allocator, src: []const u8) ![]const DbStudio.Token {
    if (parser == null) parser = try sql.createParser();
    return sql.parse(parser.?, gpa, src);
}
