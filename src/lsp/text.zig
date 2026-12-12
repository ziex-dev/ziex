const std = @import("std");
const lsp = @import("lsp");
const lang = @import("lang");

const NodeKind = lang.Parse.NodeKind;

pub const Encoding = lsp.offsets.Encoding;
pub const Position = lsp.types.flat.Position;
pub const Range = lsp.types.flat.Range;

/// Byte offset of `pos` in `source`. Positions past the end of their line (or
/// past the end of the document) are clamped.
pub fn positionToOffset(source: []const u8, pos: Position, encoding: Encoding) usize {
    return lsp.offsets.positionToIndex(source, pos, encoding);
}

/// Position of the byte at `offset` in `source`.
pub fn offsetToPosition(source: []const u8, offset: usize, encoding: Encoding) Position {
    return lsp.offsets.indexToPosition(source, @min(offset, source.len), encoding);
}

/// Position of a `line`/`byte_column` pair, such as a tree-sitter point.
pub fn byteColumnToPosition(source: []const u8, line: u32, byte_column: u32, encoding: Encoding) Position {
    return lsp.offsets.convertPositionEncoding(
        source,
        .{ .line = line, .character = byte_column },
        .@"utf-8",
        encoding,
    );
}

/// Apply one `textDocument/didChange` incremental edit and return the new
/// document. Caller owns the returned memory.
pub fn applyIncrementalChange(
    allocator: std.mem.Allocator,
    source: []const u8,
    range: Range,
    new_text: []const u8,
    encoding: Encoding,
) ![]const u8 {
    const start_offset = positionToOffset(source, range.start, encoding);
    const end_offset = positionToOffset(source, range.end, encoding);
    if (start_offset > end_offset) return error.InvalidRange;

    const new_len = start_offset + new_text.len + (source.len - end_offset);
    const result = try allocator.alloc(u8, new_len);
    @memcpy(result[0..start_offset], source[0..start_offset]);
    @memcpy(result[start_offset..][0..new_text.len], new_text);
    @memcpy(result[start_offset + new_text.len ..], source[end_offset..]);
    return result;
}

/// The `.zx` source as ZLS should see it, byte for byte the same length so every
/// offset maps 1:1. ZLS parses `.zx` files as Zig, and a markup block fails to parse,
/// dropping the whole expression it sits in (no hover/definition on `{count}`,
/// `onclick={...}`, `for` payloads). Each well-formed `(<...>)` block becomes a tuple
/// of its Zig code: `(<p a={x}>{y}</p>)` -> `(.{   x,  y,   })`.
/// Leftover single-line backtick templates (in blocks that don't parse) become
/// `"..."` literals so they don't derail ZLS's error recovery.
pub fn zlsView(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, source);
    if (lang.Parse.parse(allocator, source, .zx)) |parsed| {
        var parse = parsed;
        defer parse.deinit(allocator);
        markupToTuples(source, out, parse.tree.rootNode());
    } else |_| {}
    templatesToStrings(out);
    return out;
}

/// Whether `offset` is in `.zx` markup (tags, attribute names, text), not in the Zig
/// code of a `{...}` inside it. ZLS sees only blanks there, so it has nothing to offer.
pub fn inMarkup(allocator: std.mem.Allocator, source: []const u8, offset: usize) bool {
    var parse = lang.Parse.parse(allocator, source, .zx) catch return false;
    defer parse.deinit(allocator);
    const at: u32 = @intCast(@min(offset, source.len));
    var node = parse.tree.rootNode().descendantForByteRange(at, at);
    while (node) |n| : (node = n.parent()) {
        // Half-typed code (`<p>{fo`): let ZLS try.
        if (n.isError()) return false;
        switch (NodeKind.fromNode(n)) {
            .zx_expression_block,
            .zx_template_substitution,
            .zx_spread_attribute,
            .zx_shorthand_attribute,
            .zx_builtin_shorthand_attribute,
            => return false,
            .zx_element,
            .zx_self_closing_element,
            .zx_fragment,
            .zx_start_tag,
            .zx_end_tag,
            .zx_attribute,
            .zx_child,
            .zx_text,
            => return true,
            else => {},
        }
    }
    return false;
}

// Pre-order, so an outer block is rewritten before the blocks nested in its code.
fn markupToTuples(source: []const u8, out: []u8, node: anytype) void {
    if (NodeKind.fromNode(node) == .zx_block and !node.hasError()) {
        if (node.namedChild(0)) |root| {
            const start = root.startByte();
            const end = root.endByte();
            // The shortest root, `<a/>`, still has room for `.{` and `}`.
            if (end - start >= 4) {
                for (out[start..end], source[start..end]) |*o, c| o.* = if (c == '\n' or c == '\r') c else ' ';
                out[start] = '.';
                out[start + 1] = '{';
                out[end - 1] = '}';
                keepCode(source, out, root);
            }
        }
    }
    var i: u32 = 0;
    while (i < node.childCount()) : (i += 1) {
        if (node.child(i)) |child| markupToTuples(source, out, child);
    }
}

// `{expr}`, `{..expr}`, `{name}`, `@{name}` -> the code, with `}` as the tuple comma.
fn keepCode(source: []const u8, out: []u8, node: anytype) void {
    const field: ?[]const u8 = switch (NodeKind.fromNode(node)) {
        .zx_expression_block, .zx_template_substitution, .zx_spread_attribute => "expression",
        .zx_shorthand_attribute, .zx_builtin_shorthand_attribute => "name",
        else => null,
    };
    if (field) |name| {
        const code = node.childByFieldName(name) orelse return;
        @memcpy(out[code.startByte()..code.endByte()], source[code.startByte()..code.endByte()]);
        if (source[node.endByte() - 1] == '}') out[node.endByte() - 1] = ',';
        return;
    }
    var i: u32 = 0;
    while (i < node.childCount()) : (i += 1) {
        if (node.child(i)) |child| keepCode(source, out, child);
    }
}

fn templatesToStrings(out: []u8) void {
    var i: usize = 0;
    while (i < out.len) {
        switch (out[i]) {
            '/' => if (i + 1 < out.len and out[i + 1] == '/') {
                i = std.mem.findScalarPos(u8, out, i, '\n') orelse out.len;
                continue;
            },
            '"' => {
                i = skipQuoted(out, i, '"');
                continue;
            },
            '\'' => {
                // Only a real char literal ('a', '\n', '\x41'); a lone apostrophe in text stays.
                const end = std.mem.findScalarPos(u8, out, i + 1, '\'') orelse out.len;
                if (end < out.len and end - i <= 10 and std.mem.findScalar(u8, out[i..end], '\n') == null) {
                    i = end + 1;
                    continue;
                }
            },
            '`' => {
                const end = std.mem.findScalarPos(u8, out, i + 1, '`') orelse break;
                if (std.mem.findScalar(u8, out[i..end], '\n') == null) {
                    out[i] = '"';
                    out[end] = '"';
                    for (out[i + 1 .. end]) |*c| if (c.* == '"' or c.* == '\\') {
                        c.* = ' ';
                    };
                }
                i = end + 1;
                continue;
            },
            else => {},
        }
        i += 1;
    }
}

// Past the closing `quote` (or the end of the line, for an unterminated one).
fn skipQuoted(s: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '\n' => return i,
        else => if (s[i] == quote) return i + 1,
    };
    return s.len;
}
