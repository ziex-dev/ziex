// Keys, typing, input methods and the clipboard.
const std = @import("std");
const core = @import("core");
const dom = @import("dom.zig");
const View = @import("View.zig");
const Command = core.Command;
const keymap = core.keymap;
const js = dom.js;
const gpa = dom.gpa;

pub fn listen(view: *View) void {
    const l = &view.listeners;
    const c = view.content;
    l.on(c, "keydown", view, onKeyDown, .{});
    l.on(c, "beforeinput", view, onBeforeInput, .{});
    l.on(c, "input", view, onInput, .{});
    l.on(c, "compositionstart", view, onCompositionStart, .{});
    l.on(c, "compositionend", view, onCompositionEnd, .{});
    l.on(c, "copy", view, onCopy, .{});
    l.on(c, "cut", view, onCut, .{});
    l.on(c, "paste", view, onPaste, .{});
    const doc = dom.document();
    defer doc.deinit();
    l.on(.{ .h = doc.value }, "selectionchange", view, onSelectionChange, .{});
}

pub fn strokeOf(e: dom.Event, buf: *[32]u8, arena: std.mem.Allocator) keymap.Stroke {
    return .{
        .mods = .{ .ctrl = e.flag("ctrlKey"), .shift = e.flag("shiftKey"), .alt = e.flag("altKey"), .meta = e.flag("metaKey") },
        .key = keymap.keyName(buf, e.string(arena, "key"), e.string(arena, "code")),
    };
}

fn onKeyDown(view: *View, e: dom.Event) void {
    if (view.composing != null or e.flag("isComposing") or e.number("keyCode") == 229) return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [32]u8 = undefined;
    const s = strokeOf(e, &buf, arena);
    for ([_][]const u8{ "shift", "control", "alt", "meta", "capslock", "altgraph" }) |k| if (std.mem.eql(u8, s.key, k)) return;
    // AltGr types characters and says it's Ctrl and Alt.
    if (e.object().call(bool, "getModifierState", .{"AltGraph"}) catch false) return;
    if (handle(view, s)) {
        e.prevent();
        e.stop();
    }
}

fn handle(view: *View, s: keymap.Stroke) bool {
    if (view.chord == null and view.completion.key(s)) return true;
    const pending = view.chord;
    view.chord = null;
    if (pending == null) for (view.options.actions) |a| {
        const b = if (view.mac) a.mac else a.other;
        if (b.second != null or !b.first.eql(s)) continue;
        a.run(view.options.ctx, view);
        return true;
    };
    switch (keymap.find(view.bindings, pending, s)) {
        // The second of two strokes types nothing, even when it's not one we know.
        .none => return pending != null,
        .wait => {
            const n = @min(s.key.len, view.chord_key.len);
            @memcpy(view.chord_key[0..n], s.key[0..n]);
            view.chord = .{ .mods = s.mods, .key = view.chord_key[0..n] };
            return true;
        },
        .command => |c| {
            const read_only = if (view.buffer) |b| b.model.options.read_only else true;
            if ((c == .tab or c == .outdent) and s.mods.meta == false and s.mods.ctrl == false and (view.options.tab_moves_focus or read_only)) return false;
            return view.run(c) or c != .close_widgets;
        },
    }
}

// What each kind of input does, for those a key didn't already do, as on touch screens.
const commands = std.StaticStringMap(Command).initComptime(.{
    .{ "insertLineBreak", .new_line },
    .{ "insertParagraph", .new_line },
    .{ "deleteContent", .delete_left },
    .{ "deleteContentBackward", .delete_left },
    .{ "deleteContentForward", .delete_right },
    .{ "deleteWordBackward", .delete_word_left },
    .{ "deleteWordForward", .delete_word_right },
    .{ "deleteSoftLineBackward", .delete_to_line_start },
    .{ "deleteSoftLineForward", .delete_to_line_end },
    .{ "deleteHardLineBackward", .delete_to_line_start },
    .{ "deleteHardLineForward", .delete_to_line_end },
    .{ "deleteEntireSoftLine", .delete_line },
    .{ "deleteByCut", .delete_left },
    .{ "insertTranspose", .transpose },
    .{ "historyUndo", .undo },
    .{ "historyRedo", .redo },
});

fn onBeforeInput(view: *View, e: dom.Event) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kind = e.string(arena, "inputType");
    // These go on in the page; what came of them is read back in `onInput`.
    if (view.composing != null or std.mem.eql(u8, kind, "insertCompositionText") or std.mem.eql(u8, kind, "deleteCompositionText")) return;
    e.prevent();
    takeTarget(view, e, kind);
    if (commands.get(kind)) |c| {
        _ = view.run(c);
        return;
    }
    if (!std.mem.startsWith(u8, kind, "insert")) return;
    var text = e.string(arena, "data");
    if (text.len == 0) if (e.object().get(?js.Object, "dataTransfer") catch null) |data| {
        defer data.deinit();
        text = data.callAlloc(js.String, arena, "getData", .{"text/plain"}) catch "";
    };
    if (text.len == 0) return;
    // Not typed, so nothing is closed or indented for it.
    if (std.mem.startsWith(u8, kind, "insertFrom") and !std.mem.eql(u8, kind, "insertFromComposition")) return paste(view, text);
    view.insertText(text);
}

// A corrected word, or a deletion by a screen's keyboard, is about a range that isn't selected.
fn takeTarget(view: *View, e: dom.Event, kind: []const u8) void {
    if (!std.mem.eql(u8, kind, "insertReplacementText") and !std.mem.eql(u8, kind, "insertFromDrop")) return;
    const list = e.object().call(js.Object, "getTargetRanges", .{}) catch return;
    defer list.deinit();
    if (list.value.len() == 0) return;
    const range: js.Object = .{ .value = list.value.at(0) };
    defer range.deinit();
    const from = boundary(view, range, "startContainer", "startOffset") orelse return;
    const to = boundary(view, range, "endContainer", "endOffset") orelse return;
    view.buffer.?.model.selectOne(.{ .anchor = from, .head = to }) catch {};
}

fn boundary(view: *View, o: js.Object, node_name: []const u8, offset_name: []const u8) ?u32 {
    const node = (o.get(?js.Object, node_name) catch null) orelse return null;
    defer node.deinit();
    return view.posOfPage(node.value, o.get(u32, offset_name) catch 0);
}

// --- Input methods --- //

fn onCompositionStart(view: *View, _: dom.Event) void {
    const b = view.buffer orelse return;
    const m = &b.model;
    view.settle();
    const r = m.primary();
    // The page can only replace what is on one row.
    if (m.ranges().len > 1) m.selectOne(r) catch return;
    if (m.display.rowOf(&m.text, r.anchor) != m.display.rowOf(&m.text, r.head)) {
        m.edit(&.{.{ .from = r.from(), .to = r.to() }}, .{ .ranges = &.{.at(r.from())}, .main = 0 }) catch return;
        view.follow();
        view.draw();
    }
    view.composing = m.display.rowOf(&m.text, m.primary().from());
}

fn onCompositionEnd(view: *View, _: dom.Event) void {
    if (view.composing == null) return;
    endComposition(view);
    if (view.buffer) |b| {
        const head = b.model.primary().head;
        const before = b.model.text.slice(b.model.text.boundary(head -| 4), head);
        if (before.len > 0) view.completion.typed(before[core.unicode.prevGrapheme(before, before.len)..]);
    }
}

// Also before anything else changes the text, as the row is about to be another.
fn endComposition(view: *View) void {
    const index = view.composing orelse return;
    readRow(view, index);
    view.composing = null;
    // Drawn whole again, whatever the page made of it.
    if (index >= view.first and index - view.first < view.shown.items.len) view.shown.items[index - view.first].hash = 0;
    view.page_stale = true;
    view.follow();
    view.draw();
}

fn onInput(view: *View, _: dom.Event) void {
    if (view.composing) |index| return readRow(view, index);
    // Something changed the page without asking, so it's all put back.
    const b = view.buffer orelse return;
    // Unless the rows on the page are of an older text.
    if (view.drawn_version == b.model.version) readRow(view, b.model.display.rowOf(&b.model.text, b.model.primary().head));
    for (view.shown.items) |*s| s.hash = 0;
    view.page_stale = true;
    view.redraw();
}

// Makes the model's row what the page's is, as one edit around what differs.
fn readRow(view: *View, index: u32) void {
    const b = view.buffer orelse return;
    const m = &b.model;
    if (index < view.first or index - view.first >= view.shown.items.len) return;
    const s = &view.shown.items[index - view.first];
    const raw = s.el.object().getAlloc(js.String, gpa, "textContent") catch return;
    defer gpa.free(raw);
    // Some browsers put a line's end in an empty row.
    const new = std.mem.trimEnd(u8, raw, "\r\n");
    const row = m.display.row(&m.text, index);
    const old = m.text.slice(row.from, row.to);
    if (std.mem.eql(u8, old, new) or std.mem.findScalar(u8, new, '\n') != null) return;
    const caret = pageHead(s.el, new.len);
    var from: usize = 0;
    // Up to the caret, as what was typed is before it.
    while (from < @min(old.len, new.len, caret) and old[from] == new[from]) from += 1;
    while (from > 0 and from < old.len and old[from] & 0xc0 == 0x80) from -= 1;
    while (from > 0 and from < new.len and new[from] & 0xc0 == 0x80) from -= 1;
    var tail: usize = 0;
    while (tail < @min(old.len, new.len) - from and old[old.len - 1 - tail] == new[new.len - 1 - tail]) tail += 1;
    while (tail > 0 and new[new.len - tail] & 0xc0 == 0x80) tail -= 1;
    const at = row.from + @as(u32, @intCast(from));
    const insert = new[from .. new.len - tail];
    m.now = @intFromFloat(dom.now());
    const head = row.from + @as(u32, @intCast(std.math.clamp(caret, from, new.len)));
    m.edit(&.{.{ .from = at, .to = row.from + @as(u32, @intCast(old.len - tail)), .insert = insert }}, .{ .ranges = &.{.at(head)}, .main = 0, .kind = .type }) catch return;
    view.follow();
}

// Bytes into a row the page's cursor is.
fn pageHead(row: dom.Element, len: usize) usize {
    const sel = js.global.call(js.Object, "getSelection", .{}) catch return len;
    defer sel.deinit();
    const node = (sel.get(?js.Object, "focusNode") catch null) orelse return len;
    defer node.deinit();
    if (!row.contains(node.value)) return len;
    const doc = dom.document();
    defer doc.deinit();
    const range = doc.call(js.Object, "createRange", .{}) catch return len;
    defer range.deinit();
    range.call(void, "setStart", .{ row, 0 }) catch return len;
    range.call(void, "setEnd", .{ node, sel.get(u32, "focusOffset") catch 0 }) catch return len;
    const text = range.callAlloc(js.String, gpa, "toString", .{}) catch return len;
    defer gpa.free(text);
    return @min(text.len, len);
}

// Selections made by the page: by touch, a screen reader, or its own menus.
fn onSelectionChange(view: *View, _: dom.Event) void {
    if (!view.focused or view.composing != null or view.pointer.busy()) return;
    const b = view.buffer orelse return;
    view.pointer.touched = false;
    // The rows on the page are of an older text.
    if (view.drawn_version != b.model.version) return;
    const sel = js.global.call(js.Object, "getSelection", .{}) catch return;
    defer sel.deinit();
    const anchor = boundary(view, sel, "anchorNode", "anchorOffset") orelse return;
    const head = boundary(view, sel, "focusNode", "focusOffset") orelse return;
    const now: core.Model.Range = .{ .anchor = anchor, .head = head };
    if (view.page_selection) |known| if (known.eql(now)) return;
    view.page_selection = now;
    b.model.selectOne(now) catch return;
    view.completion.movedAway();
    view.tip.cursorMoved();
}

// --- Clipboard --- //

fn clipboard(e: dom.Event) ?js.Object {
    return e.object().get(?js.Object, "clipboardData") catch null;
}

fn onCopy(view: *View, e: dom.Event) void {
    _ = copy(view, e);
}

fn copy(view: *View, e: dom.Event) bool {
    const b = view.buffer orelse return false;
    const data = clipboard(e) orelse return false;
    defer data.deinit();
    view.last_copy = null;
    _ = view.copied.reset(.retain_capacity);
    const a = view.copied.allocator();
    var c = core.commands.copied(&b.model, a) catch return false;
    if (c.text.len == 0) return false;
    // The pieces are of a text that will change.
    const pieces = a.alloc([]const u8, c.pieces.len) catch return false;
    for (pieces, c.pieces) |*to, from| to.* = a.dupe(u8, from) catch return false;
    c = .{ .text = a.dupe(u8, c.text) catch return false, .pieces = pieces, .lines = c.lines };
    data.call(void, "setData", .{ "text/plain", c.text }) catch return false;
    view.last_copy = c;
    e.prevent();
    return true;
}

fn onCut(view: *View, e: dom.Event) void {
    endComposition(view);
    if (!copy(view, e)) return;
    const b = view.buffer.?;
    if (b.model.options.read_only) return;
    b.model.now = @intFromFloat(dom.now());
    core.commands.cut(&b.model) catch return;
    view.follow();
    view.settle();
    view.completion.close();
}

fn onPaste(view: *View, e: dom.Event) void {
    const data = clipboard(e) orelse return;
    defer data.deinit();
    e.prevent();
    const text = data.callAlloc(js.String, gpa, "getData", .{"text/plain"}) catch return;
    defer gpa.free(text);
    paste(view, text);
}

fn paste(view: *View, text: []const u8) void {
    endComposition(view);
    const b = view.buffer orelse return;
    // Windows gives lines back with other ends.
    const own = if (view.last_copy) |c| (if (sameLines(c.text, text)) c else null) else null;
    b.model.now = @intFromFloat(dom.now());
    core.commands.paste(&b.model, text, own) catch return;
    view.follow();
    // Not in the next frame: Safari then types the text again, key by key.
    view.settle();
    view.completion.close();
}

fn sameLines(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    for (b) |c| {
        if (c == '\r') continue;
        if (i >= a.len or a[i] != c) return false;
        i += 1;
    }
    return i == a.len;
}

// From the command palette, where the browser has to be asked and may ask the user.
pub fn pasteFromClipboard(view: *View) bool {
    const nav = js.global.get(js.Object, "navigator") catch return false;
    defer nav.deinit();
    const board = nav.get(js.Object, "clipboard") catch return false;
    defer board.deinit();
    const promise = board.call(js.Object, "readText", .{}) catch return false;
    defer promise.deinit();
    const on_text: js.Callback = .bind(view, struct {
        fn call(v: *View, args: []const js.Value) void {
            if (args.len == 0) return;
            const text = args[0].string(gpa) catch return;
            defer gpa.free(text);
            paste(v, text);
            v.focus();
        }
    }.call, .{ .once = true });
    const refused: js.Callback = .fromFn(struct {
        fn call(_: []const js.Value) void {}
    }.call, .{ .once = true });
    const chained = promise.call(js.Object, "then", .{ on_text, refused }) catch return false;
    chained.deinit();
    return true;
}
