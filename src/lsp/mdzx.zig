//! `.mdzx` documents. ZLS and the ZX features work on the transpiled ZX (the
//! view); its segments move positions between the view and the editor text.
const std = @import("std");
const lsp = @import("lsp");
const lang = @import("lang");
const text = @import("text.zig");

const Range = lsp.types.flat.Range;
const Position = lsp.types.flat.Position;
const Encoding = lsp.offsets.Encoding;

pub fn isMdzxUri(uri: []const u8) bool {
    return std.mem.endsWith(u8, uri, ".mdzx");
}

/// The editor text and its transpiled view.
pub const Doc = struct {
    source: []const u8,
    mapped: lang.Markdown.Mapped,
    encoding: Encoding,

    pub fn view(self: Doc) []const u8 {
        return self.mapped.source;
    }

    pub fn toViewOffset(self: Doc, offset: usize) ?usize {
        return self.mapped.toOut(offset);
    }

    pub fn toViewPosition(self: Doc, pos: Position) ?Position {
        const off = self.mapped.toOut(text.positionToOffset(self.source, pos, self.encoding)) orelse return null;
        return text.offsetToPosition(self.view(), off, self.encoding);
    }

    pub fn toSourcePosition(self: Doc, pos: Position) ?Position {
        const off = self.mapped.toSrc(text.positionToOffset(self.view(), pos, self.encoding)) orelse return null;
        return text.offsetToPosition(self.source, off, self.encoding);
    }

    /// Source range of view bytes `start..end`, when both ends land in one segment.
    pub fn sourceRangeOfView(self: Doc, start: usize, end: usize) ?Range {
        const s = self.mapped.toSrc(start) orelse return null;
        if (s + (end - start) > self.source.len) return null;
        const e = self.mapped.toSrc(end) orelse return null;
        if (e - s != end - start) return null;
        return .{
            .start = text.offsetToPosition(self.source, s, self.encoding),
            .end = text.offsetToPosition(self.source, e, self.encoding),
        };
    }

    fn mapRange(self: Doc, r: Range, dir: Direction) ?Range {
        const from = if (dir == .to_view) self.source else self.view();
        const s = text.positionToOffset(from, r.start, self.encoding);
        const e = text.positionToOffset(from, r.end, self.encoding);
        if (dir == .to_src) return self.sourceRangeOfView(s, e);
        const vs = self.mapped.toOut(s) orelse return null;
        const ve = self.mapped.toOut(e) orelse return null;
        if (ve < vs or ve - vs != e - s) return null;
        return .{
            .start = text.offsetToPosition(self.view(), vs, self.encoding),
            .end = text.offsetToPosition(self.view(), ve, self.encoding),
        };
    }

    fn mapPosition(self: Doc, p: Position, dir: Direction) ?Position {
        return if (dir == .to_view) self.toViewPosition(p) else self.toSourcePosition(p);
    }
};

pub const Direction = enum { to_view, to_src };

/// Moves every `Range` and `Position` in an LSP value between view and source.
/// `failed` is set when one has no counterpart; it is then left as is.
pub const Mapper = struct {
    doc: *const Doc,
    uri: []const u8,
    dir: Direction,
    failed: bool = false,

    /// Every range and position in `v`.
    pub fn all(m: *Mapper, v: anytype) void {
        const T = @TypeOf(v.*);
        if (T == Range) {
            if (m.doc.mapRange(v.*, m.dir)) |r| v.* = r else m.failed = true;
            return;
        }
        if (T == Position) {
            if (m.doc.mapPosition(v.*, m.dir)) |p| v.* = p else m.failed = true;
            return;
        }
        switch (@typeInfo(T)) {
            .@"struct" => |info| inline for (info.field_names) |name| m.all(&@field(v.*, name)),
            .@"union" => |info| if (info.tag_type != null) switch (v.*) {
                inline else => |*payload| m.all(payload),
            },
            .optional => if (v.*) |*payload| m.all(payload),
            .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8) {
                for (@constCast(v.*)) |*item| m.all(item);
            },
            else => {},
        }
    }

    /// Only the ranges that belong to this document (by `uri`, `targetUri` or
    /// `textDocument.uri`); locations in other files stay as they are.
    pub fn forDoc(m: *Mapper, v: anytype) void {
        const T = @TypeOf(v.*);
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                if (comptime isStringField(T, "uri")) {
                    if (std.mem.eql(u8, v.uri, m.uri)) m.all(v);
                    return;
                }
                if (comptime isStringField(T, "targetUri")) {
                    if (std.mem.eql(u8, v.targetUri, m.uri)) {
                        m.all(v);
                    } else if (comptime @hasField(T, "originSelectionRange")) {
                        m.all(&v.originSelectionRange);
                    }
                    return;
                }
                if (comptime @hasField(T, "textDocument") and @hasField(T, "edits")) {
                    if (std.mem.eql(u8, v.textDocument.uri, m.uri)) m.all(&v.edits);
                    return;
                }
                if (comptime @hasField(T, "changes") and @hasField(T, "documentChanges")) {
                    if (v.changes) |changes| {
                        for (changes.map.keys(), changes.map.values()) |key, *edits| {
                            if (std.mem.eql(u8, key, m.uri)) m.all(edits);
                        }
                    }
                    m.forDoc(&v.documentChanges);
                    return;
                }
                inline for (info.field_names) |name| m.forDoc(&@field(v.*, name));
            },
            .@"union" => |info| if (info.tag_type != null) switch (v.*) {
                inline else => |*payload| m.forDoc(payload),
            },
            .optional => if (v.*) |*payload| m.forDoc(payload),
            .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8) {
                for (@constCast(v.*)) |*item| m.forDoc(item);
            },
            else => {},
        }
    }

    fn isStringField(comptime T: type, comptime name: []const u8) bool {
        if (!@hasField(T, name)) return false;
        return @FieldType(T, name) == []const u8;
    }
};

/// Copies of `items` mapped to the source, dropping those that don't map.
pub fn keepMapped(arena: std.mem.Allocator, doc: *const Doc, uri: []const u8, comptime T: type, items: []const T, comptime for_doc: bool) ![]const T {
    var out = try std.ArrayList(T).initCapacity(arena, items.len);
    for (items) |item| {
        var copy = item;
        var m: Mapper = .{ .doc = doc, .uri = uri, .dir = .to_src };
        if (for_doc) m.forDoc(&copy) else m.all(&copy);
        if (!m.failed) out.appendAssumeCapacity(copy);
    }
    return out.items;
}

/// Re-encodes semantic tokens of the view at their source positions, dropping
/// tokens of generated code.
pub fn remapTokens(arena: std.mem.Allocator, doc: *const Doc, data: []const u32) ![]const u32 {
    var out = try std.ArrayList(u32).initCapacity(arena, data.len);
    var line: u32 = 0;
    var char: u32 = 0;
    var prev_line: u32 = 0;
    var prev_char: u32 = 0;
    var i: usize = 0;
    while (i + 5 <= data.len) : (i += 5) {
        if (data[i] > 0) {
            line += data[i];
            char = data[i + 1];
        } else char += data[i + 1];
        const len = data[i + 2];

        const view = doc.view();
        const start = text.positionToOffset(view, .{ .line = line, .character = char }, doc.encoding);
        const end = text.positionToOffset(view, .{ .line = line, .character = char + len }, doc.encoding);
        const r = doc.sourceRangeOfView(start, end) orelse continue;
        if (r.start.line != r.end.line) continue;
        if (r.start.line < prev_line or (r.start.line == prev_line and r.start.character < prev_char and out.items.len > 0)) continue;

        const dl = r.start.line - prev_line;
        const dc = if (dl == 0) r.start.character - prev_char else r.start.character;
        out.appendSliceAssumeCapacity(&.{ dl, dc, len, data[i + 3], data[i + 4] });
        prev_line = r.start.line;
        prev_char = r.start.character;
    }
    return out.items;
}

/// Byte offset of a `line`/byte `column` pair in `s`, clamped to the line.
pub fn lineColToOffset(s: []const u8, line: u32, column: u32) usize {
    var l: u32 = 0;
    var i: usize = 0;
    while (l < line) : (l += 1) {
        i = (std.mem.findScalarPos(u8, s, i, '\n') orelse return s.len) + 1;
    }
    const line_end = std.mem.findScalarPos(u8, s, i, '\n') orelse s.len;
    return @min(i + column, line_end);
}

/// `line`/byte `column` of offset `off` in `s`.
pub fn offsetToLineCol(s: []const u8, off: usize) struct { line: u32, column: u32 } {
    const o = @min(off, s.len);
    const line = std.mem.countScalar(u8, s[0..o], '\n');
    const line_start = if (std.mem.findScalarLast(u8, s[0..o], '\n')) |nl| nl + 1 else 0;
    return .{ .line = @intCast(line), .column = @intCast(o - line_start) };
}

/// Moves a diagnostic of the view to the source; null when it is in generated code.
pub fn sourceDiagnostic(doc: *const Doc, d: lang.Ast.check.Diagnostic) ?lang.Ast.check.Diagnostic {
    const view = doc.view();
    const vs = lineColToOffset(view, d.start_line, d.start_column);
    const ve = @max(vs, lineColToOffset(view, d.end_line, d.end_column));
    const s = doc.mapped.toSrc(vs) orelse return null;
    const e = doc.mapped.toSrc(ve) orelse s;
    const start = offsetToLineCol(doc.source, s);
    const end = offsetToLineCol(doc.source, @max(s, e));
    var out = d;
    out.start_line = start.line;
    out.start_column = start.column;
    out.end_line = end.line;
    out.end_column = end.column;
    return out;
}

/// Byte range of the frontmatter's content (between the `---` lines).
pub fn frontmatterContent(source: []const u8) ?struct { start: usize, end: usize } {
    if (!std.mem.startsWith(u8, source, "---")) return null;
    const first_nl = std.mem.findScalar(u8, source, '\n') orelse return null;
    if (std.mem.trim(u8, source[3..first_nl], " \t\r").len != 0) return null;
    var i = first_nl + 1;
    while (i <= source.len) {
        const nl = std.mem.findScalarPos(u8, source, i, '\n') orelse source.len;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, source[i..nl], " \t\r"), "---")) {
            return .{ .start = first_nl + 1, .end = i };
        }
        if (nl == source.len) break;
        i = nl + 1;
    }
    return null;
}

/// `value` mapped to the source. Slices drop items that don't map; a single
/// value that doesn't map is `error.Unmapped`, and an optional becomes null.
pub fn mapResult(arena: std.mem.Allocator, doc: *const Doc, uri: []const u8, value: anytype, comptime for_doc: bool) error{ OutOfMemory, Unmapped }!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => {
            const v = value orelse return null;
            return mapResult(arena, doc, uri, v, for_doc) catch |err| switch (err) {
                error.Unmapped => null,
                else => |e| e,
            };
        },
        .@"union" => |info| if (info.tag_type != null) switch (value) {
            inline else => |payload, tag| return @unionInit(T, @tagName(tag), try mapResult(arena, doc, uri, payload, for_doc)),
        },
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8) {
            return keepMapped(arena, doc, uri, ptr.child, value, for_doc);
        },
        else => {},
    }
    var copy = value;
    var m: Mapper = .{ .doc = doc, .uri = uri, .dir = .to_src };
    if (for_doc) m.forDoc(&copy) else m.all(&copy);
    if (m.failed) return error.Unmapped;
    return copy;
}

/// Completion items keep their label when their edits don't map.
pub fn mapCompletion(doc: *const Doc, uri: []const u8, v: anytype) void {
    const T = @TypeOf(v.*);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (comptime @hasField(T, "label") and @hasField(T, "textEdit")) {
                inline for (.{ "textEdit", "additionalTextEdits" }) |name| {
                    if (comptime @hasField(T, name)) {
                        var m: Mapper = .{ .doc = doc, .uri = uri, .dir = .to_src };
                        m.all(&@field(v.*, name));
                        if (m.failed) @field(v.*, name) = null;
                    }
                }
                return;
            }
            inline for (info.field_names) |name| mapCompletion(doc, uri, &@field(v.*, name));
        },
        .@"union" => |info| if (info.tag_type != null) switch (v.*) {
            inline else => |*payload| mapCompletion(doc, uri, payload),
        },
        .optional => if (v.*) |*payload| mapCompletion(doc, uri, payload),
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8) {
            for (@constCast(v.*)) |*item| mapCompletion(doc, uri, item);
        },
        else => {},
    }
}

/// The first range in `v` that belongs to this document, in view coordinates.
pub fn firstDocRange(v: anytype, uri: []const u8) ?Range {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .@"struct" => {
            if (comptime @hasField(T, "uri") and @hasField(T, "range")) {
                return if (std.mem.eql(u8, v.uri, uri)) v.range else null;
            }
            if (comptime @hasField(T, "targetUri") and @hasField(T, "targetSelectionRange")) {
                return if (std.mem.eql(u8, v.targetUri, uri)) v.targetSelectionRange else null;
            }
            return null;
        },
        .@"union" => |info| if (info.tag_type != null) switch (v) {
            inline else => |payload| return firstDocRange(payload, uri),
        } else return null,
        .optional => return if (v) |payload| firstDocRange(payload, uri) else null,
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8) {
            for (v) |item| if (firstDocRange(item, uri)) |r| return r;
            return null;
        } else return null,
        else => return null,
    }
}

/// When `r` is the name in a generated `const name = self.name;` binding, the
/// view position of the field access, so a lookup can continue to the field.
pub fn bindingField(doc: *const Doc, r: Range) ?Position {
    const view = doc.view();
    const start = text.positionToOffset(view, r.start, doc.encoding);
    if (doc.mapped.toSrc(start) != null) return null;
    const line_start = if (std.mem.findScalarLast(u8, view[0..start], '\n')) |nl| nl + 1 else 0;
    const line_end = std.mem.findScalarPos(u8, view, start, '\n') orelse view.len;
    const line = view[line_start..line_end];
    const trimmed = std.mem.trimStart(u8, line, " ");
    if (!std.mem.startsWith(u8, trimmed, "const ")) return null;
    const self_at = std.mem.find(u8, line, "= self.") orelse return null;
    const field_off = line_start + self_at + "= self.".len;
    return text.offsetToPosition(view, field_off, doc.encoding);
}

/// When the identifier at view position `pos` is a field the body binds
/// (`const name = self.name;`), the view position of that field access.
pub fn fieldAccessAt(doc: *const Doc, pos: Position) ?Position {
    const view = doc.view();
    const at = text.positionToOffset(view, pos, doc.encoding);
    var start = at;
    while (start > 0 and isIdent(view[start - 1])) start -= 1;
    var end = at;
    while (end < view.len and isIdent(view[end])) end += 1;
    if (start == end) return null;
    const name = view[start..end];

    var buf: [256]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "const {s} = self.{s};", .{ name, name }) catch return null;
    const binding = std.mem.find(u8, view, needle) orelse return null;
    return text.offsetToPosition(view, binding + needle.len - name.len - 1, doc.encoding);
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
