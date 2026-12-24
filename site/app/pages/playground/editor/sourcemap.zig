// Finds the Zig that a position in a `.zx` file became, from the map `zx transpile` embeds.
// Editor columns are in UTF-16 units, the map's in bytes; both count from 0.
const std = @import("std");
const sourcemap = @import("lang").sourcemap;

pub const Map = sourcemap.PositionMap;
const Mapping = sourcemap.Mapping;

pub const Range = struct { line: usize, start: usize, end: usize };

/// Transpiled Zig without its trailing map comments.
pub fn stripMap(zig: []const u8) []const u8 {
    return zig[0 .. std.mem.findLast(u8, zig, "\n" ++ sourcemap.map_prefix) orelse zig.len];
}

pub fn generatedRange(map: Map, source: []const u8, zig: []const u8, line: usize, column: usize) ?Range {
    const text = lineAt(source, line) orelse return null;
    const col = nodeColumn(text, byteColumn(text, column));

    // The closest mappings at or before the cursor.
    var best: ?Mapping = null;
    for (map.entries) |m| {
        if (m.source_line > line or (m.source_line == line and m.source_column > col)) continue;
        if (best == null or order(m, best.?) == .gt) best = m;
    }
    var target = best orelse return null;
    // One source position can become several pieces; the one spelled the same is the node itself.
    if (wordAt(source, target.source_line, target.source_column)) |word| for (map.entries) |m| {
        if (order(m, target) != .eq) continue;
        const generated = wordAt(zig, m.generated_line, m.generated_column) orelse continue;
        if (std.mem.eql(u8, generated, word)) target = m;
    };

    const zig_line = std.math.cast(usize, target.generated_line) orelse return null;
    const zig_text = lineAt(zig, zig_line) orelse return null;
    const start = @min(std.math.cast(usize, target.generated_column) orelse return null, zig_text.len);
    return .{
        .line = zig_line,
        .start = utf16Len(zig_text[0..start]),
        .end = utf16Len(zig_text[0 .. start + pieceLen(zig_text[start..])]),
    };
}

fn order(a: Mapping, b: Mapping) std.math.Order {
    const lines = std.math.order(a.source_line, b.source_line);
    return if (lines != .eq) lines else std.math.order(a.source_column, b.source_column);
}

// Where the node under the cursor starts: past indentation, `<` and `{`, or the word just left of it.
fn nodeColumn(text: []const u8, col: usize) usize {
    if (col > 0 and (col == text.len or !isWord(text[col])) and isWord(text[col - 1])) return col - 1;
    var at = @max(col, text.len - std.mem.trimStart(u8, text, " \t").len);
    while (at < text.len) : (at += 1) switch (text[at]) {
        '{' => {},
        '<' => if (at + 1 < text.len and text[at + 1] == '/') break,
        else => break,
    };
    return at;
}

fn wordAt(text: []const u8, line: i32, column: i32) ?[]const u8 {
    const full = lineAt(text, std.math.cast(usize, line) orelse return null) orelse return null;
    const rest = full[@min(std.math.cast(usize, column) orelse return null, full.len)..];
    const sigil = @intFromBool(std.mem.startsWith(u8, rest, "@"));
    const len = wordLen(rest[sigil..]);
    return if (len == 0) null else rest[0 .. sigil + len];
}

// `_zx.txt("…")` calls whole, otherwise one token.
fn pieceLen(rest: []const u8) usize {
    if (std.mem.startsWith(u8, rest, "_zx.")) {
        const call = std.mem.trimEnd(u8, rest, " \t\r");
        return if (std.mem.endsWith(u8, call, ",") or std.mem.endsWith(u8, call, ";")) call.len - 1 else call.len;
    }
    if (rest.len == 0) return 0;
    if (rest[0] == '"') {
        var i: usize = 1;
        while (i < rest.len) : (i += 1) switch (rest[i]) {
            '\\' => i += 1,
            '"' => return i + 1,
            else => {},
        };
        return 1;
    }
    const sigil = @intFromBool(rest[0] == '.' or rest[0] == '@');
    const len = wordLen(rest[sigil..]);
    if (len > 0) return sigil + len;
    if (std.ascii.isWhitespace(rest[0])) return 0;
    return @min(std.unicode.utf8ByteSequenceLength(rest[0]) catch 1, rest.len);
}

fn wordLen(text: []const u8) usize {
    for (text, 0..) |c, i| if (!isWord(c)) return i;
    return text.len;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn lineAt(text: []const u8, line: usize) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (0..line) |_| _ = lines.next() orelse return null;
    return lines.next();
}

fn byteColumn(text: []const u8, column: usize) usize {
    const view = std.unicode.Utf8View.init(text) catch return @min(column, text.len);
    var it = view.iterator();
    var units: usize = 0;
    while (units < column) units += std.unicode.utf16CodepointSequenceLength(it.nextCodepoint() orelse break) catch 1;
    return it.i;
}

fn utf16Len(text: []const u8) usize {
    return std.unicode.calcUtf16LeLen(text) catch text.len;
}
