/// A text and its syntax trees, kept up with edits: its own language's, and one for each piece
/// written in another, like the CSS of a `<style>`.
const Document = @This();

const std = @import("std");
const ts = @import("tree_sitter");
const core = @import("core");
const Grammar = @import("Grammar.zig");
const Text = core.Text;
const Token = core.tokens.Token;
const Change = core.change.Change;
const FoldRange = core.Model.FoldRange;

gpa: std.mem.Allocator,
grammars: *Grammars,
text: Text,
root: Layer,
inner: std.ArrayList(Layer) = .empty,
stale: bool = true,

// Grammars are loaded once, when first needed, for all documents.
pub const Grammars = struct {
    gpa: std.mem.Allocator,
    parser: *ts.Parser,
    loaded: std.EnumArray(Grammar.Name, ?Grammar) = .initFill(null),

    pub fn init(gpa: std.mem.Allocator) Grammars {
        return .{ .gpa = gpa, .parser = .create() };
    }

    pub fn deinit(self: *Grammars) void {
        for (&self.loaded.values) |*g| if (g.*) |*loaded| loaded.deinit();
        self.parser.destroy();
    }

    pub fn get(self: *Grammars, name: Grammar.Name) !*const Grammar {
        const slot = self.loaded.getPtr(name);
        if (slot.* == null) slot.* = try .init(self.gpa, name);
        return &slot.*.?;
    }
};

const Layer = struct {
    name: Grammar.Name,
    // What it covers; for the root, everything.
    from: u32 = 0,
    to: u32 = 0,
    tree: ?*ts.Tree = null,
    stale: bool = true,

    fn deinit(self: *Layer) void {
        if (self.tree) |t| t.destroy();
        self.tree = null;
    }
};

pub fn init(gpa: std.mem.Allocator, grammars: *Grammars, name: Grammar.Name, src: []const u8) !Document {
    return .{ .gpa = gpa, .grammars = grammars, .text = try .init(gpa, src), .root = .{ .name = name } };
}

pub fn deinit(self: *Document) void {
    self.root.deinit();
    for (self.inner.items) |*l| l.deinit();
    self.inner.deinit(self.gpa);
    self.text.deinit();
}

// Makes `changes`, which are sorted, don't overlap and hold normalized text.
pub fn edit(self: *Document, changes: []const Change) !void {
    var i = changes.len;
    while (i > 0) {
        i -= 1;
        const c = changes[i];
        const start = point(&self.text, c.from);
        const old_end = point(&self.text, c.to);
        try self.text.replace(c.from, c.to, c.insert);
        const end: u32 = c.from + @as(u32, @intCast(c.insert.len));
        const e: ts.InputEdit = .{
            .start_byte = c.from,
            .old_end_byte = c.to,
            .new_end_byte = end,
            .start_point = start,
            .old_end_point = old_end,
            .new_end_point = point(&self.text, end),
        };
        if (self.root.tree) |t| t.edit(e);
        for (self.inner.items) |*l| {
            if (l.tree) |t| t.edit(e);
            if (c.from <= l.to and c.to >= l.from) l.stale = true;
            l.from = core.change.mapPos(&.{c}, l.from, .before);
            l.to = core.change.mapPos(&.{c}, l.to, .after);
        }
        self.stale = true;
    }
}

pub fn parse(self: *Document) !void {
    if (!self.stale) return;
    const parser = self.grammars.parser;
    const grammar = try self.grammars.get(self.root.name);
    try parser.setLanguage(grammar.language);
    try parser.setIncludedRanges(null);
    const tree = parser.parseString(self.text.all(), self.root.tree) orelse return error.ParseFailed;
    self.root.deinit();
    self.root.tree = tree;
    if (grammar.injections) |*q| try self.parseInner(q, tree);
    self.stale = false;
}

fn parseInner(self: *Document, query: *const Grammar.Query, tree: *ts.Tree) !void {
    const gpa = self.gpa;
    var found: std.ArrayList(Layer) = .empty;
    errdefer {
        for (found.items) |*l| l.deinit();
        found.deinit(gpa);
    }
    var nodes: std.ArrayList(ts.Node) = .empty;
    defer nodes.deinit(gpa);

    const cursor: *ts.QueryCursor = .create();
    defer cursor.destroy();
    cursor.exec(query.raw, tree.rootNode());
    while (cursor.nextMatch()) |m| {
        const name = query.patterns[m.pattern_index].language orelse continue;
        if (!try query.accepts(gpa, m, self.text.all())) continue;
        for (m.captures) |c| {
            if (c.index != query.content or c.node.endByte() <= c.node.startByte()) continue;
            const layer: Layer = .{ .name = name, .from = c.node.startByte(), .to = c.node.endByte() };
            // Two patterns for the same piece: the later one is the more specific.
            for (found.items) |*l| {
                if (l.from != layer.from) continue;
                l.* = layer;
                break;
            } else {
                try found.append(gpa, layer);
                try nodes.append(gpa, c.node);
            }
        }
    }
    for (found.items, nodes.items) |*l, node| {
        const old: ?*Layer = for (self.inner.items) |*o| {
            if (o.name == l.name and o.from == l.from and o.tree != null) break o;
        } else null;
        if (old) |o| if (!o.stale and o.to == l.to) {
            l.tree = o.tree;
            l.stale = false;
            o.tree = null;
            continue;
        };
        l.tree = try self.parsePiece(l.name, node, if (old) |o| o.tree else null);
        l.stale = false;
    }
    for (self.inner.items) |*l| l.deinit();
    self.inner.deinit(gpa);
    self.inner = found;
}

fn parsePiece(self: *Document, name: Grammar.Name, node: ts.Node, old: ?*const ts.Tree) !*ts.Tree {
    var ranges: std.ArrayList(ts.Range) = .empty;
    defer ranges.deinit(self.gpa);
    if (std.mem.eql(u8, node.kind(), "multiline_string")) {
        // Without the `\\` its lines start with.
        for (node.startPoint().row..node.endPoint().row + 1) |row| {
            const line: u32 = @intCast(row);
            const from = self.text.lineStart(line) + (prefixOf(&self.text, line) orelse continue) + 2;
            const to = @min(self.text.lineEnd(line) + 1, self.text.len());
            if (from < to) try ranges.append(self.gpa, self.range(from, to));
        }
    }
    if (ranges.items.len == 0) try ranges.append(self.gpa, node.range());
    const parser = self.grammars.parser;
    try parser.setLanguage((try self.grammars.get(name)).language);
    try parser.setIncludedRanges(ranges.items);
    defer parser.setIncludedRanges(null) catch {};
    return parser.parseString(self.text.all(), old) orelse error.ParseFailed;
}

fn prefixOf(text: *const Text, line: u32) ?u32 {
    const at: u32 = @intCast(text.indentOf(line).len);
    return if (std.mem.startsWith(u8, text.lineSlice(line)[at..], "\\\\")) at else null;
}

fn range(self: *const Document, from: u32, to: u32) ts.Range {
    return .{ .start_byte = from, .end_byte = to, .start_point = point(&self.text, from), .end_point = point(&self.text, to) };
}

fn point(text: *const Text, pos: u32) ts.Point {
    const p = text.point(pos);
    return .{ .row = p.line, .column = p.col };
}

// --- Highlighting --- //

const Cell = struct { kind: core.tokens.Kind = .none, modifiers: core.tokens.Modifiers = .{} };

const Capture = struct {
    from: u32,
    to: u32,
    pattern: u32,
    style: Grammar.Style,

    // Nodes before those inside them, then by which pattern wins.
    fn less(_: void, a: Capture, b: Capture) bool {
        if (a.from != b.from) return a.from < b.from;
        if (a.to != b.to) return a.to > b.to;
        return a.pattern < b.pattern;
    }
};

// Tokens that touch `[from, to)`, cut to it.
pub fn tokens(self: *Document, arena: std.mem.Allocator, from: u32, to: u32) ![]Token {
    try self.parse();
    const end = @min(to, self.text.len());
    if (from >= end) return &.{};
    const cells = try arena.alloc(Cell, end - from);
    @memset(cells, .{});
    try self.paint(arena, &self.root, from, cells);
    for (self.inner.items) |*l| {
        const a = @max(l.from, from);
        const b = @min(l.to, end);
        if (a >= b) continue;
        try self.paint(arena, l, a, cells[a - from .. b - from]);
    }

    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < cells.len) {
        const c = cells[i];
        const start = i;
        while (i < cells.len and std.meta.eql(cells[i], c)) i += 1;
        if (c.kind != .none) try out.append(arena, .{ .from = from + @as(u32, @intCast(start)), .to = from + @as(u32, @intCast(i)), .kind = c.kind, .modifiers = c.modifiers });
    }
    return out.items;
}

fn paint(self: *Document, arena: std.mem.Allocator, layer: *const Layer, from: u32, cells: []Cell) !void {
    const to = from + @as(u32, @intCast(cells.len));
    const query = &(try self.grammars.get(layer.name)).highlights;
    const cursor: *ts.QueryCursor = .create();
    defer cursor.destroy();
    try cursor.setByteRange(from, to);
    cursor.exec(query.raw, layer.tree.?.rootNode());

    var found: std.ArrayList(Capture) = .empty;
    while (cursor.nextMatch()) |m| {
        if (!try query.accepts(arena, m, self.text.all())) continue;
        for (m.captures) |c| {
            const style = query.styles[c.index];
            if (style == .ignore) continue;
            const a = c.node.startByte();
            const b = c.node.endByte();
            if (a < to and b > from and a < b) try found.append(arena, .{ .from = a, .to = b, .pattern = m.pattern_index, .style = style });
        }
    }
    std.mem.sort(Capture, found.items, {}, Capture.less);
    for (found.items) |c| switch (c.style) {
        .paint => |p| @memset(cells[@max(c.from, from) - from .. @min(c.to, to) - from], .{ .kind = p.kind, .modifiers = p.modifiers }),
        .line_prefix => for (self.text.lineAt(c.from)..self.text.lineAt(c.to) + 1) |row| {
            const line: u32 = @intCast(row);
            const at = self.text.lineStart(line) + (prefixOf(&self.text, line) orelse continue);
            if (at < c.from or at + 2 > c.to) continue;
            for (at..at + 2) |pos| if (pos >= from and pos < to) {
                cells[pos - from] = .{ .kind = .string_prefix };
            };
        },
        .ignore => {},
    };
}

// --- Folding --- //

// From each line that opens a bracket or element to the one before its end, and runs of comments.
pub fn folds(self: *Document, arena: std.mem.Allocator) ![]FoldRange {
    try self.parse();
    var out: std.ArrayList(FoldRange) = .empty;
    try self.foldsIn(arena, self.root.tree.?, &out);
    for (self.inner.items) |*l| try self.foldsIn(arena, l.tree.?, &out);
    std.mem.sort(FoldRange, out.items, {}, struct {
        fn less(_: void, a: FoldRange, b: FoldRange) bool {
            return if (a.start == b.start) a.end > b.end else a.start < b.start;
        }
    }.less);
    // The outermost of those that start on a line.
    var n: usize = 0;
    for (out.items) |f| {
        if (n > 0 and out.items[n - 1].start == f.start) continue;
        out.items[n] = f;
        n += 1;
    }
    return out.items[0..n];
}

fn foldsIn(self: *const Document, arena: std.mem.Allocator, tree: *const ts.Tree, out: *std.ArrayList(FoldRange)) !void {
    const Open = struct { closer: u8, line: u32 };
    var open: std.ArrayList(Open) = .empty;
    var comments: ?FoldRange = null;
    var cursor = tree.walk();
    defer cursor.destroy();
    walk: while (true) {
        const node = cursor.node();
        const kind = node.kind();
        const start = node.startPoint().row;
        const end = node.endPoint();
        // A node that ends with its line's `\n` ends on the next line, before its first column.
        const last = if (end.column == 0 and end.row > start) end.row - 1 else end.row;
        var inside = true;
        if (node.isNamed()) {
            if (std.mem.eql(u8, kind, "comment") or std.mem.eql(u8, kind, "marginalia")) {
                const alone = self.text.indentOf(start).len == node.startPoint().column;
                if (!alone) {} else if (comments) |*c| {
                    if (start == c.end + 1) c.end = last else {
                        try add(arena, out, c.*);
                        comments = .{ .start = start, .end = last };
                    }
                } else comments = .{ .start = start, .end = last };
                inside = false;
            } else if (std.mem.eql(u8, kind, "multiline_string")) {
                try add(arena, out, .{ .start = start, .end = last });
                inside = false;
            } else if (node.childCount() >= 2) {
                const closing = node.child(node.childCount() - 1).?;
                if (std.mem.endsWith(u8, closing.kind(), "end_tag") and end.row > 0)
                    try add(arena, out, .{ .start = start, .end = closing.startPoint().row -| 1 });
            }
        } else if (kind.len > 0 and !node.isMissing()) switch (kind[kind.len - 1]) {
            '{', '(', '[' => |c| try open.append(arena, .{ .closer = if (c == '(') ')' else c + 2, .line = start }),
            '}', ')', ']' => |c| {
                // Past those left open by an error.
                var i = open.items.len;
                while (i > 0) {
                    i -= 1;
                    if (open.items[i].closer != c) continue;
                    try add(arena, out, .{ .start = open.items[i].line, .end = start -| 1 });
                    open.shrinkRetainingCapacity(i);
                    break;
                }
            },
            else => {},
        };
        if (inside and cursor.gotoFirstChild()) continue;
        while (!cursor.gotoNextSibling()) if (!cursor.gotoParent()) break :walk;
    }
    if (comments) |c| try add(arena, out, c);
}

fn add(arena: std.mem.Allocator, out: *std.ArrayList(FoldRange), f: FoldRange) !void {
    if (f.end > f.start) try out.append(arena, f);
}
