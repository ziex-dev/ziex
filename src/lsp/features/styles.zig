//! ZLS can't evaluate the type that `zx.style.css(@import("style.zig"))` returns, a struct
//! with a string for each class. So the `style.zig` it sees there is another file beside it,
//! which only ZLS knows: that struct, with each field where the class is in `style.zig`.
const std = @import("std");

const Ast = std.zig.Ast;

const sheet_stem = "style";
const sheet_name = sheet_stem ++ ".zig";
// Of the same length, so that offsets stay the same.
const fields_stem = "__css";
const fields_name = fields_stem ++ ".zig";

pub fn isSheet(path: []const u8) bool {
    return std.mem.eql(u8, std.Io.Dir.path.basenamePosix(path), sheet_name);
}

// The file ZLS sees in place of the `style.zig` at `path`.
pub fn fieldsPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ path[0 .. path.len - sheet_name.len], fields_name });
}

// Imports of a `style.zig` that are a function's only argument become imports of its fields.
pub fn importFields(source: []u8) void {
    const start = "(@import(\"";
    var pos: usize = 0;
    while (std.mem.findPos(u8, source, pos, start)) |at| {
        pos = at + start.len;
        const len = std.mem.findScalar(u8, source[pos..], '"') orelse return;
        const path = source[pos..][0..len];
        pos += len;
        if (at == 0 or !isIdent(source[at - 1])) continue;
        if (!isSheet(path) or !std.mem.startsWith(u8, source[pos..], "\"))")) continue;
        @memcpy(path[path.len - fields_name.len ..], fields_name);
    }
}

// The fields file of the `style.zig` with this source.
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

// Names the `style.zig` wherever a result names its fields file. Places are the same in both.
pub fn toSheet(arena: std.mem.Allocator, v: anytype) error{OutOfMemory}!void {
    const T = @TypeOf(v.*);
    if (T == []const u8) {
        if (try sheetText(arena, v.*)) |text| v.* = text;
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (comptime @hasField(T, "changes") and @hasField(T, "documentChanges")) {
                if (v.changes) |*changes| {
                    for (changes.map.keys()) |*uri| try toSheet(arena, uri);
                    try changes.map.reIndex(arena);
                }
                return toSheet(arena, &v.documentChanges);
            }
            inline for (info.field_names) |name| try toSheet(arena, &@field(v.*, name));
        },
        .@"union" => |info| if (info.tag_type != null) switch (v.*) {
            inline else => |*payload| try toSheet(arena, payload),
        },
        .optional => if (v.*) |*payload| try toSheet(arena, payload),
        .pointer => |ptr| if (ptr.size == .slice) {
            for (@constCast(v.*)) |*item| try toSheet(arena, item);
        },
        else => {},
    }
}

// Null if `text` doesn't name a fields file.
fn sheetText(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    var out: ?[]u8 = null;
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, fields_stem)) |at| {
        pos = at + fields_stem.len;
        if ((at > 0 and isIdent(text[at - 1])) or (pos < text.len and isIdent(text[pos]))) continue;
        if (out == null) out = try arena.dupe(u8, text);
        @memcpy(out.?[at..pos], sheet_stem);
    }
    return out;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
