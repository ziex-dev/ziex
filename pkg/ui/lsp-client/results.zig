// What servers answer comes in several shapes; these are the ones an editor works with,
// in bytes instead of lines and characters.
const std = @import("std");
const lsp = @import("lsp");
const Document = @import("Document.zig");
const types = lsp.types;
const Encoding = lsp.offsets.Encoding;
const Allocator = std.mem.Allocator;
const Span = Document.Span;

// --- Places --- //

pub const Target = struct { uri: []const u8, range: types.Range };

// From definition, declaration, type definition, implementation and references requests.
pub fn targets(arena: Allocator, result: anytype) ![]Target {
    var out: std.ArrayList(Target) = .empty;
    try addTargets(arena, &out, result);
    return out.items;
}

fn addTargets(arena: Allocator, out: *std.ArrayList(Target), v: anytype) !void {
    const T = @TypeOf(v);
    if (T == types.Location) return out.append(arena, .{ .uri = v.uri, .range = v.range });
    if (T == types.LocationLink) return out.append(arena, .{ .uri = v.targetUri, .range = v.targetSelectionRange });
    switch (@typeInfo(T)) {
        .optional => if (v) |x| try addTargets(arena, out, x),
        .pointer => for (v) |x| try addTargets(arena, out, x),
        .@"union" => switch (v) {
            inline else => |x| try addTargets(arena, out, x),
        },
        else => @compileError("not a place: " ++ @typeName(T)),
    }
}

// --- Texts --- //

pub const Markup = struct { text: []const u8, markdown: bool };

// The parts of a hover, some of which are code in a language.
pub fn hover(arena: Allocator, h: types.Hover) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (h.contents) {
        .markup_content => |m| try out.appendSlice(arena, try markdown(arena, .{ .text = m.value, .markdown = m.kind == .markdown })),
        .marked_string => |m| try marked(arena, &out, m),
        .marked_strings => |list| for (list, 0..) |m, i| {
            if (i > 0) try out.appendSlice(arena, "\n\n");
            try marked(arena, &out, m);
        },
    }
    return out.items;
}

fn marked(arena: Allocator, out: *std.ArrayList(u8), m: types.Hover.DeprecatedMarkedString) !void {
    switch (m) {
        .string => |s| try out.appendSlice(arena, s),
        .marked_string_with_language => |c| try out.print(arena, "```{s}\n{s}\n```", .{ c.language, c.value }),
    }
}

pub fn documentation(arena: Allocator, d: types.Documentation) ![]const u8 {
    return switch (d) {
        .string => |s| markdown(arena, .{ .text = s, .markdown = false }),
        .markup_content => |m| markdown(arena, .{ .text = m.value, .markdown = m.kind == .markdown }),
    };
}

// Plain text as Markdown that shows it as it is.
pub fn markdown(arena: Allocator, m: Markup) ![]const u8 {
    if (m.markdown) return m.text;
    var out: std.ArrayList(u8) = .empty;
    for (m.text) |c| switch (c) {
        '\n' => try out.appendSlice(arena, "  \n"),
        '\\', '`', '*', '_', '[', ']', '<', '>', '#', '|', '~', '&' => try out.appendSlice(arena, &.{ '\\', c }),
        else => try out.append(arena, c),
    };
    return out.items;
}

pub fn message(d: types.Diagnostic) []const u8 {
    return switch (d.message) {
        .string => |s| s,
        .markup_content => |m| m.value,
    };
}

// --- Edits --- //

// Sorted and without overlaps, as the protocol asks of servers; `Overlapping` if they aren't.
pub fn edits(arena: Allocator, doc: *const Document, list: []const types.TextEdit, encoding: Encoding) ![]Document.Edit {
    const out = try arena.alloc(Document.Edit, list.len);
    for (out, list) |*o, e| {
        const s = doc.span(e.range, encoding);
        o.* = .{ .from = s.from, .to = s.to, .insert = e.newText };
    }
    std.mem.sort(Document.Edit, out, {}, struct {
        fn less(_: void, a: Document.Edit, b: Document.Edit) bool {
            return if (a.from == b.from) a.to < b.to else a.from < b.from;
        }
    }.less);
    // Insertions at one place go in the order they were given.
    var n: usize = 0;
    for (out) |e| {
        if (n > 0) {
            const last = &out[n - 1];
            if (e.from < last.to) return error.Overlapping;
            if (e.from == last.to and (e.from == e.to or last.from == last.to)) {
                last.* = .{ .from = last.from, .to = e.to, .insert = try std.mem.concat(arena, u8, &.{ last.insert, e.insert }) };
                continue;
            }
        }
        out[n] = e;
        n += 1;
    }
    return out[0..n];
}

pub const FileEdit = union(enum) {
    edit: struct { uri: []const u8, version: ?i32 = null, edits: []const types.TextEdit },
    create: struct { uri: []const u8, overwrite: bool, ignore_existing: bool },
    rename: struct { from: []const u8, to: []const u8, overwrite: bool, ignore_existing: bool },
    delete: struct { uri: []const u8, recursive: bool, ignore_missing: bool },
};

// In the order they are to be made.
pub fn fileEdits(arena: Allocator, e: types.WorkspaceEdit) ![]FileEdit {
    var out: std.ArrayList(FileEdit) = .empty;
    if (e.documentChanges) |changes| {
        for (changes) |c| switch (c) {
            .text_document_edit => |d| {
                const list = try arena.alloc(types.TextEdit, d.edits.len);
                for (list, d.edits) |*o, x| o.* = switch (x) {
                    .text_edit => |t| t,
                    .annotated_text_edit => |t| .{ .range = t.range, .newText = t.newText },
                    .snippet_text_edit => |t| .{ .range = t.range, .newText = t.snippet.value },
                };
                try out.append(arena, .{ .edit = .{ .uri = d.textDocument.uri, .version = d.textDocument.version, .edits = list } });
            },
            // A deletion has all that a creation needs, so it's parsed as one.
            .create_file => |f| if (std.mem.eql(u8, f.kind, "delete"))
                try out.append(arena, .{ .delete = .{ .uri = f.uri, .recursive = false, .ignore_missing = true } })
            else
                try out.append(arena, .{ .create = .{
                    .uri = f.uri,
                    .overwrite = if (f.options) |o| o.overwrite orelse false else false,
                    .ignore_existing = if (f.options) |o| o.ignoreIfExists orelse false else false,
                } }),
            .rename_file => |f| try out.append(arena, .{ .rename = .{
                .from = f.oldUri,
                .to = f.newUri,
                .overwrite = if (f.options) |o| o.overwrite orelse false else false,
                .ignore_existing = if (f.options) |o| o.ignoreIfExists orelse false else false,
            } }),
            .delete_file => |f| try out.append(arena, .{ .delete = .{
                .uri = f.uri,
                .recursive = if (f.options) |o| o.recursive orelse false else false,
                .ignore_missing = if (f.options) |o| o.ignoreIfNotExists orelse false else false,
            } }),
        };
    } else if (e.changes) |changes| {
        for (changes.map.keys(), changes.map.values()) |uri, list| try out.append(arena, .{ .edit = .{ .uri = uri, .edits = list } });
    }
    return out.items;
}

// --- Semantic tokens --- //

pub const Token = struct {
    from: u32,
    to: u32,
    // Indexes and bits into the server's legend.
    type: u32,
    modifiers: u32,
};

pub fn legend(c: types.ServerCapabilities) ?types.semantic_tokens.Options.Legend {
    return switch (c.semanticTokensProvider orelse return null) {
        inline else => |o| o.legend,
    };
}

// Tokens the text has no place for are left out.
pub fn semanticTokens(arena: Allocator, doc: *const Document, data: []const u32, encoding: Encoding) ![]Token {
    var out: std.ArrayList(Token) = try .initCapacity(arena, data.len / 5);
    var line: u32 = 0;
    var character: u32 = 0;
    var i: usize = 0;
    while (i + 5 <= data.len) : (i += 5) {
        line = std.math.add(u32, line, data[i]) catch break;
        character = if (data[i] > 0) data[i + 1] else std.math.add(u32, character, data[i + 1]) catch break;
        const end = std.math.add(u32, character, data[i + 2]) catch break;
        const s = doc.span(.{ .start = .{ .line = line, .character = character }, .end = .{ .line = line, .character = end } }, encoding);
        if (line >= doc.starts.items.len or s.from >= s.to) continue;
        out.appendAssumeCapacity(.{ .from = s.from, .to = s.to, .type = data[i + 3], .modifiers = data[i + 4] });
    }
    return out.items;
}

// The data that `changes` make of `old`.
pub fn tokensDelta(gpa: Allocator, old: []const u32, changes: []const types.semantic_tokens.Edit) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    const sorted = try gpa.dupe(types.semantic_tokens.Edit, changes);
    defer gpa.free(sorted);
    std.mem.sort(types.semantic_tokens.Edit, sorted, {}, struct {
        fn less(_: void, a: types.semantic_tokens.Edit, b: types.semantic_tokens.Edit) bool {
            return a.start < b.start;
        }
    }.less);
    var at: usize = 0;
    for (sorted) |e| {
        const end = @as(usize, e.start) + e.deleteCount;
        if (e.start < at or end > old.len) return error.InvalidDelta;
        try out.appendSlice(gpa, old[at..e.start]);
        try out.appendSlice(gpa, e.data orelse &.{});
        at = end;
    }
    try out.appendSlice(gpa, old[at..]);
    return out.toOwnedSlice(gpa);
}

// --- Symbols --- //

pub const Symbol = struct {
    name: []const u8,
    detail: []const u8 = "",
    kind: types.SymbolKind,
    // All of it, and its name.
    range: types.Range,
    selection: types.Range,
    depth: u32 = 0,
};

// Parents before their children.
pub fn symbols(arena: Allocator, result: types.DocumentSymbol.Result) ![]Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    switch (result) {
        .symbol_informations => |list| for (list) |s|
            try out.append(arena, .{ .name = s.name, .detail = s.containerName orelse "", .kind = s.kind, .range = s.location.range, .selection = s.location.range }),
        .document_symbols => |list| try addSymbols(arena, &out, list, 0),
    }
    return out.items;
}

fn addSymbols(arena: Allocator, out: *std.ArrayList(Symbol), list: []const types.DocumentSymbol, depth: u32) !void {
    for (list) |s| {
        try out.append(arena, .{ .name = s.name, .detail = s.detail orelse "", .kind = s.kind, .range = s.range, .selection = s.selectionRange, .depth = depth });
        if (s.children) |c| try addSymbols(arena, out, c, depth + 1);
    }
}
