/// The mouse: selecting by character, word, line and box, dragging text, and the gutter.
/// Touch is left to the page, whose selection is followed instead.
const Pointer = @This();

const std = @import("std");
const core = @import("core");
const dom = @import("dom.zig");
const View = @import("View.zig");
const Range = core.Model.Range;
const js = dom.js;
const gpa = dom.gpa;

const Unit = enum { character, word, line };

const Drag = union(enum) {
    no,
    // The others stay; the last one follows.
    select: struct { unit: Unit, first: Range, kept: []const Range },
    box: struct { row: u32, col: u32 },
    // Pressed on the selection, which may be dragged from there.
    press: struct { x: f64, y: f64, pos: u32 },
    move: struct { to: u32, copy: bool },
};

view: *View,
drag: Drag = .no,
x: f64 = 0,
y: f64 = 0,
// Scrolls while the pointer is held outside.
scroll_timer: dom.Timer(Pointer, scrollMore) = .{},
// A drop from elsewhere, before it's let go.
over: ?u32 = null,
// The page is about to select where a finger was, which must not be undone.
touched: bool = false,

pub fn listen(self: *Pointer) void {
    const v = self.view;
    const l = &v.listeners;
    l.on(v.main, "pointerdown", self, onDown, .{});
    l.on(v.main, "pointermove", self, onMove, .{});
    l.on(v.main, "pointerup", self, onUp, .{});
    l.on(v.main, "pointercancel", self, onCancel, .{});
    l.on(v.main, "mousedown", self, onMouseDown, .{});
    l.on(v.main, "dragstart", self, onDragStart, .{});
    l.on(v.main, "dragover", self, onDragOver, .{});
    l.on(v.main, "dragleave", self, onDragLeave, .{});
    l.on(v.main, "drop", self, onDrop, .{});
    l.on(v.main, "contextmenu", self, onContextMenu, .{});
    l.on(v.gutter, "pointerdown", self, onGutterDown, .{});
    l.on(v.gutter, "pointermove", self, onMove, .{});
    l.on(v.gutter, "pointerup", self, onUp, .{});
    l.on(v.gutter, "pointercancel", self, onCancel, .{});
    l.on(v.gutter, "mousedown", self, onMouseDown, .{});
}

pub fn deinit(self: *Pointer) void {
    self.scroll_timer.stop();
    self.finish();
}

pub fn busy(self: *const Pointer) bool {
    return self.drag != .no;
}

// Where dragged text would go.
pub fn dropAt(self: *const Pointer) ?u32 {
    return if (self.drag == .move) self.drag.move.to else self.over;
}

fn finish(self: *Pointer) void {
    if (self.drag == .select) gpa.free(self.drag.select.kept);
    self.drag = .no;
    self.scroll_timer.stop();
}

fn isTouch(e: dom.Event) bool {
    var buf: [64]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    return std.mem.eql(u8, e.string(fixed.allocator(), "pointerType"), "touch");
}

// Keeps the page from selecting on its own; the pointer events do it.
fn onMouseDown(self: *Pointer, e: dom.Event) void {
    if (self.drag != .no) e.prevent();
}

fn capture(e: dom.Event) void {
    const el = (e.object().get(?js.Object, "currentTarget") catch null) orelse return;
    defer el.deinit();
    el.call(void, "setPointerCapture", .{e.number("pointerId")}) catch {};
}

fn place(self: *Pointer, e: dom.Event) void {
    self.x = e.number("clientX");
    self.y = e.number("clientY");
}

fn wordAt(m: *const core.Model, pos: u32) Range {
    if (m.wordAt(pos)) |w| return w;
    // Runs of spaces or signs, or the one character.
    const line = m.text.lineAt(pos);
    const end = m.text.lineEnd(line);
    if (pos >= end) return .at(pos);
    const class = m.classAt(pos);
    var from = pos;
    var to = pos;
    const bytes = m.text.all();
    while (to < end and m.classAt(to) == class) to += core.unicode.decode(bytes, to).len;
    while (from > m.text.lineStart(line)) {
        const d = core.unicode.decodeBefore(bytes, from);
        if (m.classOf(d.cp) != class) break;
        from -= d.len;
    }
    return .{ .anchor = from, .head = to };
}

fn unitAt(m: *const core.Model, unit: Unit, pos: u32) Range {
    switch (unit) {
        .character => return .at(pos),
        .word => return wordAt(m, pos),
        .line => {
            const line = m.text.lineAt(pos);
            return .{ .anchor = m.text.lineStart(line), .head = @min(m.text.lineEnd(line) + 1, m.text.len()) };
        },
    }
}

fn onDown(self: *Pointer, e: dom.Event) void {
    const v = self.view;
    self.touched = isTouch(e);
    if (self.touched or e.number("button") != 0) return;
    const b = v.buffer orelse return;
    const m = &b.model;
    self.finish();
    self.place(e);
    _ = v.tip.close();
    v.completion.close();
    v.settle();
    const at = v.hit(self.x, self.y) orelse return;
    const shift = e.flag("shiftKey");
    const alt = e.flag("altKey");
    const mod = if (v.mac) e.flag("metaKey") else e.flag("ctrlKey");
    // What the system makes a right click of.
    if (v.mac and e.flag("ctrlKey")) return;
    v.focus();
    m.now = @intFromFloat(dom.now());

    // The end of a folded line opens it.
    const line = m.text.lineAt(at.pos);
    if (!at.on_text and m.isFolded(line) and at.pos == m.text.lineEnd(line)) {
        m.selectOne(.at(at.pos)) catch return;
        _ = v.run(.unfold);
        self.drag = .{ .press = .{ .x = self.x, .y = self.y, .pos = at.pos } };
        return;
    }
    if (mod and !shift and !alt and at.on_text and v.provides(.definition) != null) {
        m.selectOne(.at(at.pos)) catch return;
        self.drag = .{ .press = .{ .x = self.x, .y = self.y, .pos = at.pos } };
        _ = v.goTo(.definition);
        return;
    }
    capture(e);
    if (shift and alt) {
        const head = m.primary().head;
        const row = m.display.rowOf(&m.text, head);
        self.drag = .{ .box = .{ .row = row, .col = m.display.columns(m.text.slice(m.display.row(&m.text, row).from, head)) } };
        return self.track();
    }
    const r = m.primary();
    const count = self.clicks();
    if (count == 1 and !shift and !alt and !r.empty() and m.ranges().len == 1 and at.pos > r.from() and at.pos < r.to()) {
        self.drag = .{ .press = .{ .x = self.x, .y = self.y, .pos = at.pos } };
        return;
    }
    if (count == 4) {
        _ = v.run(.select_all);
        return;
    }
    const unit: Unit = switch (count) {
        1 => .character,
        2 => .word,
        else => .line,
    };
    var kept: []const Range = &.{};
    if (alt) {
        // Again on a cursor takes it away.
        if (count == 1 and m.ranges().len > 1) for (m.ranges(), 0..) |o, i| {
            if (!o.empty() or o.head != at.pos) continue;
            const rest = gpa.alloc(Range, m.ranges().len - 1) catch return;
            defer gpa.free(rest);
            @memcpy(rest[0..i], m.ranges()[0..i]);
            @memcpy(rest[i..], m.ranges()[i + 1 ..]);
            m.select(rest, .{ .main = 0 }) catch {};
            return;
        };
        kept = gpa.dupe(Range, m.ranges()) catch return;
    }
    const first: Range = if (shift) .at(r.anchor) else unitAt(m, unit, at.pos);
    self.drag = .{ .select = .{ .unit = unit, .first = first, .kept = kept } };
    self.track();
}

var last_click: struct { time: f64 = -1000, x: f64 = 0, y: f64 = 0, count: u32 = 0 } = .{};

// Pointer events don't count clicks everywhere.
fn clicks(self: *const Pointer) u32 {
    const time = dom.now();
    const again = time - last_click.time < 500 and @abs(self.x - last_click.x) < 5 and @abs(self.y - last_click.y) < 5;
    last_click = .{ .time = time, .x = self.x, .y = self.y, .count = if (again) last_click.count % 4 + 1 else 1 };
    return last_click.count;
}

fn onMove(self: *Pointer, e: dom.Event) void {
    if (isTouch(e)) return;
    self.place(e);
    switch (self.drag) {
        .no => {
            if (e.number("buttons") == 0) self.view.tip.pointerAt(self.x, self.y);
            return;
        },
        .press => |p| {
            if (@abs(self.x - p.x) + @abs(self.y - p.y) < 5) return;
            const m = &(self.view.buffer orelse return).model;
            if (m.options.read_only or m.primary().empty()) return;
            self.drag = .{ .move = .{ .to = p.pos, .copy = false } };
            capture(e);
        },
        else => {},
    }
    if (self.drag == .move) self.drag.move.copy = if (self.view.mac) e.flag("altKey") else e.flag("ctrlKey");
    self.track();
}

// Follows the pointer to where it is now.
fn track(self: *Pointer) void {
    const v = self.view;
    const m = &(v.buffer orelse return).model;
    const at = v.hit(self.x, self.y) orelse return;
    switch (self.drag) {
        .no, .press => return,
        .select => |s| {
            const here = unitAt(m, s.unit, at.pos);
            const back = here.from() < s.first.from();
            const r: Range = if (back) .{ .anchor = s.first.to(), .head = here.from() } else .{ .anchor = s.first.from(), .head = @max(here.to(), if (s.unit == .character) 0 else s.first.to()) };
            const all = gpa.alloc(Range, s.kept.len + 1) catch return;
            defer gpa.free(all);
            @memcpy(all[0..s.kept.len], s.kept);
            all[s.kept.len] = r;
            m.select(all, .{ .main = @intCast(s.kept.len) }) catch return;
        },
        .box => |s| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            core.commands.selectBox(m, arena.allocator(), s.row, s.col, at.row, at.col) catch return;
        },
        .move => |*d| {
            d.to = at.pos;
            v.redraw();
        },
    }
    v.completion.movedAway();
    const r = v.scroller.rect();
    const outside = self.y < r.top or self.y > r.bottom() or self.x < r.left or self.x > r.right();
    if (outside and !self.scroll_timer.running()) self.scroll_timer.start(self, 40);
}

fn scrollMore(self: *Pointer) void {
    const v = self.view;
    if (self.drag == .no or self.drag == .press) return;
    const r = v.scroller.rect();
    const dy = if (self.y < r.top) self.y - r.top else if (self.y > r.bottom()) self.y - r.bottom() else 0;
    const dx = if (self.x < r.left) self.x - r.left else if (self.x > r.right()) self.x - r.right() else 0;
    if (dy == 0 and dx == 0) return;
    if (dy != 0) v.scrollBy(std.math.clamp(dy, -80, 80));
    if (dx != 0) v.scroller.set("scrollLeft", v.scroll_left + std.math.clamp(dx, -80, 80));
    self.track();
}

fn onUp(self: *Pointer, e: dom.Event) void {
    if (isTouch(e)) return;
    const v = self.view;
    const m = &(v.buffer orelse return self.finish()).model;
    const drag = self.drag;
    self.finish();
    switch (drag) {
        // Pressed and let go: the cursor goes there after all.
        .press => |p| if (!m.primary().empty()) m.selectOne(.at(p.pos)) catch {},
        .move => |d| {
            core.commands.dropSelection(m, d.to, d.copy) catch {};
            v.follow();
        },
        else => {},
    }
    v.page_stale = true;
    v.redraw();
}

fn onCancel(self: *Pointer, _: dom.Event) void {
    self.finish();
    self.view.redraw();
}

// The menu is about what's under the pointer, unless that's selected.
fn onContextMenu(self: *Pointer, e: dom.Event) void {
    const v = self.view;
    const m = &(v.buffer orelse return).model;
    self.finish();
    self.place(e);
    v.focus();
    const at = v.hit(self.x, self.y) orelse return;
    for (m.ranges()) |r| if (at.pos >= r.from() and at.pos <= r.to()) return;
    m.selectOne(.at(at.pos)) catch return;
    v.draw();
}

// --- The gutter --- //

fn onGutterDown(self: *Pointer, e: dom.Event) void {
    const v = self.view;
    if (e.number("button") != 0) return;
    const m = &(v.buffer orelse return).model;
    self.finish();
    self.place(e);
    const at = v.hit(v.main.rect().left, self.y) orelse return;
    const target = e.target() orelse return;
    defer target.deinit();
    if (target.closest(".zxe-fold")) |mark| {
        mark.deinit();
        const line = m.text.lineAt(at.pos);
        const range: core.Model.FoldRange = (m.foldStartingAt(line) catch null) orelse for (m.folds.items) |f| {
            if (m.text.lineAt(f.from) == line) break .{ .start = line, .end = m.text.lineAt(f.to) };
        } else return;
        m.setFolded(&.{range}, !m.isFolded(line)) catch return;
        // Only so the page doesn't take the press for itself.
        self.drag = .{ .press = .{ .x = self.x, .y = self.y, .pos = m.primary().head } };
        v.redraw();
        return;
    }
    if (isTouch(e)) return;
    v.focus();
    capture(e);
    const first: Range = if (e.flag("shiftKey")) unitAt(m, .line, m.primary().anchor) else unitAt(m, .line, at.pos);
    self.drag = .{ .select = .{ .unit = .line, .first = first, .kept = &.{} } };
    self.track();
}

// --- Text from elsewhere --- //

// Ours is dragged with the pointer.
fn onDragStart(_: *Pointer, e: dom.Event) void {
    e.prevent();
}

fn onDragOver(self: *Pointer, e: dom.Event) void {
    const v = self.view;
    const b = v.buffer orelse return;
    if (b.model.options.read_only) return;
    e.prevent();
    self.place(e);
    self.over = if (v.hit(self.x, self.y)) |h| h.pos else null;
    v.redraw();
}

fn onDragLeave(self: *Pointer, _: dom.Event) void {
    self.over = null;
    self.view.redraw();
}

fn onDrop(self: *Pointer, e: dom.Event) void {
    const v = self.view;
    const b = v.buffer orelse return;
    self.over = null;
    if (b.model.options.read_only) return;
    e.prevent();
    self.place(e);
    v.redraw();
    const at = v.hit(self.x, self.y) orelse return;
    const data = (e.object().get(?js.Object, "dataTransfer") catch null) orelse return;
    defer data.deinit();
    const raw = data.callAlloc(js.String, gpa, "getData", .{"text/plain"}) catch return;
    defer gpa.free(raw);
    if (raw.len == 0) return;
    const text = core.Text.normalize(gpa, raw) catch return;
    defer gpa.free(text);
    b.model.edit(&.{.{ .from = at.pos, .to = at.pos, .insert = text }}, .{ .ranges = &.{.{ .anchor = at.pos, .head = at.pos + @as(u32, @intCast(text.len)) }}, .main = 0 }) catch return;
    v.focus();
    v.follow();
}
