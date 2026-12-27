/// The list of suggestions at the cursor. Asked for once a word, then narrowed down here.
const Completion = @This();

const std = @import("std");
const core = @import("core");
const dom = @import("dom.zig");
const html = @import("html.zig");
const markdown = @import("markdown.zig");
const popup = @import("popup.zig");
const features = @import("features.zig");
const View = @import("View.zig");
const Element = dom.Element;
const Item = features.Item;
const Change = core.Model.Change;
const gpa = dom.gpa;

const Match = struct { index: u32, score: i32, positions: []const u16 };

view: *View,
arena: std.heap.ArenaAllocator,
items: []Item = &.{},
// All of what there is wasn't sent, so more letters ask again.
incomplete: bool = false,
matches: std.ArrayList(Match) = .empty,
filtering: std.heap.ArenaAllocator = .init(gpa),
selected: usize = 0,
// The question whose answer is awaited or shown, and where it was asked.
ticket: ?features.Ticket = null,
waiting: bool = false,
asked_at: u32 = 0,
word_from: u32 = 0,
explicit: bool = false,
panel: ?Element = null,
list: ?Element = null,
about: ?Element = null,
listeners: dom.Listeners = .{},
resolve_timer: dom.Timer(Completion, resolve) = .{},

const max_shown = 200;

pub fn deinit(self: *Completion) void {
    self.hide();
    self.resolve_timer.stop();
    self.matches.deinit(gpa);
    self.filtering.deinit();
    self.arena.deinit();
}

pub fn active(self: *const Completion) bool {
    return self.panel != null;
}

fn hide(self: *Completion) void {
    self.resolve_timer.stop();
    self.listeners.deinit();
    self.listeners = .{};
    for ([_]?Element{ self.list, self.about }) |e| if (e) |el| el.deinit();
    if (self.panel) |p| {
        p.remove();
        p.deinit();
        self.view.content.dropAttr("aria-activedescendant");
    }
    self.panel = null;
    self.list = null;
    self.about = null;
}

pub fn close(self: *Completion) void {
    self.hide();
    self.ticket = null;
    self.waiting = false;
    self.items = &.{};
    self.matches.clearRetainingCapacity();
}

// The cursor went somewhere else than typing takes it.
pub fn movedAway(self: *Completion) void {
    if (self.ticket != null) self.close();
}

fn wordStart(m: *const core.Model) u32 {
    const head = m.primary().head;
    const w = m.wordAt(head) orelse return head;
    return @min(w.from(), head);
}

pub fn ask(self: *Completion, trigger: ?[]const u8, explicit: bool) bool {
    const v = self.view;
    const p = v.provides(.completion) orelse return false;
    const f = p.complete orelse return false;
    const m = &v.buffer.?.model;
    if (m.options.read_only) return false;
    // What is shown stays until the new ones come.
    self.ticket = v.ticket();
    self.waiting = true;
    self.explicit = explicit;
    self.asked_at = m.primary().head;
    f(p.ctx, v, self.ticket.?, self.asked_at, trigger);
    return true;
}

// After text was typed, or taken away if null.
pub fn typed(self: *Completion, text: ?[]const u8) void {
    const v = self.view;
    const m = &(v.buffer orelse return).model;
    const head = m.primary().head;
    const t = text orelse {
        if (self.ticket == null) return;
        if (head < self.word_from or (self.waiting and head < self.asked_at) or (head == self.word_from and !self.explicit)) return self.close();
        if (self.active()) self.refresh();
        return;
    };
    if (v.provides(.completion)) |p| if (p.triggers) |f| for (f(p.ctx, v.buffer.?, .completion)) |c| if (std.mem.eql(u8, c, t)) {
        self.close();
        _ = self.ask(t, false);
        return;
    };
    const is_word = t.len > 0 and m.classOf(core.unicode.decode(t, 0).cp) == .word and core.unicode.decode(t, 0).len == t.len;
    if (!is_word) return self.close();
    if (self.active() and !self.incomplete) return self.refresh();
    if (self.waiting and !self.incomplete) return;
    // Words in strings and comments, and numbers, are only suggested for when asked.
    if (m.inStringOrComment(head -| 1)) return self.close();
    if (std.ascii.isDigit(m.text.all()[wordStart(m)])) return self.close();
    _ = self.ask(null, false);
}

pub fn give(self: *Completion, t: features.Ticket, items: []const Item, incomplete: bool) void {
    const now = self.ticket orelse return;
    if (now.serial != t.serial or now.buffer != t.buffer) return;
    self.waiting = false;
    self.incomplete = incomplete;
    self.keep(items) catch return self.close();
    self.selected = 0;
    if (items.len == 0) {
        if (self.explicit) self.view.say("No suggestions");
        return self.close();
    }
    self.word_from = wordStart(&(self.view.buffer orelse return).model);
    self.refresh();
}

fn keep(self: *Completion, items: []const Item) !void {
    self.matches.clearRetainingCapacity();
    _ = self.arena.reset(.retain_capacity);
    const a = self.arena.allocator();
    self.items = try a.alloc(Item, items.len);
    for (self.items, items) |*to, from| {
        to.* = from;
        inline for (.{ "label", "suffix", "detail", "documentation", "sort", "filter", "insert" }) |name| @field(to, name) = try a.dupe(u8, @field(from, name));
        to.also = try keepChanges(a, from.also);
        const commits = try a.alloc([]const u8, from.commit.len);
        for (commits, from.commit) |*c, s| c.* = try a.dupe(u8, s);
        to.commit = commits;
    }
}

fn keepChanges(a: std.mem.Allocator, changes: []const Change) ![]Change {
    const out = try a.dupe(Change, changes);
    for (out) |*c| c.insert = try a.dupe(u8, c.insert);
    return out;
}

// More about an item, once the provider was asked for it.
pub fn describe(self: *Completion, t: features.Ticket, data: usize, detail: []const u8, documentation: []const u8, also: []const Change) void {
    const now = self.ticket orelse return;
    if (now.serial != t.serial) return;
    const a = self.arena.allocator();
    for (self.items) |*item| if (item.data == data) {
        if (detail.len > 0) item.detail = a.dupe(u8, detail) catch return;
        if (documentation.len > 0) item.documentation = a.dupe(u8, documentation) catch return;
        if (also.len > 0) item.also = keepChanges(a, also) catch return;
        break;
    };
    self.drawAbout();
}

fn itemFrom(self: *const Completion, item: Item) u32 {
    return if (item.replace) |r| r.from else self.word_from;
}

// Narrows the list down to what is typed by now.
fn refresh(self: *Completion) void {
    self.match() catch return self.close();
    if (self.matches.items.len == 0) {
        // Not closed for good: the next word asks again.
        return self.close();
    }
    self.draw() catch self.close();
}

fn match(self: *Completion) !void {
    const m = &self.view.buffer.?.model;
    const head = m.primary().head;
    self.matches.clearRetainingCapacity();
    _ = self.filtering.reset(.retain_capacity);
    const a = self.filtering.allocator();
    for (self.items, 0..) |item, i| {
        const from = self.itemFrom(item);
        if (from > head) continue;
        const r = core.fuzzy.match(m.text.slice(from, head), if (item.filter.len > 0) item.filter else item.label) orelse continue;
        const same = item.filter.len == 0 or std.mem.eql(u8, item.filter, item.label);
        try self.matches.append(gpa, .{ .index = @intCast(i), .score = r.score, .positions = if (same) try a.dupe(u16, r.matched()) else &.{} });
    }
    std.mem.sort(Match, self.matches.items, self.items, struct {
        fn less(items: []Item, x: Match, y: Match) bool {
            if (x.score != y.score) return x.score > y.score;
            const p = items[x.index];
            const q = items[y.index];
            const order = std.mem.order(u8, if (p.sort.len > 0) p.sort else p.label, if (q.sort.len > 0) q.sort else q.label);
            return if (order == .eq) x.index < y.index else order == .lt;
        }
    }.less);
    self.selected = 0;
    const best = if (self.matches.items.len > 0) self.matches.items[0].score else return;
    for (self.matches.items, 0..) |k, i| {
        if (k.score != best or i >= max_shown) break;
        if (self.items[k.index].preselect) {
            self.selected = i;
            break;
        }
    }
}

fn draw(self: *Completion) !void {
    const v = self.view;
    if (self.panel == null) {
        v.tip.closeHover();
        const p = v.root.add("div", "zxe-popup zxe-suggest");
        self.panel = p;
        const l = p.add("div", "zxe-list");
        self.list = l;
        l.attr("role", "listbox");
        l.attr("aria-label", "Suggestions");
        self.about = p.add("div", "zxe-about");
        self.listeners.on(p, "mousedown", self, onMouseDown, .{});
        self.listeners.on(l, "click", self, onClick, .{});
    }
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    for (self.matches.items[0..@min(self.matches.items.len, max_shown)], 0..) |k, i| {
        const item = self.items[k.index];
        try w.print("<div role=\"option\" class=\"zxe-option\" data-index=\"{d}\" aria-selected=\"{s}\"><i class=\"zxe-kind\" data-kind=\"{t}\"></i><span class=\"zxe-label{s}\">", .{ i, if (i == self.selected) "true" else "false", item.kind, if (item.deprecated) " tok-deprecated" else "" });
        try popup.highlighted(w, item.label, k.positions);
        try w.writeAll("</span>");
        if (item.suffix.len > 0) {
            try w.writeAll("<span class=\"zxe-detail\">");
            try html.escape(w, item.suffix);
            try w.writeAll("</span>");
        }
        try w.writeAll("</div>");
    }
    self.list.?.html(aw.written());
    self.drawAbout();
    v.settle();
    popup.place(self.panel.?, v.placeOf(self.word_from), .below);
    popup.mark(self.list.?, self.selected, true);
    self.resolveSoon();
    self.announce();
}

fn announce(self: *Completion) void {
    if (self.selected < self.matches.items.len) self.view.announce(self.items[self.matches.items[self.selected].index].label);
}

fn drawAbout(self: *Completion) void {
    const el = self.about orelse return;
    if (self.selected >= self.matches.items.len) return;
    const item = self.items[self.matches.items[self.selected].index];
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    if (item.detail.len > 0) {
        w.writeAll("<pre><code>") catch return;
        html.escape(w, item.detail) catch return;
        w.writeAll("</code></pre>") catch return;
    }
    if (item.documentation.len > 0) markdown.write(w, item.documentation) catch return;
    el.html(aw.written());
    el.set("scrollTop", 0);
}

fn resolveSoon(self: *Completion) void {
    self.resolve_timer.start(self, 120);
}

fn resolve(self: *Completion) void {
    if (!self.active() or self.selected >= self.matches.items.len) return;
    const item = self.items[self.matches.items[self.selected].index];
    if (item.documentation.len > 0) return;
    const p = self.view.provides(.completion) orelse return;
    if (p.resolve) |f| f(p.ctx, self.view, self.ticket orelse return, item.data);
}

fn move(self: *Completion, by: i64) void {
    const l = self.list orelse return;
    const n: i64 = @intCast(@min(self.matches.items.len, max_shown));
    popup.mark(l, self.selected, false);
    const at = @as(i64, @intCast(self.selected)) + by;
    self.selected = @intCast(if (@abs(by) == 1) @mod(at, n) else std.math.clamp(at, 0, n - 1));
    popup.mark(l, self.selected, true);
    self.drawAbout();
    self.resolveSoon();
    self.announce();
}

// Keys that are for the list while it's there.
pub fn key(self: *Completion, s: core.keymap.Stroke) bool {
    if (!self.active()) return false;
    const plain = s.mods == core.keymap.Mods{};
    const ctrl = s.mods == core.keymap.Mods{ .ctrl = true };
    const Key = enum { arrowup, arrowdown, pageup, pagedown, enter, tab, escape, n, p };
    switch (std.meta.stringToEnum(Key, s.key) orelse return false) {
        .n => if (ctrl) self.move(1) else return false,
        .p => if (ctrl) self.move(-1) else return false,
        .arrowup => if (plain) self.move(-1) else return false,
        .arrowdown => if (plain) self.move(1) else return false,
        .pageup => if (plain) self.move(-10) else return false,
        .pagedown => if (plain) self.move(10) else return false,
        .enter, .tab => if (plain) self.accept() else return false,
        .escape => self.close(),
    }
    return true;
}

// Some characters take the selected one first, like `(` after a function.
pub fn commit(self: *Completion, text: []const u8) void {
    if (!self.active() or self.selected >= self.matches.items.len) return;
    const item = self.items[self.matches.items[self.selected].index];
    for (item.commit) |c| if (std.mem.eql(u8, c, text)) return self.accept();
}

fn accept(self: *Completion) void {
    self.take() catch {};
    self.close();
    self.view.follow();
}

fn take(self: *Completion) !void {
    if (self.selected >= self.matches.items.len) return;
    const item = self.items[self.matches.items[self.selected].index];
    const m = &(self.view.buffer orelse return).model;
    m.now = @intFromFloat(dom.now());
    const head = m.primary().head;
    var from = self.itemFrom(item);
    // What was typed since is replaced too.
    var to = if (item.replace) |r| @max((r.to +| head) -| self.asked_at, head) else head;
    to = @min(to, m.text.len());
    if (from > head) return;
    if (item.also.len > 0) {
        // Said of the text it was asked for in, which only grew at the cursor.
        const grown = head -| self.asked_at;
        const also = try gpa.dupe(Change, item.also);
        defer gpa.free(also);
        for (also) |*c| if (c.from >= self.asked_at) {
            c.from += grown;
            c.to += grown;
        };
        const fits = for (also) |c| {
            if ((c.from < to and c.to > from) or c.to > m.text.len()) break false;
        } else true;
        if (fits) {
            try m.edit(also, .{});
            from = core.change.mapPos(also, from, .after);
            to = core.change.mapPos(also, to, .after);
        }
    }
    if (item.snippet) return m.insertSnippet(from, to, item.insert);
    const insert = try core.Text.normalize(gpa, item.insert);
    defer gpa.free(insert);
    // Every cursor gets it, with as much replaced around each.
    const now = m.primary().head;
    const splices = try gpa.alloc(core.Model.Splice, m.ranges().len);
    defer gpa.free(splices);
    for (m.ranges(), splices) |r, *s| s.* = .{
        .from = m.text.boundary(r.head -| (now - from)),
        .to = @min(m.text.len(), r.head + (to - now)),
        .insert = insert,
    };
    try m.splice(splices, .other);
}

// The editor keeps the focus.
fn onMouseDown(_: *Completion, e: dom.Event) void {
    e.prevent();
}

fn onClick(self: *Completion, e: dom.Event) void {
    const i = popup.indexOf(e) orelse return;
    if (i >= self.matches.items.len) return;
    self.selected = i;
    self.accept();
}
