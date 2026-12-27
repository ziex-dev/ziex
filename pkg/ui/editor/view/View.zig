/// The editor on the page. It shows one `Buffer` at a time, drawing only the rows in sight.
/// The text is an editable element, so keyboards on screens, input methods and screen readers
/// work as anywhere; what it would do to its content is done to the model instead, and drawn.
const View = @This();

const std = @import("std");
const core = @import("core");
const dom = @import("dom.zig");
const html = @import("html.zig");
const rows = @import("rows.zig");
const features = @import("features.zig");
const input = @import("input.zig");
const Pointer = @import("Pointer.zig");
const Find = @import("Find.zig");
const Prompt = @import("Prompt.zig");
const Completion = @import("Completion.zig");
const Tip = @import("Tip.zig");
const Buffer = @import("Buffer.zig");
const Command = core.Command;
const Range = core.Model.Range;
const Element = dom.Element;
const js = dom.js;
const gpa = dom.gpa;

pub const Highlighter = struct {
    ctx: ?*anyopaque = null,
    // May suspend, but only once it no longer needs the request.
    highlight: *const fn (?*anyopaque, arena: std.mem.Allocator, core.highlight.Request) anyerror!core.highlight.Response,
    // May suspend: it isn't called from what closed the text.
    close: ?*const fn (?*anyopaque, id: u32) void = null,

    const Closed = struct { highlighter: Highlighter, id: u32 };
    const Queue = std.ArrayList(Closed);

    var closed: Queue = .empty;
    var timer: dom.Timer(Queue, closeAll) = .{};

    pub fn forget(self: Highlighter, id: u32) void {
        if (self.close == null) return;
        closed.append(gpa, .{ .highlighter = self, .id = id }) catch return;
        timer.start(&closed, 0);
    }

    fn closeAll(queue: *Queue) void {
        while (queue.pop()) |c| c.highlighter.close.?(c.highlighter.ctx, c.id);
    }
};

// An app's own command, with a key and a place in the command palette.
pub const Action = struct {
    label: []const u8,
    mac: core.keymap.Binding,
    other: core.keymap.Binding,
    run: *const fn (?*anyopaque, *View) void,

    // `keys` as in `core.keymap`, e.g. `Mod-Enter`.
    pub fn init(comptime label: []const u8, comptime keys: []const u8, run_fn: *const fn (?*anyopaque, *View) void) Action {
        // Their command is never run.
        return .{ .label = label, .mac = core.keymap.parse(keys, true, .suggest), .other = core.keymap.parse(keys, false, .suggest), .run = run_fn };
    }
};

pub const Options = struct {
    ctx: ?*anyopaque = null,
    label: []const u8 = "Editor",
    highlighter: ?Highlighter = null,
    actions: []const Action = &.{},
    line_numbers: bool = true,
    folding: bool = true,
    guides: bool = true,
    active_line: bool = true,
    wrap: bool = false,
    // As tall as its text, up to what the page's styles allow.
    grows: bool = false,
    placeholder: []const u8 = "",
    // Tab goes to the next control on the page.
    tab_moves_focus: bool = false,
    // The selection, or the text around it, isn't what it was. For the text, see `Buffer.watcher`.
    moved: ?*const fn (?*anyopaque, *View) void = null,
    focused: ?*const fn (?*anyopaque, *View, bool) void = null,
    // Another file, or a link in a hover.
    open: ?*const fn (?*anyopaque, *View, features.Place) void = null,
    openLink: ?*const fn (?*anyopaque, *View, url: []const u8) void = null,
    // Instead of the provider's formatting.
    format: ?*const fn (?*anyopaque, *View) void = null,
};

const Shown = struct {
    el: Element,
    row: core.Display.Row,
    hash: u64 = 0,
    // Where each of its spans' text starts.
    starts: std.ArrayList(u32) = .empty,

    fn deinit(self: *Shown) void {
        self.el.remove();
        self.el.deinit();
        self.starts.deinit(gpa);
    }
};

const Reveal = enum { no, nearest, center };

options: Options,
mac: bool,
bindings: []const core.keymap.Binding,
buffer: ?*Buffer = null,

root: Element,
scroller: Element,
gutter: Element,
main: Element,
back: Element,
content: Element,
front: Element,
// Said to those who don't see it.
status: Element,
listeners: dom.Listeners = .{},
resizes: ?js.Object = null,
resize_callback: ?js.Callback = null,

// Of a character and a row, in pixels; and of what's in sight.
char_width: f64 = 8,
line_height: f64 = 20,
width: f64 = 0,
height: f64 = 0,
scroll_top: f64 = 0,
scroll_left: f64 = 0,
content_width: f64 = 0,

shown: std.ArrayList(Shown) = .empty,
first: u32 = 0,
hashes: struct { gutter: u64 = 0, back: u64 = 0, front: u64 = 0, blink: bool = false } = .{},
scheduled: ?js.Callback = null,
reveal: Reveal = .no,
focused: bool = false,
// What the page's selection was set to, or read as.
page_selection: ?Range = null,
page_stale: bool = true,
drawn_version: u32 = 0,

// The row an input method is writing in, which is left alone until it's done.
composing: ?u32 = null,
// The first of two strokes; its key is in `chord_key`.
chord: ?core.keymap.Stroke = null,
chord_key: [32]u8 = undefined,
copied: std.heap.ArenaAllocator,
last_copy: ?core.commands.Copied = null,

pointer: Pointer,
find: Find,
prompt: Prompt,
completion: Completion,
tip: Tip,
serial: u32 = 0,
places_serial: u32 = 0,

highlight_timer: dom.Timer(View, highlightLoop) = .{},
highlighting: bool = false,
// Destroyed while the highlighter was at work, which then frees it.
gone: bool = false,

// Extra rows drawn above and below what's in sight.
const overscan = 6;
// Between the gutter and the text; the same in editor.css.
const pad = 6;
// Texts up to this size are highlighted whole.
const whole_size = 256 * 1024;
const part_size = 32 * 1024;

// Those on the page, for answers that come after theirs is gone.
var alive: std.ArrayList(*View) = .empty;

// --- Life --- //

pub fn isAlive(view: *const View) bool {
    for (alive.items) |v| if (v == view) return true;
    return false;
}

pub fn mount(host: js.Value, options: Options) !*View {
    const self = try gpa.create(View);
    errdefer gpa.destroy(self);
    try alive.ensureUnusedCapacity(gpa, 1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const mac = dom.isMac(arena.allocator());
    const root: Element = .create("div", if (options.grows) "zxe zxe-grows" else "zxe");
    const scroller = root.add("div", "zxe-scroller");
    const gutter = scroller.add("div", "zxe-gutter");
    const main = scroller.add("div", "zxe-main");
    self.* = .{
        .options = options,
        .mac = mac,
        .bindings = if (mac) core.keymap.defaults.mac else core.keymap.defaults.other,
        .root = root,
        .scroller = scroller,
        .gutter = gutter,
        .main = main,
        .back = main.add("div", "zxe-back"),
        .content = main.add("div", "zxe-content"),
        .front = main.add("div", "zxe-front"),
        .status = root.add("div", "zxe-status"),
        .copied = .init(gpa),
        .pointer = .{ .view = self },
        .find = .{ .view = self },
        .prompt = .{ .view = self, .arena = .init(gpa) },
        .completion = .{ .view = self, .arena = .init(gpa) },
        .tip = .{ .view = self },
    };
    for ([_]Element{ gutter, self.back, self.front }) |el| el.attr("aria-hidden", "true");
    self.status.attr("role", "status");
    const c = self.content;
    c.attr("role", "textbox");
    c.attr("aria-multiline", "true");
    c.attr("aria-label", options.label);
    c.attr("tabindex", "0");
    c.attr("spellcheck", "false");
    c.attr("autocorrect", "off");
    c.attr("autocapitalize", "off");
    // Safari's predictions are compositions, and in the row's text.
    c.attr("writingsuggestions", "false");
    c.attr("translate", "no");
    // Grammar checkers put their own elements in what they check.
    c.attr("data-gramm", "false");
    if (options.placeholder.len > 0) main.attr("data-placeholder", options.placeholder);
    const parent: Element = .{ .h = host };
    parent.append(root);

    input.listen(self);
    self.pointer.listen();
    self.listeners.on(scroller, "scroll", self, onScroll, .{ .passive = true });
    self.listeners.on(c, "focus", self, onFocus, .{});
    self.listeners.on(c, "blur", self, onBlur, .{});
    self.watchSize();
    self.measure();
    alive.appendAssumeCapacity(self);
    return self;
}

pub fn destroy(self: *View) void {
    for (alive.items, 0..) |v, i| if (v == self) {
        _ = alive.swapRemove(i);
        break;
    };
    self.show(null);
    if (self.scheduled) |c| c.release();
    self.scheduled = null;
    if (self.resizes) |o| {
        o.call(void, "disconnect", .{}) catch {};
        o.deinit();
    }
    if (self.resize_callback) |c| c.release();
    self.listeners.deinit();
    self.highlight_timer.stop();
    self.pointer.deinit();
    self.find.deinit();
    self.prompt.deinit();
    self.completion.deinit();
    self.tip.deinit();
    self.copied.deinit();
    self.shown.deinit(gpa);
    self.root.remove();
    for ([_]Element{ self.root, self.scroller, self.gutter, self.main, self.back, self.content, self.front, self.status }) |el| el.deinit();
    if (self.highlighting) self.gone = true else gpa.destroy(self);
}

fn watchSize(self: *View) void {
    const Observer = js.global.get(js.Object, "ResizeObserver") catch return;
    defer Observer.deinit();
    const callback: js.Callback = .bind(self, struct {
        fn call(v: *View, _: []const js.Value) void {
            v.measure();
            v.redraw();
        }
    }.call, .{});
    self.resize_callback = callback;
    const o = Observer.new(.{callback}) catch return;
    o.call(void, "observe", .{self.scroller}) catch {};
    self.resizes = o;
    // The font may come later than the editor, and be of another width.
    const doc = dom.document();
    defer doc.deinit();
    const fonts = doc.get(js.Object, "fonts") catch return;
    defer fonts.deinit();
    self.listeners.on(.{ .h = fonts.value }, "loadingdone", self, struct {
        fn call(v: *View, _: dom.Event) void {
            v.measure();
            v.redraw();
        }
    }.call, .{});
}

fn measure(self: *View) void {
    const probe = self.content.add("div", "zxe-probe");
    defer {
        probe.remove();
        probe.deinit();
    }
    probe.set("textContent", &@as([100]u8, @splat('x')));
    const r = probe.rect();
    if (r.width > 0) self.char_width = r.width / 100;
    if (r.height > 0) self.line_height = r.height;
    self.width = self.scroller.number("clientWidth");
    self.height = self.scroller.number("clientHeight");
}

// Shows another file, where it was last left. The one before is kept as it is.
pub fn show(self: *View, buffer: ?*Buffer) void {
    if (self.buffer == buffer) return;
    _ = self.closeWidgets();
    self.composing = null;
    self.chord = null;
    if (self.buffer) |old| {
        old.view = null;
        old.scroll_top = self.scroll_top;
        old.scroll_left = self.scroll_left;
    }
    self.buffer = null;
    for (self.shown.items) |*s| s.deinit();
    self.shown.clearRetainingCapacity();
    self.hashes = .{};
    self.first = 0;
    self.content_width = 0;
    self.page_selection = null;
    self.page_stale = true;
    self.reveal = .no;
    const b = buffer orelse return;
    if (b.view) |other| other.show(null);
    self.buffer = b;
    b.view = self;
    self.content.attr("contenteditable", if (b.model.options.read_only) "false" else "true");
    self.content.attr("aria-readonly", if (b.model.options.read_only) "true" else "false");
    var buf: [16]u8 = undefined;
    self.root.style("--zxe-tab", std.mem.print(&buf, "{d}", .{b.model.display.tab}) catch "4");
    self.scroll_top = b.scroll_top;
    self.scroll_left = b.scroll_left;
    self.find.textChanged();
    self.draw();
    self.scroller.set("scrollTop", b.scroll_top);
    self.scroller.set("scrollLeft", b.scroll_left);
    self.highlightSoon();
    if (self.options.moved) |f| f(self.options.ctx, self);
}

pub fn focus(self: *View) void {
    self.content.focus();
}

// To those who see it, by the cursor; to the others, by their screen reader.
pub fn say(self: *View, text: []const u8) void {
    self.announce(text);
    self.tip.giveMessage(text);
}

pub fn announce(self: *View, text: []const u8) void {
    self.status.set("textContent", text);
}

fn onFocus(self: *View, _: dom.Event) void {
    self.focused = true;
    self.page_stale = true;
    self.root.toggle("zxe-focused", true);
    self.redraw();
    if (self.options.focused) |f| f(self.options.ctx, self, true);
}

fn onBlur(self: *View, _: dom.Event) void {
    self.focused = false;
    self.chord = null;
    self.root.toggle("zxe-focused", false);
    self.completion.close();
    self.tip.closeSignature();
    self.redraw();
    if (self.options.focused) |f| f(self.options.ctx, self, false);
}

fn onScroll(self: *View, _: dom.Event) void {
    const top = self.scroller.number("scrollTop");
    const left = self.scroller.number("scrollLeft");
    // The browser rounds what it was told.
    if (@abs(top - self.scroll_top) < 1 and @abs(left - self.scroll_left) < 1) return;
    self.scroll_top = top;
    self.scroll_left = left;
    self.tip.closeHover();
    self.completion.close();
    self.tip.closeSignature();
    self.draw();
    self.highlightSoon();
}

// --- The model said --- //

pub fn textChanged(self: *View) void {
    self.find.textChanged();
    self.tip.closeHover();
    self.highlightSoon();
    self.redraw();
    if (self.options.moved) |f| f(self.options.ctx, self);
}

pub fn selectionChanged(self: *View) void {
    self.redraw();
    if (self.options.moved) |f| f(self.options.ctx, self);
}

// --- Commands --- //

// Whether there was something to do.
pub fn run(self: *View, command: Command) bool {
    const b = self.buffer orelse return false;
    const m = &b.model;
    switch (command) {
        .cut, .copy => {
            const doc = dom.document();
            defer doc.deinit();
            self.focus();
            return doc.call(bool, "execCommand", .{@tagName(command)}) catch false;
        },
        .paste => return input.pasteFromClipboard(self),
        .find, .replace => self.find.open(command == .replace),
        .find_next, .find_previous => return self.find.step(command == .find_next),
        .find_with_selection => self.find.take(),
        .close_widgets => return self.closeWidgets() or self.do(.single_cursor),
        .go_to_line => self.prompt.askLine(),
        .command_palette => self.prompt.commands(),
        .go_to_symbol => return self.prompt.symbols(),
        .rename => return self.prompt.rename(),
        .quick_fix => return self.prompt.actions(),
        .next_problem, .previous_problem => return self.stepProblem(command == .next_problem),
        .suggest => return self.completion.ask(null, true),
        .signature_help => return self.tip.askSignature(null),
        .show_hover => return self.tip.askHover(m.primary().head),
        .go_to_definition => return self.goTo(.definition),
        .go_to_type_definition => return self.goTo(.type_definition),
        .go_to_implementation => return self.goTo(.implementation),
        .find_references => return self.goTo(.references),
        .format => {
            if (self.options.format) |f| f(self.options.ctx, self) else return self.askFormat(false);
        },
        .format_selection => return self.askFormat(true),
        .toggle_word_wrap => {
            self.options.wrap = !self.options.wrap;
            self.reveal = .nearest;
            self.redraw();
        },
        .toggle_tab_moves_focus => {
            self.options.tab_moves_focus = !self.options.tab_moves_focus;
            self.say(if (self.options.tab_moves_focus) "Tab moves focus" else "Tab indents");
        },
        .scroll_line_up, .scroll_line_down => self.scrollBy(if (command == .scroll_line_up) -self.line_height else self.line_height),
        .center_cursor => {
            self.reveal = .center;
            self.redraw();
        },
        else => return self.do(command),
    }
    return true;
}

fn do(self: *View, command: Command) bool {
    const b = self.buffer orelse return false;
    b.model.now = @intFromFloat(dom.now());
    const page: u32 = @intFromFloat(@max(self.height / self.line_height - 1, 1));
    const before = b.model.version;
    const done = core.commands.run(&b.model, command, page) catch return false;
    if (done) {
        self.follow();
        switch (command) {
            .delete_left, .delete_right => if (b.model.version != before) self.completion.typed(null),
            else => self.completion.movedAway(),
        }
        self.tip.cursorMoved();
    }
    return done;
}

// Text from the keyboard.
pub fn insertText(self: *View, text: []const u8) void {
    const b = self.buffer orelse return;
    b.model.now = @intFromFloat(dom.now());
    self.completion.commit(text);
    core.commands.insert(&b.model, text) catch return;
    self.follow();
    self.completion.typed(text);
    self.tip.typed(text);
}

// Brings the cursor in sight the next time it's drawn.
pub fn follow(self: *View) void {
    self.pointer.touched = false;
    if (self.reveal == .no) self.reveal = .nearest;
    self.redraw();
}

pub fn closeWidgets(self: *View) bool {
    var any = false;
    if (self.completion.active()) {
        self.completion.close();
        return true;
    }
    if (self.tip.close()) any = true;
    if (self.prompt.close()) any = true;
    if (self.find.close()) any = true;
    return any;
}

pub fn select(self: *View, from: u32, to: u32, how: enum { nearest, center }) void {
    const b = self.buffer orelse return;
    const text = &b.model.text;
    b.model.selectOne(.{ .anchor = text.boundary(from), .head = text.boundary(to) }) catch return;
    self.completion.movedAway();
    // In the middle only when it's not already in sight.
    const row = b.model.display.rowOf(text, b.model.primary().head);
    const y = @as(f64, @floatFromInt(row)) * self.line_height;
    const seen = y >= self.scroll_top and y + self.line_height <= self.scroll_top + self.height;
    self.reveal = if (how == .center and !seen) .center else .nearest;
    self.redraw();
}

fn stepProblem(self: *View, forward: bool) bool {
    const b = self.buffer orelse return false;
    const list = b.problems.items;
    if (list.len == 0) {
        self.say("No problems");
        return true;
    }
    const at = b.model.primary().head;
    var found = if (forward) list[0] else list[list.len - 1];
    if (forward) {
        for (list) |p| if (p.from > at) {
            found = p;
            break;
        };
    } else {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            if (list[i].from < at) {
                found = list[i];
                break;
            }
        }
    }
    self.select(found.from, found.from, .center);
    self.draw();
    self.tip.showProblems(found.from);
    self.announce(found.message);
    return true;
}

// --- Asking the provider --- //

pub fn ticket(self: *View) features.Ticket {
    self.serial +%= 1;
    const b = self.buffer.?;
    return .{ .buffer = b.id, .version = b.model.version, .serial = self.serial };
}

// Whether the text is still what an answer is about.
pub fn isCurrent(self: *const View, t: features.Ticket) bool {
    const b = self.buffer orelse return false;
    return b.id == t.buffer and b.model.version == t.version;
}

pub fn provides(self: *const View, feature: features.Feature) ?features.Provider {
    const b = self.buffer orelse return null;
    const p = b.provider orelse return null;
    return if (p.supports(p.ctx, b, feature)) p else null;
}

pub fn goTo(self: *View, feature: features.Feature) bool {
    const p = self.provides(feature) orelse return false;
    const f = p.find orelse return false;
    const t = self.ticket();
    self.places_serial = t.serial;
    f(p.ctx, self, t, feature, self.buffer.?.model.primary().head);
    return true;
}

pub fn givePlaces(self: *View, t: features.Ticket, feature: features.Feature, places: []const features.Place) void {
    if (!self.isCurrent(t) or t.serial != self.places_serial) return;
    if (places.len == 0) return self.say(switch (feature) {
        .references => "No references found",
        .implementation => "No implementations found",
        .type_definition => "No type definition found",
        else => "No definition found",
    });
    if (places.len == 1) return self.visit(places[0]);
    self.prompt.places(places);
}

pub fn visit(self: *View, place: features.Place) void {
    const b = self.buffer orelse return;
    if (std.mem.eql(u8, place.uri, b.uri)) {
        const pos = b.posOf(place);
        self.select(pos, pos, .center);
        self.focus();
    } else if (self.options.open) |f| f(self.options.ctx, self, place);
}

fn askFormat(self: *View, selection: bool) bool {
    const p = self.provides(if (selection) .format_range else .format) orelse return false;
    const f = p.format orelse return false;
    const b = self.buffer.?;
    const r = b.model.primary();
    f(p.ctx, self, self.ticket(), if (selection) .{ .from = r.from(), .to = r.to() } else null);
    return true;
}

pub fn giveFormat(self: *View, t: features.Ticket, changes: []const core.Model.Change) void {
    if (!self.isCurrent(t)) return;
    self.edit(changes);
}

// Changes made for the user, with the cursor kept in sight.
pub fn edit(self: *View, changes: []const core.Model.Change) void {
    const b = self.buffer orelse return;
    b.model.edit(changes, .{}) catch return;
    self.follow();
}

// --- Highlighting --- //

pub fn highlightSoon(self: *View) void {
    if (self.options.highlighter == null or self.highlighting or self.highlight_timer.running()) return;
    const b = self.buffer orelse return;
    if (self.wanted(b) == null) return;
    self.highlight_timer.start(self, 0);
}

// The part that should be highlighted and isn't.
fn wanted(self: *const View, b: *const Buffer) ?features.Span {
    const text = &b.model.text;
    const n = text.len();
    const stale = !b.known or b.unsent.items.len > 0;
    if (n <= whole_size) return if (stale or b.highlighted == null) .{ .from = 0, .to = n } else null;
    const seen = self.inSight(b);
    if (!stale) if (b.highlighted) |h| if (h.from <= seen.from and h.to >= seen.to) return null;
    return .{ .from = text.lineStart(text.lineAt(seen.from -| part_size)), .to = text.lineEnd(text.lineAt(@min(n, seen.to + part_size))) };
}

fn inSight(self: *const View, b: *const Buffer) features.Span {
    const m = &b.model;
    const count = m.display.count(&m.text);
    const top: u32 = @intFromFloat(@max(self.scroll_top / self.line_height, 0));
    const last: u32 = top + @as(u32, @intFromFloat(@max(self.height / self.line_height, 0))) + 1;
    return .{ .from = m.display.row(&m.text, @min(top, count - 1)).from, .to = m.display.row(&m.text, @min(last, count - 1)).to };
}

fn highlightLoop(self: *View) void {
    const h = self.options.highlighter orelse return;
    self.highlighting = true;
    var failed: u32 = 0;
    while (!self.gone and failed < 3) {
        const b = self.buffer orelse break;
        const part = self.wanted(b) orelse break;
        self.highlightPart(h, b, part) catch |err| {
            std.log.warn("editor: highlighting: {t}", .{err});
            failed += 1;
        };
    }
    self.highlighting = false;
    if (self.gone) gpa.destroy(self);
}

fn highlightPart(self: *View, h: Highlighter, asked: *Buffer, part: features.Span) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = asked.id;
    // Taken first: what is typed meanwhile is for the next time.
    var sent = asked.unsent;
    asked.unsent = .empty;
    defer {
        for (sent.items) |batch| core.change.free(gpa, batch);
        sent.deinit(gpa);
    }
    const known = asked.known;
    const whole = asked.model.text.len() <= whole_size;
    asked.known = true;
    asked.highlighter = h;
    const result = h.highlight(h.ctx, arena, .{
        .id = id,
        .language = asked.model.language.id,
        .text = if (known) null else asked.model.text.all(),
        .edits = sent.items,
        .from = part.from,
        .to = part.to,
    });
    // It may be another file's turn by now, or this one's end.
    if (self.gone) return;
    const b = self.buffer orelse return;
    if (b.id != id) return;
    const r = result catch |err| {
        b.unknown();
        return err;
    };
    if (r.unknown) {
        b.unknown();
        return if (known) {} else error.TextNotKept;
    }
    const m = &b.model;
    if (whole) {
        try m.syntax.set(gpa, r.tokens);
        for (b.unsent.items) |batch| m.syntax.map(batch);
    } else if (b.unsent.items.len == 0) {
        const inside = try arena.dupe(core.tokens.Token, r.tokens);
        var n: usize = 0;
        for (inside) |t| {
            const from = @max(t.from, part.from);
            const to = @min(t.to, part.to);
            if (from >= to) continue;
            inside[n] = .{ .from = from, .to = to, .kind = t.kind, .modifiers = t.modifiers };
            n += 1;
        }
        try m.syntax.replace(gpa, part.from, part.to, inside[0..n]);
    }
    b.highlighted = part;
    if (b.unsent.items.len == 0) if (r.folds) |folds| try m.setFoldRanges(folds);
    self.redraw();
}

// --- Places on the page --- //

fn rowHeight(self: *const View, row: u32) f64 {
    return @as(f64, @floatFromInt(row)) * self.line_height;
}

fn isAscii(bytes: []const u8) bool {
    for (bytes) |c| if (c >= 0x80) return false;
    return true;
}

// Where `pos` is from the left of its row, which is `row`.
fn xOf(self: *View, m: *const core.Model, index: u32, row: core.Display.Row, pos: u32) f64 {
    const before = m.text.slice(row.from, @max(row.from, pos));
    const columns: f64 = @floatFromInt(m.display.columns(before));
    // Only the browser knows how wide other characters came out.
    if (!isAscii(before)) if (self.pageX(index, pos)) |x| return x;
    return pad + columns * self.char_width;
}

fn pageX(self: *View, index: u32, pos: u32) ?f64 {
    const place = self.pagePlace(index, pos) orelse return null;
    defer place.node.deinit();
    const doc = dom.document();
    defer doc.deinit();
    const range = doc.call(js.Object, "createRange", .{}) catch return null;
    defer range.deinit();
    // From the row's start, as an empty range has no place everywhere.
    range.call(void, "setStart", .{ self.shown.items[index - self.first].el, 0 }) catch return null;
    range.call(void, "setEnd", .{ place.node, place.offset }) catch return null;
    const r = dom.rectOf(range);
    return r.right() - self.content.rect().left;
}

const PagePlace = struct { node: js.Value, offset: u32 };

fn pagePlace(self: *View, index: u32, pos: u32) ?PagePlace {
    if (index < self.first or index - self.first >= self.shown.items.len) return null;
    const s = &self.shown.items[index - self.first];
    const nodes = s.el.object().get(js.Object, "childNodes") catch return null;
    defer nodes.deinit();
    if (s.starts.items.len == 0) return .{ .node = s.el.h.dup(), .offset = 0 };
    var i = s.starts.items.len - 1;
    while (i > 0 and s.starts.items[i] >= pos) i -= 1;
    const span = nodes.value.at(i);
    defer span.deinit();
    const text = (js.Object{ .value = span }).get(js.Object, "firstChild") catch return null;
    const start = s.starts.items[i];
    const units = core.unicode.utf16Len(self.buffer.?.model.text.slice(start, @max(start, pos)));
    return .{ .node = text.value, .offset = @intCast(units) };
}

// The position a place in the page's text is at.
pub fn posOfPage(self: *View, node: js.Value, offset: u32) ?u32 {
    const m = &(self.buffer orelse return null).model;
    if (self.shown.items.len == 0) return null;
    if (self.content.object().call(bool, "isSameNode", .{node}) catch false) {
        if (offset < self.shown.items.len) return self.shown.items[offset].row.from;
        return self.shown.items[self.shown.items.len - 1].row.to;
    }
    const doc = dom.document();
    defer doc.deinit();
    for (self.shown.items) |*s| {
        if (!s.el.contains(node)) continue;
        const range = doc.call(js.Object, "createRange", .{}) catch return null;
        defer range.deinit();
        range.call(void, "setStart", .{ s.el, 0 }) catch return null;
        range.call(void, "setEnd", .{ node, offset }) catch return null;
        const text = range.callAlloc(js.String, gpa, "toString", .{}) catch return null;
        defer gpa.free(text);
        return m.text.boundary(@min(s.row.from + @as(u32, @intCast(text.len)), s.row.to));
    }
    return null;
}

pub const Hit = struct {
    pos: u32,
    row: u32,
    // Columns from the left, wherever the text ends.
    col: u32,
    // Whether it's on the text, not after or below it.
    on_text: bool,
};

// The position nearest to a place in the window.
pub fn hit(self: *View, x: f64, y: f64) ?Hit {
    const m = &(self.buffer orelse return null).model;
    const r = self.main.rect();
    const count = m.display.count(&m.text);
    const at = @floor((y - r.top) / self.line_height);
    const index: u32 = @intFromFloat(std.math.clamp(at, 0, @as(f64, @floatFromInt(count - 1))));
    const row = m.display.row(&m.text, index);
    const left = @max(x - r.left - pad, 0) / self.char_width;
    const bytes = m.text.slice(row.from, row.to);
    const inside = at >= 0 and at < @as(f64, @floatFromInt(count));
    const col: u32 = @intFromFloat(@min(@round(left), 1e6));
    if (!isAscii(bytes)) if (self.caretAt(x, @max(@min(y, r.top + self.rowHeight(index + 1) - 1), r.top + self.rowHeight(index) + 1))) |pos| {
        if (pos >= row.from and pos <= row.to) return .{ .pos = pos, .row = index, .col = col, .on_text = inside and pos < row.to };
    };
    // To the nearer edge of a character that is several columns wide.
    const under = m.display.posAtColumn(&m.text, row, @intFromFloat(@min(@floor(left), 1e6)));
    const next: u32 = if (under < row.to) @intCast(row.from + core.unicode.nextGrapheme(bytes, under - row.from)) else under;
    const a: f64 = @floatFromInt(m.display.columns(m.text.slice(row.from, under)));
    const b: f64 = @floatFromInt(m.display.columns(m.text.slice(row.from, next)));
    const crosses = next == row.to and !row.last;
    return .{ .pos = if (left > (a + b) / 2 and !crosses) next else under, .row = index, .col = col, .on_text = inside and left <= @as(f64, @floatFromInt(m.display.columns(bytes))) };
}

fn caretAt(self: *View, x: f64, y: f64) ?u32 {
    const doc = dom.document();
    defer doc.deinit();
    if (doc.call(?js.Object, "caretPositionFromPoint", .{ x, y }) catch null) |p| {
        defer p.deinit();
        const node = (p.get(?js.Object, "offsetNode") catch null) orelse return null;
        defer node.deinit();
        return self.posOfPage(node.value, p.get(u32, "offset") catch 0);
    }
    const p = (doc.call(?js.Object, "caretRangeFromPoint", .{ x, y }) catch null) orelse return null;
    defer p.deinit();
    const node = p.get(js.Object, "startContainer") catch return null;
    defer node.deinit();
    return self.posOfPage(node.value, p.get(u32, "startOffset") catch 0);
}

// Where `pos` is in the window: one row tall, without a width.
pub fn placeOf(self: *View, pos: u32) dom.Rect {
    const m = &(self.buffer orelse return .{}).model;
    const index = m.display.rowOf(&m.text, pos);
    const r = self.main.rect();
    return .{ .left = r.left + self.xOf(m, index, m.display.row(&m.text, index), pos), .top = r.top + self.rowHeight(index), .height = self.line_height };
}

pub fn scrollBy(self: *View, dy: f64) void {
    self.scroller.set("scrollTop", self.scroll_top + dy);
}

// --- Drawing --- //

// Before the browser next paints.
pub fn redraw(self: *View) void {
    if (self.scheduled != null) return;
    const callback: js.Callback = .bind(self, struct {
        fn call(v: *View, _: []const js.Value) void {
            v.scheduled = null;
            v.draw();
        }
    }.call, .{ .once = true });
    self.scheduled = callback;
    js.global.call(void, "requestAnimationFrame", .{callback}) catch {};
}

// Now, if it was to be drawn.
pub fn settle(self: *View) void {
    if (self.scheduled != null) self.draw();
}

pub fn draw(self: *View) void {
    const b = self.buffer orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    self.drawAll(b, arena_state.allocator()) catch |err| std.log.warn("editor: drawing: {t}", .{err});
}

fn drawAll(self: *View, b: *Buffer, arena: std.mem.Allocator) !void {
    const m = &b.model;
    const digits = std.math.log10_int(@max(m.text.lineCount(), 10)) + 1;
    const gutter_width: f64 = (if (self.options.line_numbers) @as(f64, @floatFromInt(@max(digits, 2))) * self.char_width + 18 else 0) + (if (self.options.folding) @as(f64, 18) else 0);
    const room = @max(self.width - gutter_width - 2 * pad, 0);
    try m.setWrap(if (self.options.wrap and self.width > 0) @intFromFloat(@max(@floor(room / self.char_width), 10)) else null);
    if (self.options.wrap) self.content_width = 0;

    const count = m.display.count(&m.text);
    const total = self.rowHeight(count);
    self.root.px("--zxe-gutter", gutter_width);
    self.main.px("height", total);
    if (self.options.grows) {
        self.scroller.px("height", total);
        self.height = @min(total, self.scroller.number("clientHeight"));
    }
    try self.scrollToCursor(m, gutter_width);

    const top: u32 = @intFromFloat(@max(@floor(self.scroll_top / self.line_height), 0));
    const seen: u32 = @intFromFloat(@ceil(@max(self.height, self.line_height) / self.line_height));
    const from = @min(top, count - 1) -| overscan;
    const to = @min(count, top + seen + overscan + 1);
    try self.drawRows(b, arena, from, @max(to, from + 1));
    if (self.options.line_numbers or self.options.folding) try self.drawGutter(m, arena);
    try self.drawBack(b, arena);
    try self.drawFront(m, arena);
    self.drawn_version = m.version;
    self.main.toggle("zxe-empty", m.text.len() == 0);
    self.syncPage(m);
}

fn scrollToCursor(self: *View, m: *const core.Model, gutter_width: f64) !void {
    const how = self.reveal;
    if (how == .no or self.height <= 0) return;
    self.reveal = .no;
    const head = m.primary().head;
    const index = m.display.rowOf(&m.text, head);
    const y = self.rowHeight(index);
    var top = self.scroll_top;
    if (how == .center) {
        top = y - (self.height - self.line_height) / 2;
    } else {
        // A few rows of what's around it too, if there is room.
        const margin = @min(@floor(self.height / self.line_height / 3), 3) * self.line_height;
        if (y < top + margin) top = y - margin;
        if (y + self.line_height > top + self.height - margin) top = y + self.line_height - self.height + margin;
    }
    top = std.math.clamp(top, 0, @max(self.rowHeight(m.display.count(&m.text)) - self.height, 0));
    const x = self.xOf(m, index, m.display.row(&m.text, index), head);
    const room = self.width - gutter_width;
    const side = @min(self.char_width * 4, room / 4);
    var left = self.scroll_left;
    if (x < left + side) left = @max(x - side, 0);
    if (x + side > left + room) left = x + side - room;
    if (self.options.wrap) left = 0;
    if (left != self.scroll_left) {
        // It can only scroll as far as it is wide.
        self.content_width = @max(self.content_width, x + side);
        self.main.px("min-width", self.content_width);
        self.scroller.set("scrollLeft", left);
        self.scroll_left = left;
    }
    if (top != self.scroll_top) {
        self.scroller.set("scrollTop", top);
        self.scroll_top = top;
    }
}

fn drawRows(self: *View, b: *Buffer, arena: std.mem.Allocator, from: u32, to: u32) !void {
    const m = &b.model;
    // Rows that stay in sight keep their elements.
    const overlap = from < self.first + self.shown.items.len and to > self.first;
    if (!overlap) {
        for (self.shown.items) |*s| s.deinit();
        self.shown.clearRetainingCapacity();
        self.first = from;
    }
    while (self.shown.items.len > 0 and self.first < from) {
        var s = self.shown.orderedRemove(0);
        s.deinit();
        self.first += 1;
    }
    while (self.first + self.shown.items.len > to) {
        var s = self.shown.pop().?;
        s.deinit();
    }
    try self.shown.ensureTotalCapacity(gpa, to - from + 1);
    while (self.first > from) {
        const el: Element = .create("div", "zxe-row");
        if (self.shown.items.len > 0) self.content.call("insertBefore", .{ el, self.shown.items[0].el }) else self.content.append(el);
        self.shown.insertAssumeCapacity(0, .{ .el = el, .row = undefined });
        self.first -= 1;
    }
    while (self.first + self.shown.items.len < to) self.shown.appendAssumeCapacity(.{ .el = self.content.add("div", "zxe-row"), .row = undefined });

    var marks: std.ArrayList(rows.Mark) = .empty;
    var widest = self.content_width;
    for (self.shown.items, from..) |*s, i| {
        const index: u32 = @intCast(i);
        s.row = m.display.row(&m.text, index);
        if (self.composing == index) continue;
        marks.clearRetainingCapacity();
        for (b.marks.items) |mark| if (mark.from < s.row.to and mark.to > s.row.from) try marks.append(arena, mark);
        for (b.problems.items) |p| {
            if (p.from > s.row.to or p.to < s.row.from) continue;
            // Something to see, even for a problem that is between two characters.
            var mark: rows.Mark = .{ .from = p.from, .to = p.to, .class = problemClass(p) };
            if (mark.from == mark.to) {
                if (mark.to < s.row.to) mark.to += core.unicode.decode(m.text.all(), mark.to).len else if (mark.from > s.row.from) mark.from = @intCast(mark.from - core.unicode.decodeBefore(m.text.all(), mark.from).len);
            }
            if (mark.from < s.row.to and mark.to > s.row.from) try marks.append(arena, mark);
        }
        var aw: std.Io.Writer.Allocating = .init(arena);
        s.starts.clearRetainingCapacity();
        try rows.write(&aw.writer, .{ .text = &m.text, .from = s.row.from, .to = s.row.to, .syntax = &m.syntax, .semantic = &m.semantic, .marks = marks.items }, gpa, &s.starts);
        const folded = s.row.last and m.isFolded(s.row.line);
        const hash = std.hash.Wyhash.hash(@intFromBool(folded), aw.written());
        if (!self.options.wrap) widest = @max(widest, @as(f64, @floatFromInt(m.display.columns(m.text.slice(s.row.from, s.row.to)))) * self.char_width + 4 * pad);
        if (hash == s.hash) continue;
        s.hash = hash;
        s.el.html(aw.written());
        s.el.toggle("zxe-folded", folded);
        self.page_stale = true;
    }
    if (widest != self.content_width or self.options.wrap) {
        self.content_width = widest;
        self.main.px("min-width", widest);
    }
    self.content.px("top", self.rowHeight(from));
}

fn problemClass(p: features.Problem) []const u8 {
    if (p.unnecessary) return "zxe-unnecessary";
    if (p.deprecated) return "tok-deprecated";
    return switch (p.severity) {
        .@"error" => "zxe-error",
        .warning => "zxe-warning",
        .info => "zxe-info",
        .hint => "zxe-hint",
    };
}

fn put(el: Element, last: *u64, text: []const u8) bool {
    // Never what a new element starts with.
    const hash = std.hash.Wyhash.hash(1, text);
    if (hash == last.*) return false;
    last.* = hash;
    el.html(text);
    return true;
}

fn drawGutter(self: *View, m: *core.Model, arena: std.mem.Allocator) !void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const current = m.text.lineAt(m.primary().head);
    const folds = if (self.options.folding) try m.foldRanges() else &.{};
    var f: usize = 0;
    try w.print("<div style=\"height:{d:.2}px\"></div>", .{self.rowHeight(self.first)});
    for (self.shown.items) |s| {
        try w.writeAll(if (s.row.line == current) "<div class=\"zxe-line zxe-current\">" else "<div class=\"zxe-line\">");
        if (s.row.first) {
            if (self.options.line_numbers) try w.print("<span>{d}</span>", .{s.row.line + 1});
            while (f < folds.len and folds[f].start < s.row.line) f += 1;
            const folded = m.isFolded(s.row.line);
            if (folded or (f < folds.len and folds[f].start == s.row.line)) try w.writeAll(if (folded) "<i class=\"zxe-fold zxe-closed\"></i>" else "<i class=\"zxe-fold\"></i>");
        }
        try w.writeAll("</div>");
    }
    _ = put(self.gutter, &self.hashes.gutter, aw.written());
}

fn box(w: *std.Io.Writer, class: []const u8, left: f64, top: f64, width: f64, height: f64) !void {
    try w.print("<div class=\"{s}\" style=\"left:{d:.2}px;top:{d:.2}px;width:{d:.2}px;height:{d:.2}px\"></div>", .{ class, left, top, width, height });
}

// A box on each row in sight that `[from, to)` is on.
fn boxes(self: *View, m: *const core.Model, w: *std.Io.Writer, class: []const u8, from: u32, to: u32) !void {
    for (self.shown.items, self.first..) |s, i| {
        const goes_on = to > s.row.to;
        if (to <= s.row.from or from > s.row.to or (from == s.row.to and !goes_on)) continue;
        const index: u32 = @intCast(i);
        const left = self.xOf(m, index, s.row, @max(from, s.row.from));
        var right = self.xOf(m, index, s.row, @min(to, s.row.to));
        // The line's end is part of it too.
        if (goes_on and s.row.last) right += self.char_width / 2;
        if (right > left) try box(w, class, left, self.rowHeight(index), right - left, self.line_height);
    }
}

// Behind the text: the current line, selections, matches and brackets.
fn drawBack(self: *View, b: *Buffer, arena: std.mem.Allocator) !void {
    const m = &b.model;
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    if (self.shown.items.len == 0) return;
    const start = self.shown.items[0].row.from;
    const end = self.shown.items[self.shown.items.len - 1].row.to;
    const one = m.ranges().len == 1 and m.primary().empty();
    if (self.options.active_line and one) {
        const line = m.text.lineAt(m.primary().head);
        for (self.shown.items, self.first..) |s, i| {
            if (s.row.line == line) try w.print("<div class=\"zxe-active\" style=\"top:{d:.2}px;height:{d:.2}px\"></div>", .{ self.rowHeight(@intCast(i)), self.line_height });
        }
    }
    if (self.options.guides) try self.drawGuides(m, w);
    for (self.find.inside(start, end)) |s| {
        const r = m.primary();
        try self.boxes(m, w, if (s.from == r.from() and s.to == r.to()) "zxe-match zxe-found" else "zxe-match", s.from, s.to);
    }
    if (!self.find.isOpen()) try self.drawSame(m, w, start, end);
    for (m.ranges()) |r| if (!r.empty() and r.to() >= start and r.from() <= end) try self.boxes(m, w, "zxe-selection", r.from(), r.to());
    if (one) if (m.bracketsAt(m.primary().head)) |k| {
        try self.boxes(m, w, "zxe-bracket", k.open, k.open + k.open_len);
        try self.boxes(m, w, "zxe-bracket", k.close, k.close + k.close_len);
    };
    _ = put(self.back, &self.hashes.back, aw.written());
}

// A line for each level of indentation; empty lines take that of the text around them.
fn drawGuides(self: *View, m: *const core.Model, w: *std.Io.Writer) !void {
    const unit = @max(m.options.tab_size, 1);
    for (self.shown.items, self.first..) |s, i| {
        if (!s.row.first) continue;
        var levels: u32 = 0;
        if (!m.text.isBlank(s.row.line)) {
            levels = std.math.divCeil(u32, m.display.columns(m.text.indentOf(s.row.line)), unit) catch 0;
        } else {
            var around: [2]u32 = .{ 0, 0 };
            var up = s.row.line;
            for (0..200) |_| {
                if (up == 0) break;
                up -= 1;
                if (m.text.isBlank(up)) continue;
                around[0] = m.display.columns(m.text.indentOf(up));
                break;
            }
            var down = s.row.line + 1;
            for (0..200) |_| {
                if (down >= m.text.lineCount()) break;
                if (!m.text.isBlank(down)) {
                    around[1] = m.display.columns(m.text.indentOf(down));
                    break;
                }
                down += 1;
            }
            levels = std.math.divCeil(u32, @max(around[0], around[1]), unit) catch 0;
            if (around[0] != around[1]) levels = @min(levels, @min(around[0], around[1]) / unit + 1);
        }
        for (0..levels) |l| try w.print("<div class=\"zxe-guide\" style=\"left:{d:.2}px;top:{d:.2}px;height:{d:.2}px\"></div>", .{ pad + @as(f64, @floatFromInt(l * unit)) * self.char_width, self.rowHeight(@intCast(i)), self.line_height });
    }
}

// Where else the selected word is.
fn drawSame(self: *View, m: *const core.Model, w: *std.Io.Writer, start: u32, end: u32) !void {
    const r = m.primary();
    if (m.ranges().len != 1 or r.to() - r.from() < 2 or r.to() - r.from() > 200) return;
    const word = m.selectedText(r);
    if (std.mem.findScalar(u8, word, '\n') != null or std.mem.trim(u8, word, " \t").len == 0) return;
    var at = start;
    while (std.mem.findPos(u8, m.text.slice(0, end), at, word)) |found| {
        const from: u32 = @intCast(found);
        at = from + @as(u32, @intCast(word.len));
        if (from != r.from()) try self.boxes(m, w, "zxe-same", from, at);
    }
}

fn drawFront(self: *View, m: *const core.Model, arena: std.mem.Allocator) !void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    for (m.ranges(), 0..) |r, i| try self.cursorAt(m, &aw.writer, if (i == m.sel.main) "zxe-cursor" else "zxe-cursor zxe-other", r.head);
    if (self.pointer.dropAt()) |pos| try self.cursorAt(m, &aw.writer, "zxe-cursor zxe-drop", pos);
    if (!put(self.front, &self.hashes.front, aw.written())) return;
    // Starts blinking anew, so it's seen while it moves.
    self.hashes.blink = !self.hashes.blink;
    self.front.toggle("zxe-blink-a", self.hashes.blink);
    self.front.toggle("zxe-blink-b", !self.hashes.blink);
}

fn cursorAt(self: *View, m: *const core.Model, w: *std.Io.Writer, class: []const u8, pos: u32) !void {
    const index = m.display.rowOf(&m.text, pos);
    if (index < self.first or index >= self.first + self.shown.items.len) return;
    const row = self.shown.items[index - self.first].row;
    try w.print("<div class=\"{s}\" style=\"left:{d:.2}px;top:{d:.2}px;height:{d:.2}px\"></div>", .{ class, self.xOf(m, index, row, pos), self.rowHeight(index), self.line_height });
}

// Puts the page's selection where the main one is, for input methods and screen readers.
fn syncPage(self: *View, m: *const core.Model) void {
    if (!self.focused or self.pointer.touched or self.composing != null or self.shown.items.len == 0 or !self.content.isFocused()) return;
    const start = self.shown.items[0].row.from;
    const end = self.shown.items[self.shown.items.len - 1].row.to;
    const r = m.primary();
    const want: Range = .{ .anchor = std.math.clamp(r.anchor, start, end), .head = std.math.clamp(r.head, start, end) };
    if (!self.page_stale) if (self.page_selection) |now| if (now.eql(want)) return;
    const anchor = self.pagePlace(self.clampRow(m, want.anchor), want.anchor) orelse return;
    defer anchor.node.deinit();
    const head = self.pagePlace(self.clampRow(m, want.head), want.head) orelse return;
    defer head.node.deinit();
    const sel = js.global.call(js.Object, "getSelection", .{}) catch return;
    defer sel.deinit();
    self.page_selection = want;
    self.page_stale = false;
    sel.call(void, "setBaseAndExtent", .{ anchor.node, anchor.offset, head.node, head.offset }) catch {};
}

fn clampRow(self: *const View, m: *const core.Model, pos: u32) u32 {
    const last: u32 = @intCast(self.first + self.shown.items.len - 1);
    return std.math.clamp(m.display.rowOf(&m.text, pos), self.first, last);
}
