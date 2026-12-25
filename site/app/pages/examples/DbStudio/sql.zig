// Tree-sitter SQL tokens, for the studio's editor and the docs' code blocks.
const std = @import("std");
const ts = @import("tree_sitter");
const ts_sql = @import("tree_sitter_sql");
const DbStudio = @import("../DbStudio.zig");

pub const Parser = ts.Parser;
const Kind = DbStudio.Kind;

pub fn createParser() !*Parser {
    const parser = Parser.create();
    errdefer parser.destroy();
    try parser.setLanguage(ts.Language.fromRaw(ts_sql.language()));
    return parser;
}

pub fn tokens(gpa: std.mem.Allocator, src: []const u8) ![]const DbStudio.Token {
    const parser = try createParser();
    defer parser.destroy();
    return parse(parser, gpa, src);
}

pub fn parse(parser: *Parser, gpa: std.mem.Allocator, src: []const u8) ![]const DbStudio.Token {
    const tree = parser.parseString(src, null) orelse return error.ParseFailed;
    defer tree.destroy();

    var list: std.ArrayList(DbStudio.Token) = .empty;
    var cursor = tree.walk();
    defer cursor.destroy();

    walk: while (true) {
        const node = cursor.node();
        if (atomic(node)) {
            if (node.endByte() > node.startByte())
                try list.append(gpa, .{ .start = node.startByte(), .end = node.endByte(), .kind = classify(node, src) });
        } else if (cursor.gotoFirstChild()) continue;

        while (!cursor.gotoNextSibling()) if (!cursor.gotoParent()) break :walk;
    }
    return list.items;
}

fn atomic(node: ts.Node) bool {
    if (node.childCount() == 0) return true;
    const kind = node.kind();
    return eql(kind, "identifier") or eql(kind, "literal") or eql(kind, "comment") or eql(kind, "marginalia");
}

fn classify(node: ts.Node, src: []const u8) Kind {
    const kind = node.kind();
    if (std.mem.startsWith(u8, kind, "keyword_")) return .keyword;
    if (eql(kind, "comment") or eql(kind, "marginalia")) return .comment;
    if (eql(kind, "parameter")) return .param;
    if (eql(kind, "literal")) {
        const c = src[node.startByte()];
        return if (std.ascii.isDigit(c) or c == '-' or c == '.') .number else .string;
    }
    if (eql(kind, "identifier")) {
        const parent = node.parent() orelse return .plain;
        const p = parent.kind();
        if (eql(p, "field") or eql(p, "column_definition")) return .column;
        if (eql(p, "object_reference")) {
            const grand = parent.parent() orelse return .table;
            return if (eql(grand.kind(), "invocation")) .function else .table;
        }
        if (eql(p, "relation") or eql(p, "term")) return .alias;
        return .plain;
    }
    if (!node.isNamed() and std.mem.findNone(u8, kind, "=<>!+-*/%|&^~:") == null) return .operator;
    return .plain;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
