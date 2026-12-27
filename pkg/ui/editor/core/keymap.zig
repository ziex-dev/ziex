// Keys to commands, with VS Code's defaults.
const std = @import("std");
const Command = @import("commands.zig").Command;

pub const Mods = bitpack struct(u4) {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    meta: bool = false,
};

pub const Stroke = struct {
    mods: Mods = .{},
    // A KeyboardEvent `key`, lowercase; the US key for punctuation, so `Mod-Shift-\`.
    key: []const u8,

    pub fn eql(a: Stroke, b: Stroke) bool {
        return a.mods == b.mods and std.mem.eql(u8, a.key, b.key);
    }
};

pub const Binding = struct {
    first: Stroke,
    // For keys pressed one after the other, like `Mod-k Mod-c`.
    second: ?Stroke = null,
    command: Command,
};

// `Mod-Shift-k`, `Mod-k Mod-c`; `Mod` is Cmd on a Mac and Ctrl elsewhere.
pub fn parse(comptime keys: []const u8, comptime mac: bool, comptime command: Command) Binding {
    comptime {
        const space = std.mem.findScalar(u8, keys, ' ');
        return .{
            .first = stroke(keys[0 .. space orelse keys.len], mac),
            .second = if (space) |s| stroke(keys[s + 1 ..], mac) else null,
            .command = command,
        };
    }
}

fn stroke(comptime text: []const u8, comptime mac: bool) Stroke {
    comptime {
        var mods: Mods = .{};
        var rest = text;
        while (std.mem.findScalarPos(u8, rest, 1, '-')) |dash| {
            const mod = rest[0..dash];
            if (std.mem.eql(u8, mod, "Mod")) {
                if (mac) mods.meta = true else mods.ctrl = true;
            } else if (std.mem.eql(u8, mod, "Ctrl")) {
                mods.ctrl = true;
            } else if (std.mem.eql(u8, mod, "Shift")) {
                mods.shift = true;
            } else if (std.mem.eql(u8, mod, "Alt")) {
                mods.alt = true;
            } else @compileError("unknown modifier in " ++ text);
            rest = rest[dash + 1 ..];
        }
        var key: [rest.len]u8 = undefined;
        for (rest, &key) |c, *k| k.* = std.ascii.toLower(c);
        const final = key;
        return .{ .mods = mods, .key = if (std.mem.eql(u8, &final, "space")) " " else &final };
    }
}

const Entry = struct { []const u8, Command };

const common = [_]Entry{
    .{ "ArrowLeft", .cursor_left },
    .{ "ArrowRight", .cursor_right },
    .{ "ArrowUp", .cursor_up },
    .{ "ArrowDown", .cursor_down },
    .{ "Home", .cursor_line_start },
    .{ "End", .cursor_line_end },
    .{ "Mod-Home", .cursor_top },
    .{ "Mod-End", .cursor_bottom },
    .{ "Mod-Shift-Home", .select_top },
    .{ "Mod-Shift-End", .select_bottom },
    .{ "PageUp", .cursor_page_up },
    .{ "PageDown", .cursor_page_down },
    .{ "Shift-ArrowLeft", .select_left },
    .{ "Shift-ArrowRight", .select_right },
    .{ "Shift-ArrowUp", .select_up },
    .{ "Shift-ArrowDown", .select_down },
    .{ "Shift-Home", .select_line_start },
    .{ "Shift-End", .select_line_end },
    .{ "Shift-PageUp", .select_page_up },
    .{ "Shift-PageDown", .select_page_down },
    .{ "Mod-Shift-\\", .jump_to_bracket },
    .{ "Mod-a", .select_all },
    .{ "Mod-l", .select_line },
    .{ "Mod-d", .add_next_match },
    .{ "Mod-k Mod-d", .move_to_next_match },
    .{ "Mod-Shift-l", .select_all_matches },
    .{ "Mod-F2", .select_all_matches },
    .{ "Shift-Alt-i", .add_cursors_to_line_ends },
    .{ "Mod-u", .cursor_undo },
    .{ "Escape", .close_widgets },
    .{ "Shift-Escape", .close_widgets },

    .{ "Enter", .new_line },
    .{ "Shift-Enter", .new_line },
    .{ "Mod-Enter", .insert_line_below },
    .{ "Mod-Shift-Enter", .insert_line_above },
    .{ "Backspace", .delete_left },
    .{ "Shift-Backspace", .delete_left },
    .{ "Delete", .delete_right },
    .{ "Tab", .tab },
    .{ "Shift-Tab", .outdent },
    .{ "Mod-]", .indent },
    .{ "Mod-[", .outdent },
    .{ "Alt-ArrowUp", .move_line_up },
    .{ "Alt-ArrowDown", .move_line_down },
    .{ "Shift-Alt-ArrowUp", .copy_line_up },
    .{ "Shift-Alt-ArrowDown", .copy_line_down },
    .{ "Mod-Shift-k", .delete_line },
    .{ "Mod-/", .toggle_comment },
    .{ "Shift-Alt-a", .toggle_block_comment },
    .{ "Mod-k Mod-c", .toggle_comment },
    .{ "Mod-k Mod-x", .trim_trailing_whitespace },
    .{ "Mod-z", .undo },
    .{ "Mod-Shift-z", .redo },

    .{ "Mod-k Mod-l", .toggle_fold },
    .{ "Mod-k Mod-[", .fold_recursively },
    .{ "Mod-k Mod-]", .unfold_recursively },
    .{ "Mod-k Mod-0", .fold_all },
    .{ "Mod-k Mod-j", .unfold_all },
    .{ "Mod-k Mod-1", .fold_level_1 },
    .{ "Mod-k Mod-2", .fold_level_2 },
    .{ "Mod-k Mod-3", .fold_level_3 },
    .{ "Mod-k Mod-4", .fold_level_4 },
    .{ "Mod-k Mod-5", .fold_level_5 },
    .{ "Mod-k Mod--", .fold_other },

    .{ "Mod-f", .find },
    .{ "F3", .find_next },
    .{ "Shift-F3", .find_previous },
    .{ "F8", .next_problem },
    .{ "Shift-F8", .previous_problem },
    .{ "F12", .go_to_definition },
    .{ "Mod-F12", .go_to_implementation },
    .{ "Shift-F12", .find_references },
    .{ "F2", .rename },
    .{ "Mod-.", .quick_fix },
    .{ "Shift-Alt-f", .format },
    .{ "Mod-k Mod-f", .format_selection },
    .{ "Ctrl-Space", .suggest },
    .{ "Mod-Shift-Space", .signature_help },
    .{ "Mod-k Mod-i", .show_hover },
    .{ "Mod-Shift-o", .go_to_symbol },
    .{ "Alt-z", .toggle_word_wrap },
    .{ "F1", .command_palette },
};

const mac_only = [_]Entry{
    .{ "Alt-ArrowLeft", .cursor_word_left },
    .{ "Alt-ArrowRight", .cursor_word_right },
    .{ "Shift-Alt-ArrowLeft", .select_word_left },
    .{ "Shift-Alt-ArrowRight", .select_word_right },
    .{ "Ctrl-Alt-ArrowLeft", .cursor_word_part_left },
    .{ "Ctrl-Alt-ArrowRight", .cursor_word_part_right },
    .{ "Ctrl-Shift-Alt-ArrowLeft", .select_word_part_left },
    .{ "Ctrl-Shift-Alt-ArrowRight", .select_word_part_right },
    .{ "Mod-ArrowLeft", .cursor_line_start },
    .{ "Mod-ArrowRight", .cursor_line_end },
    .{ "Mod-Shift-ArrowLeft", .select_line_start },
    .{ "Mod-Shift-ArrowRight", .select_line_end },
    .{ "Mod-ArrowUp", .cursor_top },
    .{ "Mod-ArrowDown", .cursor_bottom },
    .{ "Mod-Shift-ArrowUp", .select_top },
    .{ "Mod-Shift-ArrowDown", .select_bottom },
    .{ "Mod-Alt-ArrowUp", .add_cursor_above },
    .{ "Mod-Alt-ArrowDown", .add_cursor_below },
    .{ "Ctrl-Shift-Mod-ArrowRight", .expand_selection },
    .{ "Ctrl-Shift-Mod-ArrowLeft", .shrink_selection },
    .{ "Alt-Backspace", .delete_word_left },
    .{ "Alt-Delete", .delete_word_right },
    .{ "Ctrl-Alt-Backspace", .delete_word_part_left },
    .{ "Ctrl-Alt-Delete", .delete_word_part_right },
    .{ "Mod-Backspace", .delete_to_line_start },
    .{ "Mod-Delete", .delete_to_line_end },
    .{ "Mod-Alt-[", .fold },
    .{ "Mod-Alt-]", .unfold },
    .{ "Mod-Alt-f", .replace },
    .{ "Mod-g", .find_next },
    .{ "Mod-Shift-g", .find_previous },
    .{ "Mod-e", .find_with_selection },
    .{ "Ctrl-g", .go_to_line },
    .{ "Ctrl-j", .join_lines },
    .{ "Ctrl-t", .transpose },
    .{ "Ctrl-Shift-m", .toggle_tab_moves_focus },
    .{ "Ctrl-PageUp", .scroll_line_up },
    .{ "Ctrl-PageDown", .scroll_line_down },
    // The Emacs keys every Mac text field has.
    .{ "Ctrl-a", .cursor_line_start },
    .{ "Ctrl-e", .cursor_line_end },
    .{ "Ctrl-b", .cursor_left },
    .{ "Ctrl-f", .cursor_right },
    .{ "Ctrl-p", .cursor_up },
    .{ "Ctrl-n", .cursor_down },
    .{ "Ctrl-h", .delete_left },
    .{ "Ctrl-d", .delete_right },
    .{ "Ctrl-k", .delete_to_line_end },
    .{ "Ctrl-o", .split_line },
    .{ "Ctrl-l", .center_cursor },
};

const other_only = [_]Entry{
    .{ "Mod-ArrowLeft", .cursor_word_left },
    .{ "Mod-ArrowRight", .cursor_word_right },
    .{ "Mod-Shift-ArrowLeft", .select_word_left },
    .{ "Mod-Shift-ArrowRight", .select_word_right },
    .{ "Mod-ArrowUp", .scroll_line_up },
    .{ "Mod-ArrowDown", .scroll_line_down },
    .{ "Mod-Alt-ArrowUp", .add_cursor_above },
    .{ "Mod-Alt-ArrowDown", .add_cursor_below },
    .{ "Shift-Alt-ArrowRight", .expand_selection },
    .{ "Shift-Alt-ArrowLeft", .shrink_selection },
    .{ "Mod-Backspace", .delete_word_left },
    .{ "Mod-Delete", .delete_word_right },
    .{ "Mod-Shift-[", .fold },
    .{ "Mod-Shift-]", .unfold },
    .{ "Mod-h", .replace },
    .{ "Mod-g", .go_to_line },
    .{ "Mod-y", .redo },
    .{ "Mod-m", .toggle_tab_moves_focus },
};

fn table(comptime mac: bool) []const Binding {
    comptime {
        @setEvalBranchQuota(200_000);
        const entries = common ++ if (mac) mac_only else other_only;
        var out: [entries.len]Binding = undefined;
        for (entries, &out) |e, *o| o.* = parse(e[0], mac, e[1]);
        const final = out;
        return &final;
    }
}

pub const defaults = struct {
    pub const mac = table(true);
    pub const other = table(false);
};

pub const Result = union(enum) { none, wait, command: Command };

// `pending` is the first of two strokes, kept by the caller between them.
pub fn find(bindings: []const Binding, pending: ?Stroke, s: Stroke) Result {
    // Later ones win, so an app's own can follow the defaults.
    var i = bindings.len;
    while (i > 0) {
        i -= 1;
        const b = bindings[i];
        if (pending) |p| {
            const second = b.second orelse continue;
            if (b.first.eql(p) and second.eql(s)) return .{ .command = b.command };
        } else if (b.first.eql(s)) return if (b.second != null) .wait else .{ .command = b.command };
    }
    return .none;
}

fn lower(buf: []u8, s: []const u8) []const u8 {
    std.ascii.lowerString(buf[0..s.len], s);
    return buf[0..s.len];
}

// The name of a pressed key for `Stroke`, from the event's `key` and `code`.
pub fn keyName(buf: *[32]u8, key: []const u8, code: []const u8) []const u8 {
    if (key.len == 1 and (std.ascii.isAlphanumeric(key[0]) or key[0] == ' ')) return lower(buf, key);
    if (key.len > 1 and std.ascii.isAlphabetic(key[0]) and !std.mem.eql(u8, key, "Dead") and !std.mem.eql(u8, key, "Process")) {
        return lower(buf, key[0..@min(key.len, buf.len)]);
    }
    // Punctuation moves with shift, and Alt on a Mac types symbols, so go by where the key is.
    if (code.len == 4 and std.mem.startsWith(u8, code, "Key")) return lower(buf, code[3..]);
    if (code.len == 6 and std.mem.startsWith(u8, code, "Digit")) return code[5..];
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "BracketLeft", "[" }, .{ "BracketRight", "]" }, .{ "Backslash", "\\" }, .{ "Slash", "/" },
        .{ "Comma", "," },       .{ "Period", "." },       .{ "Semicolon", ";" },  .{ "Quote", "'" },
        .{ "Backquote", "`" },   .{ "Minus", "-" },        .{ "Equal", "=" },      .{ "Space", " " },
    });
    return map.get(code) orelse key;
}

// `⌘⇧K` on a Mac, `Ctrl+Shift+K` elsewhere; what menus show.
pub fn write(w: *std.Io.Writer, b: Binding, mac: bool) std.Io.Writer.Error!void {
    try writeStroke(w, b.first, mac);
    if (b.second) |s| {
        try w.writeByte(' ');
        try writeStroke(w, s, mac);
    }
}

fn writeStroke(w: *std.Io.Writer, s: Stroke, mac: bool) !void {
    if (s.mods.ctrl) try w.writeAll(if (mac) "⌃" else "Ctrl+");
    if (s.mods.alt) try w.writeAll(if (mac) "⌥" else "Alt+");
    if (s.mods.shift) try w.writeAll(if (mac) "⇧" else "Shift+");
    if (s.mods.meta) try w.writeAll(if (mac) "⌘" else "Meta+");
    const names = std.StaticStringMap([]const u8).initComptime(.{
        .{ "arrowleft", "←" },
        .{ "arrowright", "→" },
        .{ "arrowup", "↑" },
        .{ "arrowdown", "↓" },
        .{ " ", "Space" },
        .{ "pageup", "PageUp" },
        .{ "pagedown", "PageDown" },
    });
    if (names.get(s.key)) |n| return w.writeAll(n);
    try w.writeByte(std.ascii.toUpper(s.key[0]));
    try w.writeAll(s.key[1..]);
}

test "keymap > strokes and chords" {
    const t = std.testing;
    const k = defaults.other;
    const ctrl: Mods = .{ .ctrl = true };
    try t.expectEqual(Result{ .command = .add_next_match }, find(k, null, .{ .mods = ctrl, .key = "d" }));
    try t.expectEqual(Result.wait, find(k, null, .{ .mods = ctrl, .key = "k" }));
    try t.expectEqual(Result{ .command = .fold_all }, find(k, .{ .mods = ctrl, .key = "k" }, .{ .mods = ctrl, .key = "0" }));
    try t.expectEqual(Result{ .command = .fold_other }, find(k, .{ .mods = ctrl, .key = "k" }, .{ .mods = ctrl, .key = "-" }));
    try t.expectEqual(Result.none, find(k, null, .{ .key = "a" }));
    try t.expectEqual(Result{ .command = .add_next_match }, find(defaults.mac, null, .{ .mods = .{ .meta = true }, .key = "d" }));
}

test "keymap > no key does two things" {
    for ([_][]const Binding{ defaults.mac, defaults.other }) |list| for (list, 0..) |a, i| for (list[i + 1 ..]) |b| {
        if (!a.first.eql(b.first)) continue;
        const x = a.second orelse return error.Ambiguous;
        const y = b.second orelse return error.Ambiguous;
        if (x.eql(y)) return error.Ambiguous;
    };
}

test "keymap > key names" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("z", keyName(&buf, "Z", "KeyZ"));
    try t.expectEqualStrings("\\", keyName(&buf, "|", "Backslash"));
    try t.expectEqualStrings("z", keyName(&buf, "Ω", "KeyZ"));
    try t.expectEqualStrings("arrowup", keyName(&buf, "ArrowUp", "ArrowUp"));
    // Where the letters are elsewhere, the letter counts.
    try t.expectEqualStrings("a", keyName(&buf, "a", "KeyQ"));
    var w: std.Io.Writer = .fixed(&buf);
    try write(&w, comptime parse("Mod-k Mod-Shift-ArrowUp", true, .undo), true);
    try t.expectEqualStrings("⌘K ⇧⌘↑", w.buffered());
}
