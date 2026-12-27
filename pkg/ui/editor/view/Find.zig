/// Finding and replacing, in a panel at the top.
const Find = @This();

const std = @import("std");
const core = @import("core");
const dom = @import("dom.zig");
const input = @import("input.zig");
const features = @import("features.zig");
const View = @import("View.zig");
const Search = core.Search;
const Span = Search.Span;
const Element = dom.Element;
const gpa = dom.gpa;

view: *View,
panel: ?Element = null,
listeners: dom.Listeners = .{},
shown: bool = false,
replacing: bool = false,

query: std.ArrayList(u8) = .empty,
replacement: std.ArrayList(u8) = .empty,
match_case: bool = false,
whole_word: bool = false,
regex: bool = false,
// Only looks inside these.
within: ?features.Span = null,
search: ?Search = null,
invalid: bool = false,
matches: []Span = &.{},
// Where looking began, so that more letters find the same place again.
origin: u32 = 0,
timer: dom.Timer(Find, refresh) = .{},

const at_once = 512 * 1024;

pub fn deinit(self: *Find) void {
    self.timer.stop();
    self.listeners.deinit();
    if (self.panel) |p| p.deinit();
    self.panel = null;
    if (self.search) |*s| s.deinit();
    gpa.free(self.matches);
    self.query.deinit(gpa);
    self.replacement.deinit(gpa);
}

pub fn isOpen(self: *const Find) bool {
    return self.shown;
}

// Matches that touch `[from, to]`, while the panel is open.
pub fn inside(self: *const Find, from: u32, to: u32) []const Span {
    if (!self.shown) return &.{};
    var a: usize = 0;
    while (a < self.matches.len and self.matches[a].to < from) a += 1;
    var b = a;
    while (b < self.matches.len and self.matches[b].from <= to) b += 1;
    return self.matches[a..b];
}

const markup =
    \\<button type="button" class="zxe-find-more" data-do="more" aria-label="Toggle replace" title="Toggle replace"></button>
    \\<div class="zxe-find-rows"><div class="zxe-find-row">
    \\<input type="text" class="zxe-find-text" aria-label="Find" placeholder="Find" spellcheck="false" autocomplete="off" autocorrect="off" autocapitalize="off">
    \\<button type="button" data-do="case" aria-pressed="false" aria-label="Match case" title="Match case">Aa</button>
    \\<button type="button" data-do="word" aria-pressed="false" aria-label="Match whole word" title="Match whole word"><u>ab</u></button>
    \\<button type="button" data-do="regex" aria-pressed="false" aria-label="Use regular expression" title="Use regular expression">.*</button>
    \\<span class="zxe-find-count" role="status"></span>
    \\<button type="button" data-do="previous" aria-label="Previous match" title="Previous match (Shift+Enter)">↑</button>
    \\<button type="button" data-do="next" aria-label="Next match" title="Next match (Enter)">↓</button>
    \\<button type="button" data-do="within" aria-pressed="false" aria-label="Find in selection" title="Find in selection">≡</button>
    \\<button type="button" data-do="close" aria-label="Close" title="Close (Escape)">×</button>
    \\</div><div class="zxe-find-row zxe-replace-row">
    \\<input type="text" class="zxe-replace-text" aria-label="Replace" placeholder="Replace" spellcheck="false" autocomplete="off" autocorrect="off" autocapitalize="off">
    \\<button type="button" class="zxe-find-word" data-do="replace" title="Replace (Enter)">Replace</button>
    \\<button type="button" class="zxe-find-word" data-do="replace-all" title="Replace all">All</button>
    \\</div></div>
;

fn build(self: *Find) Element {
    if (self.panel) |p| return p;
    const p = self.view.root.add("div", "zxe-find");
    p.attr("role", "search");
    p.html(markup);
    self.panel = p;
    self.listeners.on(p, "input", self, onInput, .{});
    self.listeners.on(p, "click", self, onClick, .{});
    self.listeners.on(p, "keydown", self, onKeyDown, .{});
    return p;
}

fn child(self: *const Find, selector: []const u8) ?Element {
    const p = self.panel orelse return null;
    const o = p.object().call(?dom.js.Object, "querySelector", .{selector}) catch null;
    return .{ .h = (o orelse return null).value };
}

fn with(self: *const Find, selector: []const u8, f: *const fn (Element) void) void {
    const el = self.child(selector) orelse return;
    defer el.deinit();
    f(el);
}

fn focusAll(el: Element) void {
    el.focus();
    el.call("select", .{});
}

pub fn open(self: *Find, replacing: bool) void {
    const b = self.view.buffer orelse return;
    const p = self.build();
    const r = b.model.primary();
    const selected = b.model.selectedText(r);
    self.origin = r.from();
    if (selected.len > 0 and std.mem.findScalar(u8, selected, '\n') == null) {
        self.setQuery(selected) catch return;
    } else if (selected.len > 0 and !self.shown) {
        self.within = .{ .from = r.from(), .to = r.to() };
    }
    self.shown = true;
    if (replacing) self.replacing = true;
    if (b.model.options.read_only) self.replacing = false;
    p.toggle("zxe-open", true);
    self.refresh();
    self.with(if (replacing and self.query.items.len > 0) ".zxe-replace-text" else ".zxe-find-text", focusAll);
}

pub fn close(self: *Find) bool {
    if (!self.shown) return false;
    self.shown = false;
    self.within = null;
    const p = self.panel.?;
    const had_focus = p.isFocused();
    p.toggle("zxe-open", false);
    if (had_focus) self.view.focus();
    self.view.redraw();
    return true;
}

// Looks for what's selected, or the word at the cursor.
pub fn take(self: *Find) void {
    const b = self.view.buffer orelse return;
    const r = b.model.primary();
    const word = if (r.empty()) b.model.wordAt(r.head) orelse return else r;
    self.setQuery(b.model.selectedText(word)) catch return;
    self.refresh();
}

fn setQuery(self: *Find, text: []const u8) !void {
    self.query.clearRetainingCapacity();
    try self.query.appendSlice(gpa, text);
    const el = self.child(".zxe-find-text") orelse return;
    defer el.deinit();
    el.set("value", self.query.items);
}

pub fn changing(self: *Find, changes: []const core.Model.Change) void {
    for (self.matches) |*s| s.* = .{ .from = core.change.mapPos(changes, s.from, .after), .to = core.change.mapPos(changes, s.to, .before) };
    if (self.within) |*w| w.* = .{ .from = core.change.mapPos(changes, w.from, .before), .to = core.change.mapPos(changes, w.to, .after) };
}

pub fn textChanged(self: *Find) void {
    if (!self.shown) {
        gpa.free(self.matches);
        self.matches = &.{};
        return;
    }
    const b = self.view.buffer orelse return;
    if (b.model.text.len() <= at_once) self.refresh() else self.timer.start(self, 200);
}

fn refresh(self: *Find) void {
    self.lookup() catch |err| {
        self.invalid = err != error.OutOfMemory;
    };
    self.update();
    self.view.redraw();
}

fn lookup(self: *Find) !void {
    gpa.free(self.matches);
    self.matches = &.{};
    if (self.search) |*s| s.deinit();
    self.search = null;
    self.invalid = false;
    const b = self.view.buffer orelse return;
    if (self.query.items.len == 0) return;
    self.search = try .init(gpa, .{ .text = self.query.items, .match_case = self.match_case, .whole_word = self.whole_word, .regex = self.regex });
    const text = b.model.text.all();
    const w: features.Span = self.within orelse .{ .from = 0, .to = @intCast(text.len) };
    self.matches = try self.search.?.all(gpa, text, .{ .from = w.from, .to = @min(w.to, @as(u32, @intCast(text.len))) });
}

// The match that is selected, by its index.
fn current(self: *const Find) ?usize {
    const r = (self.view.buffer orelse return null).model.primary();
    for (self.matches, 0..) |s, i| if (s.from == r.from() and s.to == r.to()) return i;
    return null;
}

fn update(self: *Find) void {
    const p = self.panel orelse return;
    p.toggle("zxe-replacing", self.replacing);
    p.toggle("zxe-invalid", self.invalid or (self.query.items.len > 0 and self.matches.len == 0));
    const states = [_]struct { []const u8, bool }{ .{ "case", self.match_case }, .{ "word", self.whole_word }, .{ "regex", self.regex }, .{ "within", self.within != null } };
    for (states) |s| {
        var buf: [32]u8 = undefined;
        const el = self.child(std.mem.print(&buf, "[data-do={s}]", .{s[0]}) catch continue) orelse continue;
        defer el.deinit();
        el.attr("aria-pressed", if (s[1]) "true" else "false");
    }
    const count = self.child(".zxe-find-count") orelse return;
    defer count.deinit();
    var buf: [64]u8 = undefined;
    const more = if (self.matches.len >= Search.max_matches) "+" else "";
    count.set("textContent", if (self.invalid)
        "Not valid"
    else if (self.query.items.len == 0)
        ""
    else if (self.matches.len == 0)
        "No results"
    else if (self.current()) |i|
        std.mem.print(&buf, "{d} of {d}{s}", .{ i + 1, self.matches.len, more }) catch ""
    else
        std.mem.print(&buf, "{d}{s} found", .{ self.matches.len, more }) catch "");
}

// To the next match or the one before, around the ends.
pub fn step(self: *Find, forward: bool) bool {
    const b = self.view.buffer orelse return false;
    if (self.query.items.len == 0) {
        self.take();
        if (self.query.items.len == 0) return false;
    } else if (!self.shown or self.timer.running()) {
        self.timer.stop();
        self.lookup() catch return false;
    }
    if (self.matches.len == 0) {
        self.update();
        self.view.say("No results");
        return true;
    }
    const r = b.model.primary();
    var found = if (forward) self.matches[0] else self.matches[self.matches.len - 1];
    if (forward) {
        for (self.matches) |s| if (s.from >= r.to() and !(s.from == r.from() and s.to == r.to())) {
            found = s;
            break;
        };
    } else {
        var i = self.matches.len;
        while (i > 0) {
            i -= 1;
            if (self.matches[i].to <= r.from()) {
                found = self.matches[i];
                break;
            }
        }
    }
    self.origin = found.from;
    self.view.select(found.from, found.to, .center);
    self.update();
    return true;
}

// The first match from where looking began.
fn first(self: *Find) void {
    if (self.matches.len == 0) return;
    const found = for (self.matches) |s| {
        if (s.from >= self.origin) break s;
    } else self.matches[0];
    self.view.select(found.from, found.to, .center);
    self.update();
}

fn replaceOne(self: *Find) void {
    const b = self.view.buffer orelse return;
    if (b.model.options.read_only) return;
    if (self.current()) |i| {
        const s = self.matches[i];
        const search = &(self.search orelse return);
        const m = (search.next(b.model.text.all(), s.from) catch null) orelse return;
        const text = search.expand(gpa, b.model.text.all(), m, self.replacement.items) catch return;
        defer gpa.free(text);
        const end = s.from + @as(u32, @intCast(text.len));
        b.model.edit(&.{.{ .from = s.from, .to = s.to, .insert = text }}, .{ .ranges = &.{.at(end)}, .main = 0 }) catch return;
    }
    _ = self.step(true);
}

fn replaceAll(self: *Find) void {
    self.replaceEach() catch return;
}

fn replaceEach(self: *Find) !void {
    const b = self.view.buffer orelse return;
    if (b.model.options.read_only or self.matches.len == 0) return;
    if (self.timer.running()) {
        self.timer.stop();
        try self.lookup();
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const search = &(self.search orelse return);
    const text = b.model.text.all();
    const changes = try arena.alloc(core.Model.Change, self.matches.len);
    for (self.matches, changes) |s, *c| {
        const m = try search.next(text, s.from) orelse return;
        const insert = try search.expand(arena, text, m, self.replacement.items);
        c.* = .{ .from = s.from, .to = s.to, .insert = try core.Text.normalize(arena, insert) };
    }
    try b.model.edit(changes, .{});
    var buf: [48]u8 = undefined;
    self.view.announce(std.mem.print(&buf, "{d} replaced", .{changes.len}) catch return);
}

// --- The panel --- //

fn onInput(self: *Find, e: dom.Event) void {
    const target = e.target() orelse return;
    defer target.deinit();
    const text = target.string(gpa, "value");
    defer gpa.free(text);
    const finding = if (target.closest(".zxe-find-text")) |el| blk: {
        el.deinit();
        break :blk true;
    } else false;
    const list = if (finding) &self.query else &self.replacement;
    list.clearRetainingCapacity();
    list.appendSlice(gpa, text) catch return;
    if (!finding) return;
    self.refresh();
    self.first();
}

fn onClick(self: *Find, e: dom.Event) void {
    const target = e.target() orelse return;
    defer target.deinit();
    const action = target.closestAttr(gpa, "data-do") orelse return;
    defer gpa.free(action);
    const what = std.meta.stringToEnum(enum { more, case, word, regex, previous, next, within, close, replace, @"replace-all" }, action) orelse return;
    switch (what) {
        .more => {
            const b = self.view.buffer orelse return;
            self.replacing = !self.replacing and !b.model.options.read_only;
            self.update();
        },
        .case => self.flip(&self.match_case),
        .word => self.flip(&self.whole_word),
        .regex => self.flip(&self.regex),
        .within => self.flipWithin(),
        .previous => _ = self.step(false),
        .next => _ = self.step(true),
        .close => {
            _ = self.close();
            self.view.focus();
        },
        .replace => self.replaceOne(),
        .@"replace-all" => self.replaceAll(),
    }
}

fn flip(self: *Find, option: *bool) void {
    option.* = !option.*;
    self.refresh();
}

fn flipWithin(self: *Find) void {
    const b = self.view.buffer orelse return;
    const r = b.model.primary();
    self.within = if (self.within != null or r.empty()) null else .{ .from = r.from(), .to = r.to() };
    self.refresh();
}

fn onKeyDown(self: *Find, e: dom.Event) void {
    if (e.flag("isComposing")) return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [32]u8 = undefined;
    const s = input.strokeOf(e, &buf, arena);
    const target = e.target() orelse return;
    defer target.deinit();
    const in_text = std.ascii.eqlIgnoreCase(target.string(arena, "tagName"), "input");
    const mod = if (self.view.mac) s.mods.meta else s.mods.ctrl;
    // The browser's Alt keys; on a Mac, as in VS Code, Alt+Cmd.
    const option = s.mods.alt and s.mods.ctrl == false and s.mods.meta == self.view.mac;
    const Key = enum { escape, enter, f3, c, w, r, l, f, g };
    const key = std.meta.stringToEnum(Key, s.key) orelse return;
    switch (key) {
        .escape => {
            _ = self.close();
            self.view.focus();
        },
        .enter => {
            if (!in_text) return;
            const replacing = if (target.closest(".zxe-replace-text")) |el| blk: {
                el.deinit();
                break :blk true;
            } else false;
            if (replacing and mod) self.replaceAll() else if (replacing) self.replaceOne() else _ = self.step(!s.mods.shift);
        },
        .f3 => _ = self.step(!s.mods.shift),
        .g => if (mod and self.view.mac) {
            _ = self.step(!s.mods.shift);
        } else return,
        .f => if (mod) {
            if (self.view.mac and s.mods.alt) {
                self.replacing = true;
                self.update();
            }
            self.with(".zxe-find-text", focusAll);
        } else return,
        .c => if (option) self.flip(&self.match_case) else return,
        .w => if (option) self.flip(&self.whole_word) else return,
        .r => if (option) self.flip(&self.regex) else return,
        .l => if (option) self.flipWithin() else return,
    }
    e.prevent();
    e.stop();
}
