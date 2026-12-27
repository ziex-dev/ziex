/// An open document and everything about editing it, with no idea of how it's drawn.
/// Commands are in `commands.zig`.
const Model = @This();

const std = @import("std");
const change = @import("change.zig");
const tokens = @import("tokens.zig");
const unicode = @import("unicode.zig");
const Language = @import("Language.zig");
const Snippet = @import("Snippet.zig");
pub const Text = @import("Text.zig");
pub const Selection = @import("Selection.zig");
pub const History = @import("History.zig");
pub const Display = @import("Display.zig");
pub const Change = change.Change;
pub const Range = Selection.Range;

pub const Options = struct {
    tab_size: u8 = 4,
    insert_spaces: bool = true,
    read_only: bool = false,
    auto_close: bool = true,
    auto_indent: bool = true,
};

// One change as it was made, in the text it was made to. Changes made together are told last first,
// so the positions of those still to come stay right.
pub const Edit = struct {
    from: u32,
    to: u32,
    insert: []const u8,
    start: Text.Point,
    old_end: Text.Point,
    new_end: Text.Point,
};

pub const Listener = struct {
    ctx: *anyopaque,
    // Before the text changes, for those who need the old one.
    willEdit: ?*const fn (*anyopaque, Edit) void = null,
    // The same, once for all the changes made together.
    willChange: ?*const fn (*anyopaque, []const Change) void = null,
    // Once for each command that changed the text.
    changed: ?*const fn (*anyopaque) void = null,
    // The selection or what is shown changed.
    moved: ?*const fn (*anyopaque) void = null,
};

pub const FoldRange = struct { start: u32, end: u32 };

const Session = struct {
    stops: std.ArrayList(Snippet.Stop) = .empty,
    current: usize = 0,

    fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        self.stops.deinit(gpa);
    }
};

gpa: std.mem.Allocator,
text: Text,
eol: Text.Eol,
language: *const Language,
options: Options,
sel: Selection,
history: History,
display: Display,
// Folded lines, sorted.
folds: std.ArrayList(Display.Fold) = .empty,
// Lines that can be folded; from the syntax tree or server, else from indentation.
fold_ranges: std.ArrayList(FoldRange) = .empty,
fold_ranges_given: bool = false,
syntax: tokens.Layer = .{},
semantic: tokens.Layer = .{},
snippet: ?Session = null,
// Closing brackets put in by `insert`, which typing them again goes past.
auto_closed: std.ArrayList(u32) = .empty,
// Selections to go back to with cursor undo.
past: std.ArrayList([]const Range) = .empty,
listeners: std.ArrayList(Listener) = .empty,
// Milliseconds, set by whoever runs commands.
now: i64 = 0,
version: u32 = 0,
saved_version: u32 = 0,

pub fn init(gpa: std.mem.Allocator, src: []const u8, language: *const Language, options: Options) !Model {
    var text: Text = try .init(gpa, src);
    errdefer text.deinit();
    var self: Model = .{
        .gpa = gpa,
        .text = text,
        .eol = Text.eolOf(src),
        .language = language,
        .options = options,
        .sel = try .init(gpa, &.{.at(0)}, 0),
        .history = .{ .gpa = gpa },
        .display = .{ .gpa = gpa, .tab = options.tab_size },
    };
    errdefer self.sel.deinit(gpa);
    try self.display.rebuild(&self.text, &.{});
    return self;
}

pub fn deinit(self: *Model) void {
    const gpa = self.gpa;
    self.text.deinit();
    self.sel.deinit(gpa);
    self.history.deinit();
    self.display.deinit();
    self.folds.deinit(gpa);
    self.fold_ranges.deinit(gpa);
    self.syntax.deinit(gpa);
    self.semantic.deinit(gpa);
    if (self.snippet) |*s| s.deinit(gpa);
    self.auto_closed.deinit(gpa);
    for (self.past.items) |p| gpa.free(p);
    self.past.deinit(gpa);
    self.listeners.deinit(gpa);
}

pub fn listen(self: *Model, listener: Listener) !void {
    try self.listeners.append(self.gpa, listener);
}

pub fn ranges(self: *const Model) []const Range {
    return self.sel.ranges.items;
}

pub fn primary(self: *const Model) Range {
    return self.sel.primary();
}

pub fn selectedText(self: *const Model, r: Range) []const u8 {
    return self.text.slice(r.from(), r.to());
}

// One level of indentation.
pub fn indentUnit(self: *const Model) []const u8 {
    const spaces = "                ";
    return if (self.options.insert_spaces) spaces[0..@min(self.options.tab_size, spaces.len)] else "\t";
}

// --- Selecting --- //

pub const Select = struct {
    main: ?u32 = null,
    // Keeps the current typing step open and the way back unchanged.
    quiet: bool = false,
};

pub fn select(self: *Model, new: []const Range, o: Select) !void {
    if (self.sel.eql(new) and new.ptr != self.sel.ranges.items.ptr) {
        // Only the remembered columns can differ.
        for (self.sel.ranges.items, new) |*r, n| r.goal = n.goal;
        return;
    }
    if (!o.quiet) {
        if (self.past.items.len >= 100) self.gpa.free(self.past.orderedRemove(0));
        const copy = try self.gpa.dupe(Range, self.ranges());
        errdefer self.gpa.free(copy);
        try self.past.append(self.gpa, copy);
        self.history.seal();
    }
    try self.sel.set(self.gpa, new, o.main orelse self.sel.main);
    try self.reveal();
    self.checkSnippet();
    self.checkAutoClosed();
    for (self.listeners.items) |l| if (l.moved) |f| f(l.ctx);
}

pub fn selectOne(self: *Model, r: Range) !void {
    return self.select(&.{r}, .{ .main = 0 });
}

pub fn cursorUndo(self: *Model) !bool {
    const back = self.past.pop() orelse return false;
    defer self.gpa.free(back);
    try self.select(back, .{ .main = 0, .quiet = true });
    return true;
}

// Unfolds what the cursors are in.
fn reveal(self: *Model) !void {
    var changed = false;
    for (self.sel.ranges.items) |r| {
        while (self.foldAround(r.head)) |i| {
            _ = self.folds.orderedRemove(i);
            changed = true;
        }
    }
    if (changed) try self.display.rebuild(&self.text, self.folds.items);
}

// The fold that hides `pos`.
fn foldAround(self: *const Model, pos: u32) ?usize {
    const line = self.text.lineAt(pos);
    for (self.folds.items, 0..) |f, i| {
        if (f.from > pos) break;
        if (line > self.text.lineAt(f.from) and line <= self.text.lineAt(f.to)) return i;
    }
    return null;
}

// --- Editing --- //

pub const EditOptions = struct {
    // The selection afterwards; otherwise the current one, moved along.
    ranges: ?[]const Range = null,
    main: ?u32 = null,
    kind: History.Kind = .other,
    // Off for loading a text, which can't be undone.
    undoable: bool = true,
    // For the owner of a read-only view.
    force: bool = false,
};

// Makes `changes`, which are sorted, don't overlap and hold normalized text.
pub fn edit(self: *Model, given: []const Change, o: EditOptions) !void {
    if (self.options.read_only and !o.force) return;
    if (given.len == 0) {
        if (o.ranges) |r| try self.select(r, .{ .main = o.main });
        return;
    }
    const gpa = self.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const changes = try arena_state.allocator().dupe(Change, given);
    // Pieces of this text would move under the edit.
    const own = self.text.bytes.allocatedSlice();
    for (changes) |*c| {
        const at = @intFromPtr(c.insert.ptr);
        if (c.insert.len > 0 and at >= @intFromPtr(own.ptr) and at < @intFromPtr(own.ptr) + own.len) c.insert = try arena_state.allocator().dupe(u8, c.insert);
    }
    const inverse = try change.invert(gpa, changes, self.text.all());
    {
        errdefer change.free(gpa, inverse);
        if (o.undoable) {
            const last = inverse[inverse.len - 1];
            try self.history.record(inverse, .{
                .kind = o.kind,
                .now = self.now,
                .ranges = self.ranges(),
                .main = self.sel.main,
                .start = last.from,
                .old_end = last.from + (changes[changes.len - 1].to - changes[changes.len - 1].from),
                .end = last.to,
            });
        }
    }
    if (!o.undoable) {
        change.free(gpa, inverse);
        self.history.clear();
    }
    try self.apply(changes, o.ranges, o.main);
}

fn apply(self: *Model, changes: []const Change, new: ?[]const Range, main: ?u32) !void {
    self.version += 1;
    for (self.listeners.items) |l| if (l.willChange) |f| f(l.ctx, changes);
    var i = changes.len;
    while (i > 0) {
        i -= 1;
        const c = changes[i];
        const start = self.text.point(c.from);
        const lines: u32 = @intCast(std.mem.countScalar(u8, c.insert, '\n'));
        const tail: u32 = @intCast(if (std.mem.findScalarLast(u8, c.insert, '\n')) |at| c.insert.len - at - 1 else c.insert.len + start.col);
        const e: Edit = .{
            .from = c.from,
            .to = c.to,
            .insert = c.insert,
            .start = start,
            .old_end = self.text.point(c.to),
            .new_end = .{ .line = start.line + lines, .col = tail },
        };
        for (self.listeners.items) |l| if (l.willEdit) |f| f(l.ctx, e);
        try self.text.replace(c.from, c.to, c.insert);
    }

    self.syntax.map(changes);
    self.semantic.map(changes);
    self.mapFolds(changes);
    for (self.auto_closed.items) |*p| p.* = change.mapPos(changes, p.*, .after);
    if (self.snippet) |*s| {
        const current = s.stops.items[s.current].number;
        for (s.stops.items) |*stop| {
            // The current stop grows with what is typed in it; the others move out of the way.
            const inside = stop.number == current;
            stop.from = change.mapPos(changes, stop.from, if (inside) .before else .after);
            stop.to = change.mapPos(changes, stop.to, .after);
        }
    }
    for (self.past.items) |p| self.gpa.free(p);
    self.past.clearRetainingCapacity();

    if (new) |r| {
        try self.sel.set(self.gpa, r, main orelse self.sel.main);
    } else {
        for (self.sel.ranges.items) |*r| r.* = .{ .anchor = change.mapPos(changes, r.anchor, .after), .head = change.mapPos(changes, r.head, .after) };
        try self.sel.set(self.gpa, self.sel.ranges.items, self.sel.main);
    }
    if (!self.fold_ranges_given) self.fold_ranges.clearRetainingCapacity();
    try self.display.rebuild(&self.text, self.folds.items);
    try self.reveal();
    self.checkSnippet();
    self.checkAutoClosed();
    for (self.listeners.items) |l| if (l.changed) |f| f(l.ctx);
}

fn mapFolds(self: *Model, changes: []const Change) void {
    // Lines moved by the edits, for ranges the parser hasn't redone yet.
    var n: usize = 0;
    for (self.folds.items) |f| {
        const from = change.mapPos(changes, f.from, .before);
        const to = change.mapPos(changes, f.to, .after);
        if (self.text.lineAt(from) >= self.text.lineAt(to)) continue;
        self.folds.items[n] = .{ .from = from, .to = to };
        n += 1;
    }
    self.folds.shrinkRetainingCapacity(n);
}

// A piece of text to put in place of another, and the selection it leaves inside what it put.
pub const Splice = struct {
    from: u32,
    to: u32,
    insert: []const u8 = "",
    // Offsets into `insert`; its end if not given.
    anchor: ?u32 = null,
    head: ?u32 = null,
};

// One splice for each range, in their order.
pub fn splice(self: *Model, splices: []Splice, kind: History.Kind) !void {
    if (self.options.read_only) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var changes: std.ArrayList(Change) = .empty;
    const new = try arena.alloc(Range, splices.len);
    var delta: u32 = 0;
    var end: u32 = 0;
    for (splices, new) |*s, *r| {
        // Deletions of nearby cursors can meet.
        s.from = @max(s.from, end);
        s.to = @max(s.to, s.from);
        end = s.to;
        const added: u32 = @intCast(s.insert.len);
        const at = s.from +% delta;
        r.* = .{ .anchor = at + (s.anchor orelse s.head orelse added), .head = at + (s.head orelse added) };
        if (s.from == s.to and added == 0) continue;
        try changes.append(arena, .{ .from = s.from, .to = s.to, .insert = s.insert });
        delta = delta +% added -% (s.to - s.from);
    }
    try self.edit(changes.items, .{ .ranges = new, .kind = kind });
}

// Replaces the whole text with the fewest changed lines, so the cursor, folds and highlighting stay.
pub fn setText(self: *Model, src: []const u8, o: EditOptions) !void {
    const new = try Text.normalize(self.gpa, src);
    defer self.gpa.free(new);
    const old = self.text.all();
    if (std.mem.eql(u8, old, new)) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const changes = try @import("diff.zig").lines(arena_state.allocator(), old, new);
    try self.edit(changes, o);
}

pub fn undo(self: *Model) !bool {
    return self.travel(&self.history.done, &self.history.undone);
}

pub fn redo(self: *Model) !bool {
    return self.travel(&self.history.undone, &self.history.done);
}

fn travel(self: *Model, from: *std.ArrayList(History.Event), to: *std.ArrayList(History.Event)) !bool {
    if (self.options.read_only) return false;
    const gpa = self.gpa;
    var event = from.pop() orelse return false;
    defer event.deinit(gpa);
    var back: History.Event = .{ .ranges = try gpa.dupe(Range, self.ranges()), .main = self.sel.main };
    errdefer back.deinit(gpa);
    self.dropSnippet();
    var i = event.steps.items.len;
    while (i > 0) {
        i -= 1;
        const step = event.steps.items[i];
        const inverse = try change.invert(gpa, step, self.text.all());
        back.steps.append(gpa, inverse) catch |err| {
            change.free(gpa, inverse);
            return err;
        };
        try self.apply(step, if (i == 0) event.ranges else null, event.main);
    }
    try to.append(gpa, back);
    self.history.seal();
    return true;
}

// --- Snippets --- //

// Puts a snippet in place of each `[from, to)`, relative to every cursor when there are several.
pub fn insertSnippet(self: *Model, from: u32, to: u32, src: []const u8) !void {
    if (self.options.read_only) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const selected = try arena.dupe(u8, self.selectedText(self.primary()));
    const Vars = struct {
        selected: []const u8,
        line: []const u8,

        fn get(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
            const v: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, name, "TM_SELECTED_TEXT")) return if (v.selected.len > 0) v.selected else null;
            if (std.mem.eql(u8, name, "TM_CURRENT_LINE")) return v.line;
            return null;
        }
    };
    const at_line = self.text.lineAt(from);
    const vars: Vars = .{ .selected = selected, .line = try arena.dupe(u8, self.text.lineSlice(at_line)) };
    const indent = self.text.indentOf(at_line);
    // Its lines are indented like the one it starts on, in this file's style.
    const normal = try Text.normalize(arena, src);
    var body: std.ArrayList(u8) = .empty;
    for (normal) |c| switch (c) {
        '\n' => {
            try body.append(arena, '\n');
            try body.appendSlice(arena, indent);
        },
        '\t' => try body.appendSlice(arena, self.indentUnit()),
        else => try body.append(arena, c),
    };
    const s = try Snippet.parse(arena, body.items, .{ .ctx = &vars, .get = Vars.get });

    const head = self.primary().head;
    if (self.ranges().len > 1) {
        // Several cursors each get the text; stops would only follow one.
        const splices = try arena.alloc(Splice, self.ranges().len);
        for (self.ranges(), splices) |r, *out| {
            const f = r.head -| (head -| from);
            out.* = .{ .from = self.text.boundary(f), .to = @min(self.text.len(), r.head + (to -| head)), .insert = s.text, .head = s.stops[0].to, .anchor = s.stops[0].from };
        }
        self.history.seal();
        return self.splice(splices, .other);
    }
    self.dropSnippet();
    self.history.seal();
    try self.edit(&.{.{ .from = from, .to = to, .insert = s.text }}, .{ .ranges = &.{.at(from + @as(u32, @intCast(s.text.len)))}, .main = 0 });
    var session: Session = .{};
    errdefer session.deinit(self.gpa);
    for (s.stops) |stop| try session.stops.append(self.gpa, .{ .number = stop.number, .from = from + stop.from, .to = from + stop.to });
    self.snippet = session;
    try self.selectStop(0);
}

fn selectStop(self: *Model, index: usize) !void {
    const s = &self.snippet.?;
    const number = s.stops.items[index].number;
    s.current = index;
    var buf: std.ArrayList(Range) = .empty;
    defer buf.deinit(self.gpa);
    for (s.stops.items) |stop| if (stop.number == number) try buf.append(self.gpa, .{ .anchor = stop.from, .head = stop.to });
    const done = number == 0;
    // Marked done first, or selecting would check a stop that is about to go.
    if (done) self.dropSnippet();
    try self.select(buf.items, .{ .main = 0, .quiet = true });
}

pub fn nextStop(self: *Model, forward: bool) !bool {
    const s = &(self.snippet orelse return false);
    const items = s.stops.items;
    const number = items[s.current].number;
    if (forward) {
        for (items[s.current..], s.current..) |stop, i| if (stop.number != number) {
            try self.selectStop(i);
            return true;
        };
        self.dropSnippet();
        return false;
    }
    var i = s.current;
    while (i > 0) {
        i -= 1;
        if (items[i].number == number) continue;
        while (i > 0 and items[i - 1].number == items[i].number) i -= 1;
        try self.selectStop(i);
        return true;
    }
    return true;
}

pub fn dropSnippet(self: *Model) void {
    if (self.snippet) |*s| s.deinit(self.gpa);
    self.snippet = null;
}

// Leaving the current stop ends the snippet.
fn checkSnippet(self: *Model) void {
    const s = &(self.snippet orelse return);
    const number = s.stops.items[s.current].number;
    for (self.sel.ranges.items) |r| {
        for (s.stops.items) |stop| {
            if (stop.number == number and r.from() >= stop.from and r.to() <= stop.to) break;
        } else return self.dropSnippet();
    }
}

// Closing brackets are only gone past while the cursor stays on their line, before them.
fn checkAutoClosed(self: *Model) void {
    var n: usize = 0;
    for (self.auto_closed.items) |p| {
        if (p >= self.text.len()) continue;
        const start = self.text.lineStart(self.text.lineAt(p));
        for (self.sel.ranges.items) |r| {
            if (r.head >= start and r.head <= p) break;
        } else continue;
        self.auto_closed.items[n] = p;
        n += 1;
    }
    self.auto_closed.shrinkRetainingCapacity(n);
}

// --- Folding --- //

// What the syntax tree or the language server says can be folded.
pub fn setFoldRanges(self: *Model, given: []const FoldRange) !void {
    self.fold_ranges_given = true;
    self.fold_ranges.clearRetainingCapacity();
    for (given) |f| if (f.end > f.start and f.end < self.text.lineCount()) try self.fold_ranges.append(self.gpa, f);
    std.sort.pdq(FoldRange, self.fold_ranges.items, {}, struct {
        fn less(_: void, a: FoldRange, b: FoldRange) bool {
            return if (a.start == b.start) a.end > b.end else a.start < b.start;
        }
    }.less);
}

pub fn foldRanges(self: *Model) ![]const FoldRange {
    if (!self.fold_ranges_given and self.fold_ranges.items.len == 0) try self.indentRanges();
    return self.fold_ranges.items;
}

// Every line followed by deeper ones folds them.
fn indentRanges(self: *Model) !void {
    var open: std.ArrayList(struct { line: u32, indent: u32 }) = .empty;
    defer open.deinit(self.gpa);
    var last: u32 = 0;
    for (0..self.text.lineCount()) |i| {
        const line: u32 = @intCast(i);
        if (self.text.isBlank(line)) continue;
        const indent = self.display.columns(self.text.indentOf(line));
        while (open.items.len > 0 and open.items[open.items.len - 1].indent >= indent) {
            const o = open.pop().?;
            if (last > o.line) try self.fold_ranges.append(self.gpa, .{ .start = o.line, .end = last });
        }
        try open.append(self.gpa, .{ .line = line, .indent = indent });
        last = line;
    }
    while (open.pop()) |o| if (last > o.line) try self.fold_ranges.append(self.gpa, .{ .start = o.line, .end = last });
    std.sort.pdq(FoldRange, self.fold_ranges.items, {}, struct {
        fn less(_: void, a: FoldRange, b: FoldRange) bool {
            return a.start < b.start;
        }
    }.less);
}

pub fn foldStartingAt(self: *Model, line: u32) !?FoldRange {
    for (try self.foldRanges()) |f| {
        if (f.start == line) return f;
        if (f.start > line) break;
    }
    return null;
}

pub fn isFolded(self: *const Model, line: u32) bool {
    for (self.folds.items) |f| if (self.text.lineAt(f.from) == line) return true;
    return false;
}

pub fn setFolded(self: *Model, wanted: []const FoldRange, folded: bool) !void {
    for (wanted) |w| {
        const fold: Display.Fold = .{ .from = self.text.lineEnd(w.start), .to = self.text.lineEnd(w.end) };
        var i: usize = 0;
        while (i < self.folds.items.len and self.folds.items[i].from < fold.from) i += 1;
        const there = i < self.folds.items.len and self.folds.items[i].from == fold.from;
        if (folded and !there) try self.folds.insert(self.gpa, i, fold);
        if (!folded and there) _ = self.folds.orderedRemove(i);
    }
    try self.display.rebuild(&self.text, self.folds.items);
    if (folded) {
        // Cursors that would be hidden go to the end of the line that is left.
        for (self.sel.ranges.items) |*r| {
            const i = self.foldAround(r.head) orelse continue;
            r.* = .at(self.folds.items[i].from);
        }
        try self.sel.set(self.gpa, self.sel.ranges.items, self.sel.main);
    }
    for (self.listeners.items) |l| if (l.moved) |f| f(l.ctx);
}

pub fn setWrap(self: *Model, columns: ?u32) !void {
    if (std.meta.eql(self.display.wrap, columns)) return;
    self.display.wrap = columns;
    try self.display.rebuild(&self.text, self.folds.items);
}

// --- Words and brackets --- //

pub fn classAt(self: *const Model, pos: u32) unicode.Class {
    return self.classOf(unicode.decode(self.text.all(), pos).cp);
}

pub fn classOf(self: *const Model, cp: u21) unicode.Class {
    return if (self.language.isWordChar(cp)) .word else unicode.class(cp);
}

// The word at or just before `pos`.
pub fn wordAt(self: *const Model, pos: u32) ?Range {
    const text = self.text.all();
    const line = self.text.lineAt(pos);
    const start = self.text.lineStart(line);
    const end = self.text.lineEnd(line);
    var from = pos;
    var to = pos;
    while (to < end and self.classAt(to) == .word) to += unicode.decode(text, to).len;
    while (from > start) {
        const d = unicode.decodeBefore(text, from);
        if (self.classOf(d.cp) != .word) break;
        from -= d.len;
    }
    return if (from < to) .{ .anchor = from, .head = to } else null;
}

pub fn inStringOrComment(self: *const Model, pos: u32) bool {
    const t = self.syntax.at(pos) orelse return false;
    return t.kind == .string or t.kind == .comment or t.kind == .string_prefix or t.kind == .escape;
}

pub const Brackets = struct { open: u32, open_len: u32, close: u32, close_len: u32 };

const scan_limit = 200_000;

// The pair whose opening or closing bracket touches `pos`.
pub fn bracketsAt(self: *const Model, pos: u32) ?Brackets {
    const text = self.text.all();
    // The one before the cursor first, as the one just typed.
    for ([_]bool{ true, false }) |before| {
        for (self.language.brackets) |b| {
            for ([_]bool{ true, false }) |opening| {
                const s = if (opening) b.open else b.close;
                const n: u32 = @intCast(s.len);
                const at = if (before) (if (pos >= n) pos - n else continue) else pos;
                if (!std.mem.startsWith(u8, text[@min(at, text.len)..], s)) continue;
                if (self.inStringOrComment(at)) continue;
                const other = (if (opening) self.scan(at + n, b.open, b.close, true) else self.scan(at, b.open, b.close, false)) orelse continue;
                return .{
                    .open = if (opening) at else other,
                    .open_len = @intCast(b.open.len),
                    .close = if (opening) other else at,
                    .close_len = @intCast(b.close.len),
                };
            }
        }
    }
    return null;
}

// The bracket that closes (or opens) the level `from` is in.
fn scan(self: *const Model, from: u32, open: []const u8, close: []const u8, forward: bool) ?u32 {
    const text = self.text.all();
    var depth: u32 = 0;
    var i = from;
    var steps: u32 = 0;
    while (steps < scan_limit) : (steps += 1) {
        if (forward) {
            if (i >= text.len) return null;
        } else {
            if (i == 0) return null;
            i -= 1;
        }
        const is_open = std.mem.startsWith(u8, text[i..], open);
        const is_close = !is_open and std.mem.startsWith(u8, text[i..], close);
        if ((is_open or is_close) and !self.inStringOrComment(i)) {
            if (is_open == forward) depth += 1 else if (depth == 0) return i else depth -= 1;
        }
        if (forward) i += 1;
    }
    return null;
}

// The bracket `pos` would be closing.
pub fn openBefore(self: *const Model, pos: u32, pair: Language.Pair) ?u32 {
    return self.scan(pos, pair.open, pair.close, false);
}

// The nearest pair around `[from, to)`.
pub fn bracketsAround(self: *const Model, from: u32, to: u32) ?Brackets {
    var best: ?Brackets = null;
    for (self.language.brackets) |b| {
        const open = self.scan(from, b.open, b.close, false) orelse continue;
        const n: u32 = @intCast(b.open.len);
        const close = self.scan(open + n, b.open, b.close, true) orelse continue;
        if (close < to) continue;
        if (best == null or open > best.?.open) best = .{ .open = open, .open_len = n, .close = close, .close_len = @intCast(b.close.len) };
    }
    return best;
}
