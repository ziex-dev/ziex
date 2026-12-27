/// A question at the top of the editor, or at the cursor: a command to run, a line to go to,
/// a symbol, a new name, a fix, or one of several places.
const Prompt = @This();

const std = @import("std");
const core = @import("core");
const dom = @import("dom.zig");
const html = @import("html.zig");
const input = @import("input.zig");
const features = @import("features.zig");
const popup = @import("popup.zig");
const View = @import("View.zig");
const Element = dom.Element;
const Command = core.Command;
const gpa = dom.gpa;

const Kind = enum { commands, line, symbols, rename, actions, places };

const Choice = struct {
    label: []const u8,
    detail: []const u8 = "",
    // On the right, like a key.
    hint: []const u8 = "",
    depth: u32 = 0,
};

const Match = struct { index: u32, score: i32, positions: []const u16 };

view: *View,
// What the open one is about.
arena: std.heap.ArenaAllocator,
kind: ?Kind = null,
panel: ?Element = null,
field: ?Element = null,
list: ?Element = null,
listeners: dom.Listeners = .{},
choices: []const Choice = &.{},
matches: []const Match = &.{},
selected: usize = 0,
ticket: ?features.Ticket = null,
command_list: []const Command = &.{},
spans: []const features.Span = &.{},
found: []const features.Place = &.{},
// The selection to go back to when nothing is chosen.
before: core.Model.Range = .at(0),
closing: bool = false,

pub fn deinit(self: *Prompt) void {
    self.drop();
    self.arena.deinit();
}

fn drop(self: *Prompt) void {
    self.listeners.deinit();
    self.listeners = .{};
    for ([_]?Element{ self.field, self.list }) |e| if (e) |el| el.deinit();
    if (self.panel) |p| {
        p.remove();
        p.deinit();
    }
    self.panel = null;
    self.field = null;
    self.list = null;
    self.kind = null;
}

const Look = struct {
    label: []const u8,
    placeholder: []const u8 = "",
    value: ?[]const u8 = null,
    at_cursor: bool = false,
};

// Whatever is to be shown is in `arena` by now.
fn show(self: *Prompt, kind: Kind, look: Look) void {
    self.drop();
    const v = self.view;
    v.completion.close();
    _ = v.tip.close();
    self.kind = kind;
    self.selected = 0;
    if (v.buffer) |b| self.before = b.model.primary();
    const p = v.root.add("div", if (look.at_cursor) "zxe-prompt zxe-popup" else "zxe-prompt");
    self.panel = p;
    p.attr("role", "dialog");
    p.attr("aria-label", look.label);
    const has_field = kind != .actions and kind != .places;
    if (has_field) {
        const f = p.add("input", "zxe-prompt-text");
        self.field = f;
        f.attr("type", "text");
        f.attr("aria-label", look.label);
        f.attr("placeholder", look.placeholder);
        for ([_][]const u8{ "autocomplete", "autocorrect", "autocapitalize" }) |name| f.attr(name, "off");
        f.attr("spellcheck", "false");
        if (look.value) |text| f.set("value", text);
        self.listeners.on(f, "input", self, onInput, .{});
    }
    const l = p.add("div", "zxe-list");
    self.list = l;
    l.attr("role", "listbox");
    l.attr("aria-label", look.label);
    l.attr("tabindex", "-1");
    self.listeners.on(p, "keydown", self, onKeyDown, .{});
    self.listeners.on(p, "focusout", self, onFocusOut, .{});
    self.listeners.on(l, "click", self, onClick, .{});
    self.filter();
    if (look.at_cursor) if (v.buffer) |b| popup.place(p, v.placeOf(b.model.primary().head), .below);
    const target = self.field orelse l;
    target.focus();
    if (look.value != null) target.call("select", .{});
}

pub fn close(self: *Prompt) bool {
    if (self.kind == null or self.closing) return false;
    // Taking it off the page moves the focus, which would close it again.
    self.closing = true;
    defer self.closing = false;
    self.drop();
    self.view.focus();
    return true;
}

// Like closing it, but the cursor goes back too.
fn cancel(self: *Prompt) void {
    const moved = self.kind == .symbols or self.kind == .line;
    const back = self.before;
    _ = self.close();
    if (moved) self.view.select(back.anchor, back.head, .nearest);
}

fn reset(self: *Prompt) std.mem.Allocator {
    _ = self.arena.reset(.retain_capacity);
    self.choices = &.{};
    self.matches = &.{};
    return self.arena.allocator();
}

// --- What is asked --- //

const hidden = std.EnumSet(Command).init(.{
    .cursor_left = true,
    .cursor_right = true,
    .cursor_up = true,
    .cursor_down = true,
    .select_left = true,
    .select_right = true,
    .select_up = true,
    .select_down = true,
    .new_line = true,
    .tab = true,
    .close_widgets = true,
    .command_palette = true,
});

pub fn commands(self: *Prompt) void {
    self.listCommands() catch return;
    self.show(.commands, .{ .label = "Commands", .placeholder = "Type the name of a command" });
}

fn listCommands(self: *Prompt) !void {
    const a = self.reset();
    const v = self.view;
    const all = std.enums.values(Command);
    var out: std.ArrayList(Choice) = .empty;
    var ids: std.ArrayList(Command) = .empty;
    for (v.options.actions) |action| {
        var aw: std.Io.Writer.Allocating = .init(a);
        try core.keymap.write(&aw.writer, if (v.mac) action.mac else action.other, v.mac);
        try out.append(a, .{ .label = action.label, .hint = aw.written() });
    }
    for (all) |c| {
        if (hidden.contains(c)) continue;
        const label = try a.dupe(u8, @tagName(c));
        std.mem.replaceScalar(u8, label, '_', ' ');
        label[0] = std.ascii.toUpper(label[0]);
        var aw: std.Io.Writer.Allocating = .init(a);
        for (v.bindings) |b| if (b.command == c) {
            try core.keymap.write(&aw.writer, b, v.mac);
            break;
        };
        try out.append(a, .{ .label = label, .hint = aw.written() });
        try ids.append(a, c);
    }
    self.choices = out.items;
    self.command_list = ids.items;
}

pub fn askLine(self: *Prompt) void {
    _ = self.reset();
    self.show(.line, .{ .label = "Go to line", .placeholder = "Line, or line:column" });
}

pub fn symbols(self: *Prompt) bool {
    const v = self.view;
    const p = v.provides(.symbols) orelse return false;
    const f = p.symbols orelse return false;
    self.ticket = v.ticket();
    f(p.ctx, v, self.ticket.?);
    return true;
}

fn wants(self: *const Prompt, t: features.Ticket) bool {
    return self.view.isCurrent(t) and self.ticket != null and self.ticket.?.serial == t.serial;
}

pub fn giveSymbols(self: *Prompt, t: features.Ticket, list: []const features.Symbol) void {
    if (!self.wants(t)) return;
    if (list.len == 0) return self.view.say("No symbols found");
    self.keepSymbols(list) catch return;
    self.show(.symbols, .{ .label = "Go to symbol", .placeholder = "Type the name of a symbol" });
}

fn keepSymbols(self: *Prompt, list: []const features.Symbol) !void {
    const a = self.reset();
    const out = try a.alloc(Choice, list.len);
    const at = try a.alloc(features.Span, list.len);
    for (list, out, at) |s, *c, *p| {
        c.* = .{ .label = try a.dupe(u8, s.name), .detail = try a.dupe(u8, s.detail), .hint = @tagName(s.kind), .depth = s.depth };
        p.* = s.at;
    }
    self.choices = out;
    self.spans = at;
}

pub fn rename(self: *Prompt) bool {
    const v = self.view;
    if (v.provides(.rename) == null) return false;
    const m = &v.buffer.?.model;
    const word = m.wordAt(m.primary().head) orelse {
        v.say("Nothing to rename here");
        return true;
    };
    const a = self.reset();
    const name = a.dupe(u8, m.selectedText(word)) catch return false;
    self.show(.rename, .{ .label = "New name", .value = name, .at_cursor = true });
    return true;
}

pub fn actions(self: *Prompt) bool {
    const v = self.view;
    const p = v.provides(.actions) orelse return false;
    const f = p.actions orelse return false;
    self.ticket = v.ticket();
    const r = v.buffer.?.model.primary();
    f(p.ctx, v, self.ticket.?, r.from(), r.to());
    return true;
}

pub fn giveActions(self: *Prompt, t: features.Ticket, titles: []const []const u8) void {
    if (!self.wants(t)) return;
    if (titles.len == 0) return self.view.say("No code actions available");
    const a = self.reset();
    const out = a.alloc(Choice, titles.len) catch return;
    for (titles, out) |title, *c| c.* = .{ .label = a.dupe(u8, title) catch return };
    self.choices = out;
    self.show(.actions, .{ .label = "Code actions", .at_cursor = true });
}

pub fn places(self: *Prompt, list: []const features.Place) void {
    self.keepPlaces(list) catch return;
    self.show(.places, .{ .label = "Places", .at_cursor = true });
}

fn keepPlaces(self: *Prompt, list: []const features.Place) !void {
    const a = self.reset();
    const out = try a.alloc(Choice, list.len);
    const kept = try a.alloc(features.Place, list.len);
    const b = self.view.buffer orelse return;
    for (list, out, kept) |p, *c, *k| {
        k.* = p;
        k.uri = try a.dupe(u8, p.uri);
        const slash = std.mem.findScalarLast(u8, k.uri, '/');
        const name = if (slash) |s| k.uri[s + 1 ..] else k.uri;
        const text = &b.model.text;
        const line = if (p.preview.len > 0) p.preview else if (std.mem.eql(u8, p.uri, b.uri) and p.line < text.lineCount()) text.lineSlice(p.line) else "";
        c.* = .{ .label = try a.print("{s}:{d}", .{ name, p.line + 1 }), .detail = try a.dupe(u8, std.mem.trim(u8, line, " \t")) };
    }
    self.choices = out;
    self.found = kept;
}

// --- Choosing --- //

fn text_(self: *const Prompt) []const u8 {
    const f = self.field orelse return "";
    return f.string(gpa, "value");
}

fn filter(self: *Prompt) void {
    self.match() catch return;
    self.draw() catch return;
}

fn match(self: *Prompt) !void {
    const typed = self.text_();
    defer gpa.free(typed);
    const pattern = if (self.kind == .rename) "" else std.mem.trim(u8, typed, " ");
    // The choices are kept in it too, so what this leaves is only freed with them.
    const a = self.arena.allocator();
    var out: std.ArrayList(Match) = .empty;
    for (self.choices, 0..) |c, i| {
        const r = core.fuzzy.match(pattern, c.label) orelse continue;
        try out.append(a, .{ .index = @intCast(i), .score = r.score, .positions = try a.dupe(u16, r.matched()) });
    }
    if (pattern.len > 0) std.mem.sort(Match, out.items, {}, struct {
        fn less(_: void, x: Match, y: Match) bool {
            return x.score > y.score;
        }
    }.less);
    self.matches = out.items;
    self.selected = 0;
}

fn draw(self: *Prompt) !void {
    const l = self.list orelse return;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    for (self.matches, 0..) |k, i| {
        const c = self.choices[k.index];
        try w.print("<div role=\"option\" class=\"zxe-option\" data-index=\"{d}\" aria-selected=\"{s}\"><span class=\"zxe-label\" style=\"padding-left:{d}ch\">", .{ i, if (i == self.selected) "true" else "false", c.depth * 2 });
        try popup.highlighted(w, c.label, k.positions);
        try w.writeAll("</span>");
        if (c.detail.len > 0) {
            try w.writeAll("<span class=\"zxe-detail\">");
            try html.escape(w, c.detail);
            try w.writeAll("</span>");
        }
        if (c.hint.len > 0) {
            try w.writeAll("<span class=\"zxe-hint-key\">");
            try html.escape(w, c.hint);
            try w.writeAll("</span>");
        }
        try w.writeAll("</div>");
    }
    if (self.matches.len == 0 and self.choices.len > 0) try w.writeAll("<div class=\"zxe-none\">Nothing matches</div>");
    l.html(aw.written());
}

fn move(self: *Prompt, by: i64) void {
    const n: i64 = @intCast(self.matches.len);
    if (n == 0) return;
    const l = self.list orelse return;
    popup.mark(l, self.selected, false);
    const at = @as(i64, @intCast(self.selected)) + by;
    // Single steps go around, pages stop at the ends.
    self.selected = @intCast(if (@abs(by) == 1) @mod(at, n) else std.math.clamp(at, 0, n - 1));
    popup.mark(l, self.selected, true);
    self.preview();
}

fn preview(self: *Prompt) void {
    if (self.kind != .symbols or self.selected >= self.matches.len) return;
    const s = self.spans[self.matches[self.selected].index];
    self.view.select(s.from, s.to, .center);
}

fn onInput(self: *Prompt, _: dom.Event) void {
    if (self.kind == .line) return self.toLine();
    self.filter();
    self.preview();
}

// `12`, `12:5`, and from the end `-1`.
fn toLine(self: *Prompt) void {
    const b = self.view.buffer orelse return;
    const typed = self.text_();
    defer gpa.free(typed);
    var it = std.mem.tokenizeAny(u8, typed, " :,");
    const line = std.fmt.parseInt(i64, it.next() orelse return, 10) catch return;
    const col = if (it.next()) |c| std.fmt.parseInt(u32, c, 10) catch 1 else 1;
    const text = &b.model.text;
    const n: i64 = text.lineCount();
    const index: u32 = @intCast(std.math.clamp(if (line < 0) n + line else line - 1, 0, n - 1));
    const slice = text.lineSlice(index);
    var at: usize = 0;
    for (1..@max(col, 1)) |_| {
        if (at >= slice.len) break;
        at = core.unicode.nextGrapheme(slice, at);
    }
    const pos = text.lineStart(index) + @as(u32, @intCast(at));
    self.view.select(pos, pos, .center);
}

fn onClick(self: *Prompt, e: dom.Event) void {
    const i = popup.indexOf(e) orelse return;
    if (i >= self.matches.len) return;
    self.selected = i;
    self.accept();
}

fn onFocusOut(self: *Prompt, e: dom.Event) void {
    const p = self.panel orelse return;
    if (e.object().get(?dom.js.Object, "relatedTarget") catch null) |to| {
        defer to.deinit();
        if (p.contains(to.value)) return;
    } else {
        // Another window, which one comes back from.
        const doc = dom.document();
        defer doc.deinit();
        if (!(doc.call(bool, "hasFocus", .{}) catch true)) return;
    }
    if (self.closing) return;
    self.closing = true;
    defer self.closing = false;
    self.drop();
}

fn onKeyDown(self: *Prompt, e: dom.Event) void {
    if (e.flag("isComposing")) return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var buf: [32]u8 = undefined;
    const s = input.strokeOf(e, &buf, arena_state.allocator());
    const Key = enum { escape, enter, tab, arrowup, arrowdown, pageup, pagedown, n, p };
    switch (std.meta.stringToEnum(Key, s.key) orelse return) {
        .escape => self.cancel(),
        .enter => self.accept(),
        .tab => {},
        .arrowup => self.move(-1),
        .arrowdown => self.move(1),
        .pageup => self.move(-10),
        .pagedown => self.move(10),
        .n => if (s.mods.ctrl) self.move(1) else return,
        .p => if (s.mods.ctrl) self.move(-1) else return,
    }
    e.prevent();
    e.stop();
}

fn accept(self: *Prompt) void {
    const v = self.view;
    const kind = self.kind orelse return;
    if (kind == .line) {
        _ = self.close();
        return;
    }
    if (kind == .rename) {
        const name = self.text_();
        defer gpa.free(name);
        const p = v.provides(.rename);
        _ = self.close();
        const trimmed = std.mem.trim(u8, name, " ");
        if (trimmed.len == 0) return;
        if (p) |provider| if (provider.rename) |f| f(provider.ctx, v, v.ticket(), v.buffer.?.model.primary().head, trimmed);
        return;
    }
    if (self.selected >= self.matches.len) return;
    const index = self.matches[self.selected].index;
    switch (kind) {
        .commands => {
            _ = self.close();
            const own = v.options.actions;
            if (index < own.len) own[index].run(v.options.ctx, v) else _ = v.run(self.command_list[index - own.len]);
        },
        .symbols => {
            const s = self.spans[index];
            _ = self.close();
            v.select(s.from, s.from, .center);
        },
        .actions => {
            _ = self.close();
            if (v.provides(.actions)) |p| if (p.act) |f| f(p.ctx, v, index);
        },
        .places => {
            const place = self.found[index];
            _ = self.close();
            v.visit(place);
        },
        .line, .rename => {},
    }
}
