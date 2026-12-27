/// An open file: its text and what is known of it. Shown by one view at a time, or none.
const Buffer = @This();

const std = @import("std");
const core = @import("core");
const features = @import("features.zig");
const dom = @import("dom.zig");
const rows = @import("rows.zig");
const View = @import("View.zig");
const Change = core.Model.Change;
const gpa = dom.gpa;

// Unlike its address, never used again.
id: u32,
uri: []const u8,
model: core.Model,
view: ?*View = null,
provider: ?features.Provider = null,
// Told of every change before it's made, like a language server's client.
follower: ?Follower = null,
// Told once the text changed, whoever did it.
watcher: ?Watcher = null,
problems: std.ArrayList(features.Problem) = .empty,
problem_texts: std.heap.ArenaAllocator,
// The app's own, sorted; their classes are literals.
marks: std.ArrayList(rows.Mark) = .empty,
scroll_top: f64 = 0,
scroll_left: f64 = 0,

// Edits the highlighter hasn't been told of.
unsent: std.ArrayList([]Change) = .empty,
// Whether the highlighter has the text.
known: bool = false,
// Highlighted as it is, but for `unsent`.
highlighted: ?features.Span = null,
// To tell when it's closed.
highlighter: ?View.Highlighter = null,

pub const Watcher = struct {
    ctx: ?*anyopaque = null,
    changed: *const fn (?*anyopaque, *Buffer) void,
};

pub const Follower = struct {
    ctx: *anyopaque,
    changing: *const fn (*anyopaque, *Buffer, []const Change) void,
};

var last_id: u32 = 0;

pub fn create(uri: []const u8, text: []const u8, language: *const core.Language, options: core.Model.Options) !*Buffer {
    const self = try gpa.create(Buffer);
    errdefer gpa.destroy(self);
    last_id += 1;
    const own_uri = try gpa.dupe(u8, uri);
    errdefer gpa.free(own_uri);
    self.* = .{ .id = last_id, .uri = own_uri, .model = try .init(gpa, text, language, options), .problem_texts = .init(gpa) };
    errdefer self.model.deinit();
    try self.model.listen(.{ .ctx = self, .willChange = willChange, .changed = changed, .moved = moved });
    return self;
}

pub fn destroy(self: *Buffer) void {
    if (self.view) |v| v.show(null);
    if (self.highlighter) |h| h.forget(self.id);
    self.model.deinit();
    self.problems.deinit(gpa);
    self.problem_texts.deinit();
    self.marks.deinit(gpa);
    self.forget();
    self.unsent.deinit(gpa);
    gpa.free(self.uri);
    gpa.destroy(self);
}

fn forget(self: *Buffer) void {
    for (self.unsent.items) |batch| core.change.free(gpa, batch);
    self.unsent.clearRetainingCapacity();
}

// What the highlighter has is another text, or none.
pub fn unknown(self: *Buffer) void {
    self.known = false;
    self.highlighted = null;
    self.forget();
}

fn willChange(ctx: *anyopaque, changes: []const Change) void {
    const self: *Buffer = @ptrCast(@alignCast(ctx));
    if (self.follower) |f| f.changing(f.ctx, self, changes);
    if (self.known) self.remember(changes) catch self.unknown();
    if (self.view) |v| v.find.changing(changes);
    var n: usize = 0;
    for (self.problems.items) |p| {
        var moved_p = p;
        moved_p.from = core.change.mapPos(changes, p.from, .after);
        moved_p.to = @max(moved_p.from, core.change.mapPos(changes, p.to, .before));
        // Gone with the text it was about.
        if (moved_p.from == moved_p.to and p.from != p.to) continue;
        self.problems.items[n] = moved_p;
        n += 1;
    }
    self.problems.shrinkRetainingCapacity(n);
    for (self.marks.items) |*mark| {
        mark.from = core.change.mapPos(changes, mark.from, .after);
        mark.to = @max(mark.from, core.change.mapPos(changes, mark.to, .before));
    }
}

fn remember(self: *Buffer, changes: []const Change) !void {
    try self.unsent.ensureUnusedCapacity(gpa, 1);
    const copy = try gpa.dupe(Change, changes);
    for (copy) |*c| c.insert = "";
    errdefer core.change.free(gpa, copy);
    for (copy, changes) |*c, from| c.insert = try gpa.dupe(u8, from.insert);
    self.unsent.appendAssumeCapacity(copy);
}

fn changed(ctx: *anyopaque) void {
    const self: *Buffer = @ptrCast(@alignCast(ctx));
    if (self.watcher) |w| w.changed(w.ctx, self);
    if (self.view) |v| v.textChanged();
}

fn moved(ctx: *anyopaque) void {
    const self: *Buffer = @ptrCast(@alignCast(ctx));
    if (self.view) |v| v.selectionChanged();
}

// `list` is copied, and sorted by place.
pub fn setProblems(self: *Buffer, list: []const features.Problem) !void {
    self.problems.clearRetainingCapacity();
    _ = self.problem_texts.reset(.retain_capacity);
    const a = self.problem_texts.allocator();
    for (list) |p| {
        var copy = p;
        copy.message = try a.dupe(u8, p.message);
        copy.source = try a.dupe(u8, p.source);
        try self.problems.append(gpa, copy);
    }
    std.mem.sort(features.Problem, self.problems.items, {}, struct {
        fn less(_: void, x: features.Problem, y: features.Problem) bool {
            return if (x.from == y.from) @backingInt(x.severity) < @backingInt(y.severity) else x.from < y.from;
        }
    }.less);
    if (self.view) |v| v.redraw();
}

pub fn setMarks(self: *Buffer, list: []const rows.Mark) !void {
    self.marks.clearRetainingCapacity();
    try self.marks.appendSlice(gpa, list);
    if (self.view) |v| v.redraw();
}

pub fn setSemantic(self: *Buffer, tokens: []const core.tokens.Token) !void {
    try self.model.semantic.set(gpa, tokens);
    if (self.view) |v| v.redraw();
}

// A place's line and character, as the text is now.
pub fn posOf(self: *const Buffer, place: features.Place) u32 {
    const text = &self.model.text;
    if (place.line >= text.lineCount()) return text.len();
    const line = text.lineSlice(place.line);
    const col: usize = switch (place.unit) {
        .utf8 => @min(place.character, line.len),
        .utf16 => core.unicode.fromUtf16(line, place.character),
        .utf32 => blk: {
            var at: usize = 0;
            for (0..place.character) |_| {
                if (at >= line.len) break;
                at += core.unicode.decode(line, at).len;
            }
            break :blk at;
        },
    };
    return text.boundary(text.lineStart(place.line) + @as(u32, @intCast(col)));
}
