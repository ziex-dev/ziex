const std = @import("std");
const lsp = @import("lsp");
const lang = @import("lang");
const shadow = @import("features/shadow.zig");
const isComponent = lang.Ast.check.elements.isComponent;

pub const Encoding = lsp.offsets.Encoding;
pub const Position = lsp.types.flat.Position;
pub const Range = lsp.types.flat.Range;

// Byte offset of `pos` in `source`. Positions past the end of their line (or
// past the end of the document) are clamped.
pub fn positionToOffset(source: []const u8, pos: Position, encoding: Encoding) usize {
    return lsp.offsets.positionToIndex(source, pos, encoding);
}

// Position of the byte at `offset` in `source`.
pub fn offsetToPosition(source: []const u8, offset: usize, encoding: Encoding) Position {
    return lsp.offsets.indexToPosition(source, @min(offset, source.len), encoding);
}

// Position of a `line`/`byte_column` pair, such as a diagnostic.
pub fn byteColumnToPosition(source: []const u8, line: u32, byte_column: u32, encoding: Encoding) Position {
    return lsp.offsets.convertPositionEncoding(
        source,
        .{ .line = line, .character = byte_column },
        .@"utf-8",
        encoding,
    );
}

// Apply one `textDocument/didChange` incremental edit and return the new
// document. Caller owns the returned memory.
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

// The ZX as ZLS should see it: Zig, and of the same length, so that offsets stay the same.
// Every `(<…>)` becomes a tuple of its code and components: `(<p a={x}><A/></p>)` -> `(.{    x,  A,    })`.
pub fn zlsView(allocator: std.mem.Allocator, tree: *const lang.Parse) ![]u8 {
    const out = try allocator.dupe(u8, tree.source);
    // Outer code comes first, so nested code is put back into a blanked block.
    for (tree.codes) |code| {
        if (code != tree.root) {
            const span = code.span();
            @memcpy(out[span.start..span.end], code.source);
            if (span.end < out.len and out[span.end] == ' ' and tree.source[span.end] == '}') out[span.end] = ',';
        }
        for (code.blocks) |block| {
            const markup = std.mem.trimEnd(u8, tree.text(block.element.span), &std.ascii.whitespace);
            const tuple = out[block.element.span.start..][0..markup.len];
            for (tuple) |*c| {
                if (c.* != '\n' and c.* != '\r') c.* = ' ';
            }
            if (!openTuple(tuple, tree, block.element)) continue;
            tuple[tuple.len - 1] = '}';
            showComponents(tuple, tree, block.element, block.element.span.start);
        }
    }
    shadow.importShadows(out);
    return out;
}

// `.{`, or `Card{` for a component. The shortest element, `<a/>`, has room for either and
// the closing brace; a half-typed one may not.
fn openTuple(tuple: []u8, tree: *const lang.Parse, element: *const lang.Parse.Element) bool {
    const name = tree.text(element.name);
    if (isComponent(name)) {
        const at = element.name.start - element.span.start;
        if (showName(tuple[0 .. tuple.len - 1], at, name, '{')) return true;
        // Enough to complete it.
        @memcpy(tuple[at..][0..name.len], name);
        return false;
    }
    if (tuple.len < 4 or tuple[1] != ' ') return false;
    tuple[0..2].* = ".{".*;
    return true;
}

// The components inside `element`, and its closing tag. `tuple` starts at `start`.
fn showComponents(tuple: []u8, tree: *const lang.Parse, element: *const lang.Parse.Element, start: u32) void {
    for (element.children) |child| {
        if (child != .element) continue;
        const name = child.element.name;
        if (isComponent(tree.text(name))) _ = showName(tuple, name.start - start, tree.text(name), ',');
        showComponents(tuple, tree, child.element, start);
    }
    const close = element.close orelse return;
    if (isComponent(tree.text(close.name))) _ = showName(tuple, close.name.start - start, tree.text(close.name), ',');
}

// Writes `name` and the `end` after it, on the next line if need be; the end of the tuple is
// one too. False if there is no room.
fn showName(tuple: []u8, at: usize, name: []const u8, end: u8) bool {
    const end_pos = std.mem.findAnyPos(u8, tuple, at + name.len, " }") orelse return false;
    @memcpy(tuple[at..][0..name.len], name);
    if (tuple[end_pos] == ' ') tuple[end_pos] = end;
    return true;
}
