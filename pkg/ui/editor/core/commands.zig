// What keys and menus do to a document. Names follow VS Code's where it has the command.
const std = @import("std");
const unicode = @import("unicode.zig");
const Model = @import("Model.zig");
const Language = @import("Language.zig");
const Search = @import("Search.zig");
const Range = Model.Range;
const Splice = Model.Splice;
const Allocator = std.mem.Allocator;

pub const Command = enum {
    // Moving
    cursor_left,
    cursor_right,
    cursor_up,
    cursor_down,
    cursor_word_left,
    cursor_word_right,
    cursor_word_part_left,
    cursor_word_part_right,
    cursor_line_start,
    cursor_line_end,
    cursor_page_up,
    cursor_page_down,
    cursor_top,
    cursor_bottom,
    jump_to_bracket,
    // Selecting
    select_left,
    select_right,
    select_up,
    select_down,
    select_word_left,
    select_word_right,
    select_word_part_left,
    select_word_part_right,
    select_line_start,
    select_line_end,
    select_page_up,
    select_page_down,
    select_top,
    select_bottom,
    select_to_bracket,
    select_all,
    select_line,
    expand_selection,
    shrink_selection,
    add_cursor_above,
    add_cursor_below,
    add_cursors_to_line_ends,
    add_next_match,
    move_to_next_match,
    select_all_matches,
    single_cursor,
    cursor_undo,
    // Editing
    new_line,
    insert_line_below,
    insert_line_above,
    delete_left,
    delete_right,
    delete_word_left,
    delete_word_right,
    delete_word_part_left,
    delete_word_part_right,
    delete_to_line_start,
    delete_to_line_end,
    delete_line,
    indent,
    outdent,
    tab,
    move_line_up,
    move_line_down,
    copy_line_up,
    copy_line_down,
    duplicate_selection,
    join_lines,
    split_line,
    transpose,
    toggle_comment,
    toggle_block_comment,
    uppercase,
    lowercase,
    title_case,
    sort_lines_ascending,
    sort_lines_descending,
    delete_duplicate_lines,
    trim_trailing_whitespace,
    indent_with_spaces,
    indent_with_tabs,
    undo,
    redo,
    // Folding
    fold,
    unfold,
    toggle_fold,
    fold_recursively,
    unfold_recursively,
    fold_all,
    unfold_all,
    fold_level_1,
    fold_level_2,
    fold_level_3,
    fold_level_4,
    fold_level_5,
    fold_other,
    // Left to the view, which has the screen, the language server and the clipboard.
    cut,
    copy,
    paste,
    find,
    replace,
    find_next,
    find_previous,
    find_with_selection,
    close_widgets,
    go_to_line,
    next_problem,
    previous_problem,
    suggest,
    signature_help,
    show_hover,
    go_to_definition,
    go_to_type_definition,
    go_to_implementation,
    find_references,
    go_to_symbol,
    rename,
    quick_fix,
    format,
    format_selection,
    toggle_word_wrap,
    toggle_tab_moves_focus,
    command_palette,
    scroll_line_up,
    scroll_line_down,
    center_cursor,
};

// False when there was nothing to do it to, or it's the view's.
pub fn run(m: *Model, command: Command, page: u32) Allocator.Error!bool {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    switch (command) {
        .cursor_left => try move(m, a, left, false),
        .cursor_right => try move(m, a, right, false),
        .cursor_word_left => try move(m, a, wordLeft, false),
        .cursor_word_right => try move(m, a, wordRight, false),
        .cursor_word_part_left => try move(m, a, wordPartLeft, false),
        .cursor_word_part_right => try move(m, a, wordPartRight, false),
        .cursor_line_start => try move(m, a, lineStart, false),
        .cursor_line_end => try move(m, a, lineEnd, false),
        .cursor_top => try move(m, a, top, false),
        .cursor_bottom => try move(m, a, bottom, false),
        .jump_to_bracket => try move(m, a, bracket, false),
        .cursor_up => try vertical(m, a, -1, false),
        .cursor_down => try vertical(m, a, 1, false),
        .cursor_page_up => try vertical(m, a, -@as(i64, @max(page, 1)), false),
        .cursor_page_down => try vertical(m, a, @max(page, 1), false),
        .select_left => try move(m, a, left, true),
        .select_right => try move(m, a, right, true),
        .select_word_left => try move(m, a, wordLeft, true),
        .select_word_right => try move(m, a, wordRight, true),
        .select_word_part_left => try move(m, a, wordPartLeft, true),
        .select_word_part_right => try move(m, a, wordPartRight, true),
        .select_line_start => try move(m, a, lineStart, true),
        .select_line_end => try move(m, a, lineEnd, true),
        .select_top => try move(m, a, top, true),
        .select_bottom => try move(m, a, bottom, true),
        .select_up => try vertical(m, a, -1, true),
        .select_down => try vertical(m, a, 1, true),
        .select_page_up => try vertical(m, a, -@as(i64, @max(page, 1)), true),
        .select_page_down => try vertical(m, a, @max(page, 1), true),
        .select_to_bracket => return selectToBracket(m, a),
        .select_all => try m.selectOne(.{ .anchor = 0, .head = m.text.len() }),
        .select_line => try selectLine(m, a),
        .expand_selection => return expand(m, a),
        .shrink_selection, .cursor_undo => return m.cursorUndo(),
        .add_cursor_above => return addCursor(m, a, -1),
        .add_cursor_below => return addCursor(m, a, 1),
        .add_cursors_to_line_ends => try cursorsAtLineEnds(m, a),
        .add_next_match => return addNextMatch(m, a, false),
        .move_to_next_match => return addNextMatch(m, a, true),
        .select_all_matches => return selectAllMatches(m, a),
        .single_cursor => {
            if (m.snippet != null) {
                m.dropSnippet();
                return true;
            }
            if (m.ranges().len > 1) {
                try m.selectOne(m.primary());
                return true;
            }
            if (m.primary().empty()) return false;
            try m.selectOne(.at(m.primary().head));
        },
        .new_line => try newLine(m, a),
        .insert_line_below => try insertLine(m, a, true),
        .insert_line_above => try insertLine(m, a, false),
        .delete_left => try deleteLeft(m, a),
        .delete_right => try deleteBy(m, a, right),
        .delete_word_left => try deleteBy(m, a, deletedWordLeft),
        .delete_word_right => try deleteBy(m, a, deletedWordRight),
        .delete_word_part_left => try deleteBy(m, a, wordPartLeft),
        .delete_word_part_right => try deleteBy(m, a, wordPartRight),
        .delete_to_line_start => try deleteBy(m, a, toLineStart),
        .delete_to_line_end => try deleteBy(m, a, toLineEnd),
        .delete_line => try deleteLines(m, a),
        .indent => try indentLines(m, a, true),
        .outdent => {
            if (try m.nextStop(false)) return true;
            try indentLines(m, a, false);
        },
        .tab => try tab(m, a),
        .move_line_up => return moveLines(m, a, true),
        .move_line_down => return moveLines(m, a, false),
        .copy_line_up => try copyLines(m, a, true),
        .copy_line_down => try copyLines(m, a, false),
        .duplicate_selection => try duplicate(m, a),
        .join_lines => try joinLines(m, a),
        .split_line => try splitLine(m, a),
        .transpose => try transpose(m, a),
        .toggle_comment => return toggleComment(m, a),
        .toggle_block_comment => return toggleBlockComment(m, a),
        .uppercase => try transform(m, a, .upper),
        .lowercase => try transform(m, a, .lower),
        .title_case => try transform(m, a, .title),
        .sort_lines_ascending => try rewriteLines(m, a, .ascending),
        .sort_lines_descending => try rewriteLines(m, a, .descending),
        .delete_duplicate_lines => try rewriteLines(m, a, .unique),
        .trim_trailing_whitespace => try trimTrailing(m, a),
        .indent_with_spaces => try convertIndent(m, a, true),
        .indent_with_tabs => try convertIndent(m, a, false),
        .undo => return m.undo(),
        .redo => return m.redo(),
        .fold, .unfold, .toggle_fold => return foldHere(m, a, command),
        .fold_recursively, .unfold_recursively => return foldInside(m, a, command == .fold_recursively),
        .fold_all => try m.setFolded(try a.dupe(Model.FoldRange, try m.foldRanges()), true),
        .unfold_all => {
            m.folds.clearRetainingCapacity();
            try m.setFolded(&.{}, false);
        },
        .fold_level_1, .fold_level_2, .fold_level_3, .fold_level_4, .fold_level_5 => {
            try foldLevel(m, a, @backingInt(command) - @backingInt(Command.fold_level_1));
        },
        .fold_other => try foldOther(m, a),
        else => return false,
    }
    return true;
}

// --- Moving --- //

const Motion = fn (*Model, u32) u32;

fn move(m: *Model, a: Allocator, comptime motion: Motion, extend: bool) !void {
    const out = try a.dupe(Range, m.ranges());
    for (out) |*r| {
        // Without shift, left and right first drop the selection.
        if (!extend and !r.empty() and (motion == left or motion == right)) {
            r.* = .at(if (motion == left) r.from() else r.to());
            continue;
        }
        const to = motion(m, r.head);
        r.* = .{ .anchor = if (extend) r.anchor else to, .head = to };
    }
    try m.select(out, .{});
}

// Folded lines are passed over in one step.
fn visible(m: *Model, pos: u32, forward: bool) u32 {
    const line = m.text.lineAt(pos);
    if (!m.display.isHidden(line)) return pos;
    var l = line;
    if (forward) {
        while (l + 1 < m.text.lineCount() and m.display.isHidden(l)) l += 1;
        return if (m.display.isHidden(l)) m.text.len() else m.text.lineStart(l);
    }
    while (l > 0 and m.display.isHidden(l)) l -= 1;
    return m.text.lineEnd(l);
}

pub fn left(m: *Model, pos: u32) u32 {
    if (pos == 0) return 0;
    const start = m.text.lineStart(m.text.lineAt(pos));
    if (pos == start) return visible(m, pos - 1, false);
    return start + @as(u32, @intCast(unicode.prevGrapheme(m.text.all()[start..], pos - start)));
}

pub fn right(m: *Model, pos: u32) u32 {
    if (pos >= m.text.len()) return m.text.len();
    return visible(m, @intCast(unicode.nextGrapheme(m.text.all(), pos)), true);
}

pub fn wordLeft(m: *Model, pos: u32) u32 {
    const text = m.text.all();
    if (pos == 0) return 0;
    if (text[pos - 1] == '\n') return visible(m, pos - 1, false);
    const start = m.text.lineStart(m.text.lineAt(pos));
    var p = pos;
    var seen: ?unicode.Class = null;
    while (p > start) {
        const d = unicode.decodeBefore(text, p);
        const c = m.classOf(d.cp);
        if (seen) |s| {
            if (c != s) break;
        } else if (c != .space) seen = c;
        p -= d.len;
    }
    return p;
}

pub fn wordRight(m: *Model, pos: u32) u32 {
    const text = m.text.all();
    if (pos >= text.len) return pos;
    if (text[pos] == '\n') return visible(m, pos + 1, true);
    const end = m.text.lineEnd(m.text.lineAt(pos));
    var p = pos;
    var seen: ?unicode.Class = null;
    while (p < end) {
        const d = unicode.decode(text, p);
        const c = m.classOf(d.cp);
        if (seen) |s| {
            if (c != s) break;
        } else if (c != .space) seen = c;
        p += d.len;
    }
    return p;
}

// Deleting a word stops after a run of spaces, or takes one space with it.
fn deletedWordLeft(m: *Model, pos: u32) u32 {
    const line = m.text.lineAt(pos);
    const before = m.text.slice(m.text.lineStart(line), pos);
    const spaces = before.len - std.mem.trimEnd(u8, before, " \t").len;
    return if (spaces > 1) pos - @as(u32, @intCast(spaces)) else wordLeft(m, pos);
}

fn deletedWordRight(m: *Model, pos: u32) u32 {
    const after = m.text.slice(pos, m.text.lineEnd(m.text.lineAt(pos)));
    const spaces = std.mem.findNone(u8, after, " \t") orelse after.len;
    return if (spaces > 1) pos + @as(u32, @intCast(spaces)) else wordRight(m, pos);
}

// Stops inside `camelCase` and `snake_case` too.
pub fn wordPartLeft(m: *Model, pos: u32) u32 {
    const word = wordLeft(m, pos);
    const text = m.text.all();
    var p = pos;
    while (p > word) {
        p -= unicode.decodeBefore(text, p).len;
        if (p > word and partStart(text, p) and p < pos) return p;
    }
    return word;
}

pub fn wordPartRight(m: *Model, pos: u32) u32 {
    const word = wordRight(m, pos);
    const text = m.text.all();
    var p = pos;
    while (p < word) {
        p += unicode.decode(text, p).len;
        if (p < word and partStart(text, p)) return p;
    }
    return word;
}

fn partStart(text: []const u8, p: u32) bool {
    const b = text[p - 1];
    const c = text[p];
    if (b == '_' and c != '_') return p > 1 and text[p - 2] != ' ';
    if (std.ascii.isUpper(c) and std.ascii.isLower(b)) return true;
    return std.ascii.isUpper(b) and std.ascii.isUpper(c) and p + 1 < text.len and std.ascii.isLower(text[p + 1]);
}

// The first character that isn't a space, then the very start.
fn lineStart(m: *Model, pos: u32) u32 {
    const row = m.display.row(&m.text, m.display.rowOf(&m.text, pos));
    if (!row.first) return row.from;
    const code = row.from + @min(@as(u32, @intCast(m.text.indentOf(row.line).len)), row.to - row.from);
    return if (pos == code) row.from else code;
}

fn lineEnd(m: *Model, pos: u32) u32 {
    const row = m.display.row(&m.text, m.display.rowOf(&m.text, pos));
    if (row.last) return row.to;
    const end = row.from + @as(u32, @intCast(unicode.prevGrapheme(m.text.slice(row.from, row.to), row.to - row.from)));
    // Pressed again at a wrapped row's end, it goes to the line's.
    return if (pos == end) m.text.lineEnd(row.line) else end;
}

fn toLineStart(m: *Model, pos: u32) u32 {
    const start = m.text.lineStart(m.text.lineAt(pos));
    return if (pos == start) pos -| 1 else start;
}

fn toLineEnd(m: *Model, pos: u32) u32 {
    const end = m.text.lineEnd(m.text.lineAt(pos));
    return if (pos == end) @min(pos + 1, m.text.len()) else end;
}

fn top(_: *Model, _: u32) u32 {
    return 0;
}

fn bottom(m: *Model, _: u32) u32 {
    return m.text.len();
}

fn bracket(m: *Model, pos: u32) u32 {
    if (m.bracketsAt(pos)) |b| {
        const at_open = pos == b.open or pos == b.open + b.open_len;
        return if (at_open) b.close else b.open;
    }
    const around = m.bracketsAround(pos, pos) orelse return pos;
    return around.close;
}

fn vertical(m: *Model, a: Allocator, by: i64, extend: bool) !void {
    const out = try a.dupe(Range, m.ranges());
    for (out) |*r| {
        // Up starts from a selection's top, down from its bottom.
        const start = if (extend or r.empty()) r.head else if (by < 0) r.from() else r.to();
        const n = m.display.rowOf(&m.text, start);
        const row = m.display.row(&m.text, n);
        const goal = r.goal orelse m.display.columns(m.text.slice(row.from, start));
        const last: i64 = m.display.count(&m.text) - 1;
        const want = @as(i64, n) + by;
        const head = if (want < 0) 0 else if (want > last) m.text.len() else m.display.posAtColumn(&m.text, m.display.row(&m.text, @intCast(want)), goal);
        r.* = .{ .anchor = if (extend) r.anchor else head, .head = head, .goal = goal };
    }
    try m.select(out, .{});
}

// --- Selecting --- //

// The lines a range touches; not the last when it ends right at its start.
fn linesOf(m: *Model, r: Range) [2]u32 {
    const first = m.text.lineAt(r.from());
    var last = m.text.lineAt(r.to());
    if (last > first and r.to() == m.text.lineStart(last)) last -= 1;
    return .{ first, last };
}

// Lines touched by any range, joined where they meet.
fn blocks(m: *Model, a: Allocator) ![]const [2]u32 {
    var out: std.ArrayList([2]u32) = .empty;
    for (m.ranges()) |r| {
        const l = linesOf(m, r);
        if (out.items.len > 0 and l[0] <= out.items[out.items.len - 1][1] + 1) {
            const last = &out.items[out.items.len - 1];
            last[1] = @max(last[1], l[1]);
        } else try out.append(a, l);
    }
    return out.items;
}

fn selectLine(m: *Model, a: Allocator) !void {
    const out = try a.dupe(Range, m.ranges());
    for (out) |*r| {
        const to = m.text.lineAt(r.to());
        r.* = .{ .anchor = m.text.lineStart(m.text.lineAt(r.from())), .head = if (to + 1 < m.text.lineCount()) m.text.lineStart(to + 1) else m.text.len() };
    }
    try m.select(out, .{});
}

fn selectToBracket(m: *Model, a: Allocator) !bool {
    const out = try a.dupe(Range, m.ranges());
    var any = false;
    for (out) |*r| {
        const b = m.bracketsAt(r.head) orelse m.bracketsAround(r.from(), r.to()) orelse continue;
        r.* = .{ .anchor = b.open, .head = b.close + b.close_len };
        any = true;
    }
    if (any) try m.select(out, .{});
    return any;
}

// The word, then what's inside the brackets around it, then the brackets too, then everything.
fn expand(m: *Model, a: Allocator) !bool {
    const out = try a.dupe(Range, m.ranges());
    for (out) |*r| {
        const from = r.from();
        const to = r.to();
        var best: Range = .{ .anchor = 0, .head = m.text.len() };
        const consider = struct {
            fn f(b: *Range, f0: u32, t0: u32, x: u32, y: u32) void {
                if (x > f0 or y < t0 or (x == f0 and y == t0)) return;
                if (y - x < b.head - b.anchor) b.* = .{ .anchor = x, .head = y };
            }
        }.f;
        if (m.wordAt(r.head)) |w| consider(&best, from, to, w.from(), w.to());
        if (m.syntax.at(from)) |t| {
            if (t.kind == .string or t.kind == .comment) consider(&best, from, to, t.from, t.to);
        }
        var around = m.bracketsAround(from, to);
        // Already all of what's inside: the brackets, or the next ones out.
        while (around) |b| {
            consider(&best, from, to, b.open + b.open_len, b.close);
            consider(&best, from, to, b.open, b.close + b.close_len);
            if (b.open < from) break;
            if (b.open == 0) break;
            around = m.bracketsAround(b.open, b.close + b.close_len);
        }
        const first = m.text.lineAt(from);
        const last = m.text.lineAt(to);
        const code = m.text.lineStart(first) + @as(u32, @intCast(m.text.indentOf(first).len));
        consider(&best, from, to, @min(code, from), m.text.lineEnd(last));
        r.* = best;
    }
    if (m.sel.eql(out)) return false;
    try m.select(out, .{});
    return true;
}

fn addCursor(m: *Model, a: Allocator, by: i64) !bool {
    var out: std.ArrayList(Range) = .empty;
    try out.appendSlice(a, m.ranges());
    // From the outermost, so holding the key makes a column.
    const edge = if (by < 0) m.ranges()[0] else m.ranges()[m.ranges().len - 1];
    const last: i64 = m.display.count(&m.text) - 1;
    const n = m.display.rowOf(&m.text, edge.head);
    const from_row = m.display.row(&m.text, n);
    const goal = edge.goal orelse m.display.columns(m.text.slice(from_row.from, edge.head));
    const want = @as(i64, n) + by;
    if (want < 0 or want > last) return false;
    const row = m.display.row(&m.text, @intCast(want));
    const head = m.display.posAtColumn(&m.text, row, goal);
    try out.append(a, .{ .anchor = head, .head = head, .goal = goal });
    try m.select(out.items, .{ .main = @intCast(out.items.len - 1) });
    return true;
}

fn cursorsAtLineEnds(m: *Model, a: Allocator) !void {
    var out: std.ArrayList(Range) = .empty;
    for (m.ranges()) |r| {
        const l = linesOf(m, r);
        for (l[0]..l[1] + 1) |line| try out.append(a, .at(m.text.lineEnd(@intCast(line))));
    }
    try m.select(out.items, .{});
}

// First the word under each cursor, then the next place the same text is.
fn addNextMatch(m: *Model, a: Allocator, skip: bool) !bool {
    const out = try a.dupe(Range, m.ranges());
    var picked = false;
    for (out) |*r| if (r.empty()) {
        r.* = m.wordAt(r.head) orelse continue;
        picked = true;
    };
    if (picked) {
        try m.select(out, .{});
        return true;
    }
    const main = m.primary();
    if (main.empty()) return false;
    const word = m.selectedText(main);
    const text = m.text.all();
    // A whole word looks for whole words, as picked by the first press.
    const whole = if (m.wordAt(main.from())) |w| w.from() == main.from() and w.to() == main.to() else false;
    var at = main.to();
    var wrapped = false;
    while (true) {
        const found: u32 = @intCast(std.mem.findPos(u8, text, at, word) orelse {
            if (wrapped) return false;
            wrapped = true;
            at = 0;
            continue;
        });
        const end = found + @as(u32, @intCast(word.len));
        at = end;
        if (wrapped and found >= main.from()) return false;
        if (whole) {
            const w = m.wordAt(found).?;
            if (w.from() != found or w.to() != end) continue;
        }
        const taken = for (out) |r| {
            if (r.from() == found and r.to() == end) break true;
        } else false;
        if (taken) continue;
        var list: std.ArrayList(Range) = .empty;
        for (out) |r| if (!skip or !r.eql(main)) try list.append(a, r);
        try list.append(a, .{ .anchor = found, .head = end });
        try m.select(list.items, .{ .main = @intCast(list.items.len - 1) });
        return true;
    }
}

fn selectAllMatches(m: *Model, a: Allocator) !bool {
    const main = m.primary();
    const r = if (main.empty()) m.wordAt(main.head) orelse return false else main;
    var search = Search.init(a, .{ .text = m.selectedText(r), .match_case = true, .whole_word = main.empty() }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidRegex => return false,
    };
    const spans = search.all(a, m.text.all(), .{ .from = 0, .to = m.text.len() }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooComplex => return false,
    };
    if (spans.len == 0) return false;
    const out = try a.alloc(Range, spans.len);
    var index: u32 = 0;
    for (spans, out, 0..) |s, *o, i| {
        o.* = .{ .anchor = s.from, .head = s.to };
        if (s.from == r.from()) index = @intCast(i);
    }
    try m.select(out, .{ .main = index });
    return true;
}

// A cursor or range on every row between two corners, for alt+shift+drag.
pub fn selectBox(m: *Model, a: Allocator, from_row: u32, from_col: u32, to_row: u32, to_col: u32) !void {
    var out: std.ArrayList(Range) = .empty;
    const first = @min(from_row, to_row);
    const last = @min(@max(from_row, to_row), m.display.count(&m.text) - 1);
    for (first..last + 1) |n| {
        const row = m.display.row(&m.text, @intCast(n));
        const width = m.display.columns(m.text.slice(row.from, row.to));
        // Rows that end before the box are left out, unless it has no width.
        if (width < @min(from_col, to_col) and from_col != to_col) continue;
        try out.append(a, .{ .anchor = m.display.posAtColumn(&m.text, row, from_col), .head = m.display.posAtColumn(&m.text, row, to_col) });
    }
    if (out.items.len == 0) return;
    try m.select(out.items, .{ .main = if (to_row >= from_row) @intCast(out.items.len - 1) else 0, .quiet = true });
}

// --- Typing --- //

// Text from the keyboard; `raw` is what a person typed, not normalized.
pub fn insert(m: *Model, raw: []const u8) Allocator.Error!void {
    if (m.options.read_only or raw.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = try Model.Text.normalize(a, raw);
    if (std.mem.eql(u8, text, "\n")) return newLine(m, a);
    if (m.options.auto_close and try closing(m, a, text)) return;
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| s.* = .{ .from = r.from(), .to = r.to(), .insert = try dedented(m, a, r, text, &s.from) };
    try m.splice(splices, .type);
    if (m.language.tags and m.options.auto_close) try closeTag(m, a, text);
}

// A closing bracket typed on an empty line goes where its opening one's line starts.
fn dedented(m: *Model, a: Allocator, r: Range, text: []const u8, from: *u32) ![]const u8 {
    from.* = r.from();
    if (!m.options.auto_indent or !r.empty()) return text;
    const line = m.text.lineAt(r.head);
    const start = m.text.lineStart(line);
    if (std.mem.trim(u8, m.text.slice(start, r.head), " \t").len > 0) return text;
    for (m.language.brackets) |b| if (std.mem.eql(u8, b.close, text)) {
        const open = m.openBefore(r.head, b) orelse return text;
        const indent = m.text.indentOf(m.text.lineAt(open));
        from.* = start;
        return std.mem.concat(a, u8, &.{ indent, text });
    };
    return text;
}

// Surrounds a selection, goes past a closing bracket, or puts one in. False to insert as usual.
fn closing(m: *Model, a: Allocator, text: []const u8) !bool {
    const all = m.text.all();
    const ranges = m.ranges();
    past: {
        // A `<` before a closing tag may start another one.
        if (std.mem.eql(u8, text, "<")) break :past;
        for (ranges) |r| {
            if (!r.empty() or !std.mem.startsWith(u8, all[r.head..], text)) break :past;
            if (std.mem.findScalar(u32, m.auto_closed.items, r.head) == null) break :past;
        }
        const out = try a.dupe(Range, ranges);
        for (out) |*r| {
            const i = std.mem.findScalar(u32, m.auto_closed.items, r.head).?;
            _ = m.auto_closed.swapRemove(i);
            r.* = .at(r.head + @as(u32, @intCast(text.len)));
        }
        try m.select(out, .{ .quiet = true });
        return true;
    }
    const pair = for (m.language.auto_close) |p| {
        if (std.mem.eql(u8, p.open, text)) break p;
    } else return false;
    const quote = std.mem.eql(u8, pair.open, pair.close);
    const n: u32 = @intCast(pair.open.len);

    var any_selected = false;
    var all_close = true;
    for (ranges) |r| {
        any_selected = any_selected or !r.empty();
        if (r.empty() and !closes(m, r.head, pair, quote)) all_close = false;
    }
    if (!any_selected and !all_close) return false;
    const splices = try a.alloc(Splice, ranges.len);
    for (ranges, splices) |r, *s| {
        const inside = m.selectedText(r);
        const close = !r.empty() or all_close;
        s.* = .{ .from = r.from(), .to = r.to(), .insert = if (close) try std.mem.concat(a, u8, &.{ pair.open, inside, pair.close }) else pair.open };
        const end = n + @as(u32, @intCast(inside.len));
        s.anchor = if (r.head < r.anchor) end else n;
        s.head = if (r.head < r.anchor) n else end;
    }
    try m.splice(splices, .type);
    if (!any_selected) for (m.ranges()) |r| try m.auto_closed.append(m.gpa, r.head);
    return true;
}

fn closes(m: *Model, pos: u32, pair: Language.Pair, quote: bool) bool {
    const text = m.text.all();
    if (pos < text.len and std.mem.findScalar(u8, " \t\n;:.,=}])>", text[pos]) == null) return false;
    if (!pair.in_text and pos > 0 and m.inStringOrComment(pos - 1)) return false;
    if (!quote) return true;
    if (pos == 0) return true;
    // Not after a word (`don't`) or the same quote (`""`).
    const before = unicode.decodeBefore(text, pos).cp;
    return unicode.class(before) != .word and before != pair.open[0] and before != '\\';
}

// `<div>` gets its `</div>`.
fn closeTag(m: *Model, a: Allocator, typed: []const u8) !void {
    if (!std.mem.eql(u8, typed, ">")) return;
    if (try typedClosingTag(m, a)) return;
    const splices = try a.alloc(Splice, m.ranges().len);
    var any = false;
    for (m.ranges(), splices) |r, *s| {
        s.* = .{ .from = r.from(), .to = r.to(), .insert = m.selectedText(r) };
        if (!r.empty() or m.inStringOrComment(r.head -| 1)) continue;
        const start = m.text.lineStart(m.text.lineAt(r.head));
        // Attributes may be on the lines before.
        const from = @min(start, r.head -| 2000);
        const name = Language.openedTag(m.text.all()[m.text.boundary(from) .. r.head - 1]) orelse continue;
        s.insert = try a.print("</{s}>", .{name});
        s.head = 0;
        any = true;
    }
    if (!any) return;
    try m.splice(splices, .type);
    for (m.ranges()) |r| if (std.mem.startsWith(u8, m.text.all()[r.head..], "</")) try m.auto_closed.append(m.gpa, r.head);
}

// A `</div>` typed right before the one put in for it takes its place.
fn typedClosingTag(m: *Model, a: Allocator) !bool {
    const all = m.text.all();
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| {
        if (!r.empty() or std.mem.findScalar(u32, m.auto_closed.items, r.head) == null) return false;
        const start = std.mem.findScalarLast(u8, all[0..r.head], '<') orelse return false;
        const tag = all[start..r.head];
        if (!std.mem.startsWith(u8, tag, "</") or !std.mem.startsWith(u8, all[r.head..], tag)) return false;
        s.* = .{ .from = r.head, .to = r.head + @as(u32, @intCast(tag.len)) };
    }
    try m.splice(splices, .type);
    return true;
}

fn newLine(m: *Model, a: Allocator) !void {
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| {
        const line = m.text.lineAt(r.from());
        const start = m.text.lineStart(line);
        const before = m.text.slice(start, r.from());
        const after_line = m.text.lineAt(r.to());
        const after = m.text.slice(r.to(), m.text.lineEnd(after_line));
        const code = std.mem.trimEnd(u8, before, " \t");
        const rest = std.mem.trimStart(u8, after, " \t");
        s.* = .{ .from = r.from(), .to = r.to(), .insert = "\n" };
        if (!m.options.auto_indent) continue;

        const whole = m.text.indentOf(line);
        const indent = whole[0..@min(whole.len, before.len)];
        // Spaces the cursor was between don't stay behind.
        s.to += @intCast(after.len - rest.len);
        s.from = if (code.len == 0) start else start + @as(u32, @intCast(code.len));

        const comment = std.mem.trimStart(u8, before, " \t");
        const prefix = for (m.language.continued) |p| {
            if (std.mem.startsWith(u8, comment, p)) break p;
        } else null;
        if (prefix) |p| {
            const gap = if (std.mem.startsWith(u8, comment[p.len..], " ")) " " else "";
            // Enter on an empty one ends the comment.
            if (std.mem.trim(u8, comment[p.len..], " \t").len == 0 and rest.len == 0) {
                s.* = .{ .from = start, .to = r.to(), .insert = indent };
            } else s.insert = try std.mem.concat(a, u8, &.{ "\n", indent, p, gap });
            continue;
        }

        var opened: ?[]const u8 = null;
        for (m.language.brackets) |b| {
            if (code.len > 0 and std.mem.endsWith(u8, code, b.open)) opened = b.close;
        }
        if (opened == null and m.language.tags and std.mem.endsWith(u8, code, ">")) {
            if (Language.openedTag(code[0 .. code.len - 1]) != null) opened = "</";
        }
        if (opened) |close| {
            const deeper = try std.mem.concat(a, u8, &.{ "\n", indent, m.indentUnit() });
            if (std.mem.startsWith(u8, rest, close)) {
                s.insert = try std.mem.concat(a, u8, &.{ deeper, "\n", indent });
                s.head = @intCast(deeper.len);
                s.anchor = s.head;
            } else s.insert = deeper;
        } else s.insert = try std.mem.concat(a, u8, &.{ "\n", indent });
    }
    try m.splice(splices, .type);
    m.history.seal();
}

fn insertLine(m: *Model, a: Allocator, below: bool) !void {
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| {
        const line = m.text.lineAt(r.head);
        const indent = m.text.indentOf(line);
        if (below) {
            const end = m.text.lineEnd(line);
            const code = std.mem.trimEnd(u8, m.text.lineSlice(line), " \t");
            const deeper = for (m.language.brackets) |b| {
                if (std.mem.endsWith(u8, code, b.open)) break true;
            } else false;
            s.* = .{ .from = end, .to = end, .insert = try std.mem.concat(a, u8, &.{ "\n", indent, if (deeper) m.indentUnit() else "" }) };
        } else {
            const start = m.text.lineStart(line);
            s.* = .{ .from = start, .to = start, .insert = try std.mem.concat(a, u8, &.{ indent, "\n" }), .head = @intCast(indent.len) };
        }
    }
    try m.splice(splices, .other);
}

// --- Deleting --- //

fn deleteBy(m: *Model, a: Allocator, comptime motion: Motion) !void {
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| {
        s.* = .{ .from = r.from(), .to = r.to() };
        if (!r.empty()) continue;
        const to = motion(m, r.head);
        s.from = @min(r.head, to);
        s.to = @max(r.head, to);
    }
    try m.splice(splices, .delete);
}

fn deleteLeft(m: *Model, a: Allocator) !void {
    const splices = try a.alloc(Splice, m.ranges().len);
    const text = m.text.all();
    for (m.ranges(), splices) |r, *s| {
        s.* = .{ .from = r.from(), .to = r.to() };
        if (!r.empty() or r.head == 0) continue;
        s.from = left(m, r.head);
        const line = m.text.lineAt(r.head);
        const start = m.text.lineStart(line);
        const before = m.text.slice(start, r.head);
        // Indentation goes a level at a time.
        if (before.len > 0 and m.options.insert_spaces and std.mem.findNone(u8, before, " ") == null) {
            const n: u32 = @intCast(before.len);
            s.from = start + (n - 1) / m.options.tab_size * m.options.tab_size;
            continue;
        }
        if (!m.options.auto_close) continue;
        for (m.language.auto_close) |p| {
            const o: u32 = @intCast(p.open.len);
            if (r.head >= start + o and std.mem.eql(u8, text[r.head - o .. r.head], p.open) and std.mem.startsWith(u8, text[r.head..], p.close)) {
                // Not the second quote of a finished string.
                if (std.mem.eql(u8, p.open, p.close) and std.mem.findScalar(u32, m.auto_closed.items, r.head) == null and r.head > start + o and m.inStringOrComment(r.head - o - 1)) continue;
                s.from = r.head - o;
                s.to = r.head + @as(u32, @intCast(p.close.len));
                break;
            }
        }
    }
    try m.splice(splices, .delete);
}

fn deleteLines(m: *Model, a: Allocator) !void {
    const list = try blocks(m, a);
    const changes = try a.alloc(Model.Change, list.len);
    const ranges = try a.alloc(Range, list.len);
    var delta: u32 = 0;
    for (list, changes, ranges, 0..) |l, *c, *r, i| {
        const last = l[1] + 1 >= m.text.lineCount();
        c.* = .{ .from = m.text.lineStart(l[0]), .to = if (last) m.text.len() else m.text.lineStart(l[1] + 1) };
        // The last line takes the line end before it.
        if (last and l[0] > 0 and (i == 0 or list[i - 1][1] + 1 < l[0])) c.from -= 1;
        // The column stays.
        const head = m.ranges()[@min(i, m.ranges().len - 1)].head;
        const col = m.display.columns(m.text.slice(m.text.lineStart(m.text.lineAt(head)), head));
        const target = if (last) (if (l[0] > 0) l[0] - 1 else null) else l[1] + 1;
        const at = if (target) |t| blk: {
            const row: Model.Display.Row = .{ .line = t, .from = m.text.lineStart(t), .to = m.text.lineEnd(t), .first = true, .last = true };
            break :blk m.display.posAtColumn(&m.text, row, col);
        } else 0;
        if (target != null and !last) {
            r.* = .at(at - (c.to - c.from) - delta);
        } else r.* = .at(at - @min(at, delta));
        delta += c.to - c.from;
    }
    try m.edit(changes, .{ .ranges = ranges });
}

// --- Indenting --- //

fn tab(m: *Model, a: Allocator) !void {
    if (try m.nextStop(true)) return;
    for (m.ranges()) |r| {
        const l = linesOf(m, r);
        if (l[0] != l[1] or (!r.empty() and r.from() == m.text.lineStart(l[0]) and r.to() >= m.text.lineEnd(l[0]))) return indentLines(m, a, true);
    }
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| {
        const row = m.display.row(&m.text, m.display.rowOf(&m.text, r.from()));
        const col = m.display.columns(m.text.slice(row.from, r.from()));
        const unit = m.indentUnit();
        s.* = .{ .from = r.from(), .to = r.to(), .insert = if (m.options.insert_spaces) unit[0 .. unit.len - col % unit.len] else unit };
    }
    try m.splice(splices, .type);
}

fn indentLines(m: *Model, a: Allocator, in: bool) !void {
    var changes: std.ArrayList(Model.Change) = .empty;
    for (try blocks(m, a)) |l| for (l[0]..l[1] + 1) |i| {
        const line: u32 = @intCast(i);
        const start = m.text.lineStart(line);
        if (in) {
            if (m.text.isBlank(line) and l[0] != l[1]) continue;
            try changes.append(a, .{ .from = start, .to = start, .insert = m.indentUnit() });
        } else {
            const indent = m.text.indentOf(line);
            const n = outdentLen(m, indent);
            if (n > 0) try changes.append(a, .{ .from = start, .to = start + n });
        }
    };
    try editLines(m, a, changes.items);
}

// A selection from a line's start keeps holding the whole line.
fn editLines(m: *Model, a: Allocator, changes: []const Model.Change) !void {
    const out = try a.dupe(Range, m.ranges());
    for (out) |*r| {
        const at_start = !r.empty() and r.from() == m.text.lineStart(m.text.lineAt(r.from()));
        const from = if (at_start) mapBefore(changes, r.from()) else mapAfter(changes, r.from());
        const to = mapAfter(changes, r.to());
        r.* = if (r.head < r.anchor) .{ .anchor = to, .head = from } else .{ .anchor = from, .head = to };
    }
    try m.edit(changes, .{ .ranges = out });
}

fn outdentLen(m: *Model, indent: []const u8) u32 {
    var n: u32 = 0;
    while (n < indent.len and n < m.options.tab_size) {
        if (indent[n] == '\t') return n + 1;
        n += 1;
    }
    return n;
}

const mapPos = @import("change.zig").mapPos;

fn mapBefore(changes: []const Model.Change, pos: u32) u32 {
    return mapPos(changes, pos, .before);
}

fn mapAfter(changes: []const Model.Change, pos: u32) u32 {
    return mapPos(changes, pos, .after);
}

fn convertIndent(m: *Model, a: Allocator, spaces: bool) !void {
    var changes: std.ArrayList(Model.Change) = .empty;
    for (0..m.text.lineCount()) |i| {
        const line: u32 = @intCast(i);
        const indent = m.text.indentOf(line);
        const cols = m.display.columns(indent);
        const new = if (spaces) try a.alloc(u8, cols) else try a.alloc(u8, cols / m.options.tab_size + cols % m.options.tab_size);
        @memset(new, ' ');
        if (!spaces) @memset(new[0 .. cols / m.options.tab_size], '\t');
        if (std.mem.eql(u8, new, indent)) continue;
        const start = m.text.lineStart(line);
        try changes.append(a, .{ .from = start, .to = start + @as(u32, @intCast(indent.len)), .insert = new });
    }
    m.options.insert_spaces = spaces;
    try m.edit(changes.items, .{});
}

fn trimTrailing(m: *Model, a: Allocator) !void {
    var changes: std.ArrayList(Model.Change) = .empty;
    for (0..m.text.lineCount()) |i| {
        const line: u32 = @intCast(i);
        const s = m.text.lineSlice(line);
        const kept = std.mem.trimEnd(u8, s, " \t").len;
        if (kept < s.len) try changes.append(a, .{ .from = m.text.lineStart(line) + @as(u32, @intCast(kept)), .to = m.text.lineEnd(line) });
    }
    try m.edit(changes.items, .{});
}

// --- Whole lines --- //

fn moveLines(m: *Model, a: Allocator, up: bool) !bool {
    const list = try blocks(m, a);
    if (up and list[0][0] == 0) return false;
    if (!up and list[list.len - 1][1] + 1 >= m.text.lineCount()) return false;
    var changes: std.ArrayList(Model.Change) = .empty;
    const out = try a.dupe(Range, m.ranges());
    for (list) |l| {
        const start = m.text.lineStart(l[0]);
        const end = m.text.lineEnd(l[1]);
        // The line on the other side changes places with the block.
        const other = if (up) l[0] - 1 else l[1] + 1;
        const moved = m.text.lineSlice(other);
        const n: u32 = @intCast(moved.len + 1);
        if (up) {
            try changes.append(a, .{ .from = m.text.lineStart(other), .to = start });
            try changes.append(a, .{ .from = end, .to = end, .insert = try std.mem.concat(a, u8, &.{ "\n", moved }) });
        } else {
            try changes.append(a, .{ .from = start, .to = start, .insert = try std.mem.concat(a, u8, &.{ moved, "\n" }) });
            try changes.append(a, .{ .from = end, .to = m.text.lineEnd(other) });
        }
        for (m.ranges(), out) |r, *o| if (r.from() >= start and r.from() <= end) {
            // A selection may reach the start of the line after.
            o.anchor = if (up) r.anchor - n else @min(r.anchor + n, m.text.len());
            o.head = if (up) r.head - n else @min(r.head + n, m.text.len());
        };
    }
    try m.edit(changes.items, .{ .ranges = out });
    return true;
}

fn copyLines(m: *Model, a: Allocator, up: bool) !void {
    const list = try blocks(m, a);
    const changes = try a.alloc(Model.Change, list.len);
    const out = try a.dupe(Range, m.ranges());
    var delta: u32 = 0;
    for (list, changes) |l, *c| {
        const start = m.text.lineStart(l[0]);
        const end = m.text.lineEnd(l[1]);
        const copy = m.text.slice(start, end);
        c.* = if (up)
            .{ .from = end, .to = end, .insert = try std.mem.concat(a, u8, &.{ "\n", copy }) }
        else
            .{ .from = start, .to = start, .insert = try std.mem.concat(a, u8, &.{ copy, "\n" }) };
        const added: u32 = @intCast(c.insert.len);
        for (m.ranges(), out) |r, *o| if (r.from() >= start and r.from() <= end) {
            const by = if (up) delta else delta + added;
            o.* = .{ .anchor = r.anchor + by, .head = r.head + by };
        };
        delta += added;
    }
    try m.edit(changes, .{ .ranges = out });
}

fn duplicate(m: *Model, a: Allocator) !void {
    for (m.ranges()) |r| if (r.empty()) return copyLines(m, a, false);
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| {
        const text = m.selectedText(r);
        s.* = .{ .from = r.to(), .to = r.to(), .insert = text, .anchor = 0, .head = @intCast(text.len) };
    }
    try m.splice(splices, .other);
}

fn joinLines(m: *Model, a: Allocator) !void {
    var changes: std.ArrayList(Model.Change) = .empty;
    for (try blocks(m, a)) |l| {
        const last = if (l[0] == l[1]) l[1] + 1 else l[1];
        for (l[0]..last) |i| {
            const line: u32 = @intCast(i);
            if (line + 1 >= m.text.lineCount()) break;
            const kept: u32 = @intCast(std.mem.trimEnd(u8, m.text.lineSlice(line), " \t").len);
            const next = m.text.lineStart(line + 1) + @as(u32, @intCast(m.text.indentOf(line + 1).len));
            const blank = kept == 0 or m.text.isBlank(line + 1);
            const from = m.text.lineStart(line) + kept;
            // A blank line in between was already joined to this one.
            if (changes.items.len > 0 and changes.items[changes.items.len - 1].to >= from) {
                changes.items[changes.items.len - 1].to = next;
                if (!m.text.isBlank(line + 1)) changes.items[changes.items.len - 1].insert = " ";
                continue;
            }
            try changes.append(a, .{ .from = from, .to = next, .insert = if (blank) "" else " " });
        }
    }
    try m.edit(changes.items, .{});
}

fn splitLine(m: *Model, a: Allocator) !void {
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| s.* = .{ .from = r.from(), .to = r.to(), .insert = "\n", .head = 0 };
    try m.splice(splices, .other);
}

fn transpose(m: *Model, a: Allocator) !void {
    var changes: std.ArrayList(Model.Change) = .empty;
    const out = try a.dupe(Range, m.ranges());
    for (out) |*r| {
        if (!r.empty()) continue;
        const line = m.text.lineAt(r.head);
        const start = m.text.lineStart(line);
        if (r.head == start) continue;
        // At the end of a line, the two before.
        const mid = if (r.head == m.text.lineEnd(line)) left(m, r.head) else r.head;
        if (mid == start) continue;
        const from = left(m, mid);
        const to = right(m, mid);
        if (changes.items.len > 0 and changes.items[changes.items.len - 1].to > from) continue;
        try changes.append(a, .{ .from = from, .to = to, .insert = try std.mem.concat(a, u8, &.{ m.text.slice(mid, to), m.text.slice(from, mid) }) });
        r.* = .at(to);
    }
    try m.edit(changes.items, .{ .ranges = out });
}

const LineRewrite = enum { ascending, descending, unique };

fn rewriteLines(m: *Model, a: Allocator, how: LineRewrite) !void {
    var changes: std.ArrayList(Model.Change) = .empty;
    for (try blocks(m, a)) |b| {
        const l: [2]u32 = if (b[0] == b[1] and m.ranges().len == 1) .{ 0, m.text.lineCount() - 1 } else b;
        var list: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (l[0]..l[1] + 1) |i| {
            const s = m.text.lineSlice(@intCast(i));
            if (how == .unique and (try seen.getOrPut(a, s)).found_existing) continue;
            try list.append(a, s);
        }
        if (how != .unique) std.sort.block([]const u8, list.items, how, struct {
            fn less(h: LineRewrite, x: []const u8, y: []const u8) bool {
                return if (h == .ascending) std.mem.lessThan(u8, x, y) else std.mem.lessThan(u8, y, x);
            }
        }.less);
        const from = m.text.lineStart(l[0]);
        const to = m.text.lineEnd(l[1]);
        const joined = try std.mem.join(a, "\n", list.items);
        if (!std.mem.eql(u8, joined, m.text.slice(from, to))) try changes.append(a, .{ .from = from, .to = to, .insert = joined });
    }
    try m.edit(changes.items, .{});
}

// --- Comments and case --- //

fn toggleComment(m: *Model, a: Allocator) !bool {
    const mark = m.language.line_comment orelse return blockLines(m, a);
    var changes: std.ArrayList(Model.Change) = .empty;
    const list = try blocks(m, a);
    var all = true;
    var any = false;
    for (list) |l| for (l[0]..l[1] + 1) |i| {
        const line: u32 = @intCast(i);
        if (m.text.isBlank(line)) continue;
        any = true;
        if (!std.mem.startsWith(u8, m.text.lineSlice(line)[m.text.indentOf(line).len..], mark)) all = false;
    };
    for (list) |l| {
        // Marks line up at the shallowest line.
        var col: usize = std.math.maxInt(usize);
        for (l[0]..l[1] + 1) |i| {
            const line: u32 = @intCast(i);
            if (any and m.text.isBlank(line)) continue;
            col = @min(col, m.text.indentOf(line).len);
        }
        for (l[0]..l[1] + 1) |i| {
            const line: u32 = @intCast(i);
            if (any and m.text.isBlank(line)) continue;
            const start = m.text.lineStart(line);
            const s = m.text.lineSlice(line);
            if (all and any) {
                const at = m.text.indentOf(line).len;
                const n = mark.len + @intFromBool(std.mem.startsWith(u8, s[at + mark.len ..], " "));
                try changes.append(a, .{ .from = start + @as(u32, @intCast(at)), .to = start + @as(u32, @intCast(at + n)) });
            } else {
                const at = start + @as(u32, @intCast(col));
                try changes.append(a, .{ .from = at, .to = at, .insert = try std.mem.concat(a, u8, &.{ mark, " " }) });
            }
        }
    }
    try editLines(m, a, changes.items);
    return true;
}

// Line comments for languages that only have block ones.
fn blockLines(m: *Model, a: Allocator) !bool {
    if (m.language.block_comment == null) return false;
    // Each line once, however many cursors are on it.
    const list = try blocks(m, a);
    const out = try a.alloc(Range, list.len);
    for (list, out) |l, *r| {
        r.* = .{ .anchor = m.text.lineStart(l[0]) + @as(u32, @intCast(m.text.indentOf(l[0]).len)), .head = m.text.lineEnd(l[1]) };
    }
    return blockComment(m, a, out);
}

fn toggleBlockComment(m: *Model, a: Allocator) !bool {
    return blockComment(m, a, m.ranges());
}

fn blockComment(m: *Model, a: Allocator, ranges: []const Range) !bool {
    const c = m.language.block_comment orelse return false;
    const text = m.text.all();
    var changes: std.ArrayList(Model.Change) = .empty;
    for (ranges) |r| {
        const inside = std.mem.trim(u8, m.text.slice(r.from(), r.to()), " \t\n");
        // Marks inside the selection, or right around it.
        const from: u32 = if (inside.len == 0) r.from() else @intCast(inside.ptr - text.ptr);
        const to = from + @as(u32, @intCast(inside.len));
        const before = std.mem.trimEnd(u8, text[0..from], " ");
        const after = std.mem.trimStart(u8, text[to..], " ");
        if (inside.len >= c.open.len + c.close.len and std.mem.startsWith(u8, inside, c.open) and std.mem.endsWith(u8, inside, c.close)) {
            const body = inside[c.open.len .. inside.len - c.close.len];
            const lead: u32 = @intFromBool(std.mem.startsWith(u8, body, " "));
            const trail: u32 = @intFromBool(body.len > 1 and std.mem.endsWith(u8, body, " "));
            try changes.append(a, .{ .from = from, .to = from + @as(u32, @intCast(c.open.len)) + lead });
            try changes.append(a, .{ .from = to - @as(u32, @intCast(c.close.len)) - trail, .to = to });
        } else if (std.mem.endsWith(u8, before, c.open) and std.mem.startsWith(u8, after, c.close)) {
            try changes.append(a, .{ .from = @intCast(before.len - c.open.len), .to = from });
            try changes.append(a, .{ .from = to, .to = @intCast(text.len - after.len + c.close.len) });
        } else {
            try changes.append(a, .{ .from = r.from(), .to = r.from(), .insert = try std.mem.concat(a, u8, &.{ c.open, " " }) });
            try changes.append(a, .{ .from = r.to(), .to = r.to(), .insert = try std.mem.concat(a, u8, &.{ " ", c.close }) });
        }
    }
    // The selection stays inside the marks.
    const out = try a.dupe(Range, m.ranges());
    for (out) |*o| {
        const from = mapAfter(changes.items, o.from());
        const to = if (o.empty()) from else mapBefore(changes.items, o.to());
        o.* = if (o.head < o.anchor) .{ .anchor = to, .head = from } else .{ .anchor = from, .head = to };
    }
    // An empty selection's two marks go in at one position.
    if (changes.items.len == 2 and changes.items[0].from == changes.items[1].from and changes.items[1].to == changes.items[1].from) {
        const at = changes.items[0].from;
        const joined = try std.mem.concat(a, u8, &.{ changes.items[0].insert, changes.items[1].insert });
        const head = at + @as(u32, @intCast(changes.items[0].insert.len));
        try m.edit(&.{.{ .from = at, .to = at, .insert = joined }}, .{ .ranges = &.{.at(head)} });
        return true;
    }
    try m.edit(changes.items, .{ .ranges = out });
    return true;
}

const Case = enum { upper, lower, title };

fn transform(m: *Model, a: Allocator, case: Case) !void {
    const splices = try a.alloc(Splice, m.ranges().len);
    const old = try a.dupe(Range, m.ranges());
    for (old, splices) |r, *s| {
        const w = if (r.empty()) m.wordAt(r.head) orelse r else r;
        var out: std.ArrayList(u8) = .empty;
        const text = m.selectedText(w);
        var i: usize = 0;
        var in_word = false;
        while (i < text.len) {
            const d = unicode.decode(text, i);
            const cp = switch (case) {
                .upper => unicode.upper(d.cp),
                .lower => unicode.lower(d.cp),
                .title => if (in_word) unicode.lower(d.cp) else unicode.upper(d.cp),
            };
            in_word = unicode.class(d.cp) == .word;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            try out.appendSlice(a, buf[0..n]);
            i += d.len;
        }
        s.* = .{ .from = w.from(), .to = w.to(), .insert = out.items };
        if (r.empty()) {
            s.head = @min(r.head - w.from(), @as(u32, @intCast(out.items.len)));
        } else {
            s.anchor = if (r.head < r.anchor) @intCast(out.items.len) else 0;
            s.head = if (r.head < r.anchor) 0 else @intCast(out.items.len);
        }
    }
    try m.splice(splices, .other);
}

// --- Clipboard --- //

pub const Copied = struct {
    text: []const u8,
    // One for each cursor, so pasting to as many puts each back.
    pieces: []const []const u8,
    // Nothing was selected, so it's whole lines.
    lines: bool,
};

pub fn copied(m: *Model, a: Allocator) !Copied {
    var pieces: std.ArrayList([]const u8) = .empty;
    for (m.ranges()) |r| if (!r.empty()) try pieces.append(a, m.selectedText(r));
    if (pieces.items.len > 0) return .{ .text = try std.mem.join(a, "\n", pieces.items), .pieces = pieces.items, .lines = false };
    for (try blocks(m, a)) |l| {
        for (l[0]..l[1] + 1) |i| try pieces.append(a, try std.mem.concat(a, u8, &.{ m.text.lineSlice(@intCast(i)), "\n" }));
    }
    return .{ .text = try std.mem.concat(a, u8, pieces.items), .pieces = pieces.items, .lines = true };
}

pub fn cut(m: *Model) !void {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const selected = for (m.ranges()) |r| {
        if (!r.empty()) break true;
    } else false;
    if (!selected) return deleteLines(m, a);
    const splices = try a.alloc(Splice, m.ranges().len);
    for (m.ranges(), splices) |r, *s| s.* = .{ .from = r.from(), .to = r.to() };
    try m.splice(splices, .other);
}

// `own` is what this editor last copied, if that is what's being pasted.
pub fn paste(m: *Model, raw: []const u8, own: ?Copied) !void {
    if (m.options.read_only or raw.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = try Model.Text.normalize(a, raw);
    const n = m.ranges().len;
    var pieces: ?[]const []const u8 = null;
    if (own) |o| {
        if (o.pieces.len == n) pieces = o.pieces;
    } else if (n > 1) {
        // As many lines as cursors: one each.
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
        while (it.next()) |line| try list.append(a, line);
        if (list.items.len == n) pieces = list.items;
    }
    const splices = try a.alloc(Splice, n);
    for (m.ranges(), splices, 0..) |r, *s, i| {
        const piece = if (pieces) |p| p[i] else text;
        s.* = .{ .from = r.from(), .to = r.to(), .insert = piece };
        if (own != null and own.?.lines and r.empty()) {
            // Whole lines go above, and the cursor stays where it was.
            const start = m.text.lineStart(m.text.lineAt(r.head));
            s.* = .{ .from = start, .to = start, .insert = piece };
            s.head = @intCast(piece.len + (r.head - start));
        }
    }
    try m.splice(splices, .other);
}

// Moves or copies the selection to `to`, as dragging does.
pub fn dropSelection(m: *Model, to: u32, copy: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const r = m.primary();
    if (r.empty() or (to >= r.from() and to <= r.to())) return m.selectOne(.at(to));
    const text = try arena_state.allocator().dupe(u8, m.selectedText(r));
    const n: u32 = @intCast(text.len);
    const add: Model.Change = .{ .from = to, .to = to, .insert = text };
    const del: Model.Change = .{ .from = r.from(), .to = r.to() };
    const at = if (copy or to < r.from()) to else to - n;
    const new = [_]Range{.{ .anchor = at, .head = at + n }};
    if (copy) return m.edit(&.{add}, .{ .ranges = &new, .main = 0 });
    try m.edit(if (to < r.from()) &.{ add, del } else &.{ del, add }, .{ .ranges = &new, .main = 0 });
}

// --- Folding --- //

// The smallest range around the cursor's line, or the one that starts on it.
fn rangeAround(m: *Model, line: u32) !?Model.FoldRange {
    var best: ?Model.FoldRange = null;
    for (try m.foldRanges()) |f| {
        if (f.start > line) break;
        if (f.start == line) return f;
        if (f.end >= line and !m.isFolded(f.start)) best = f;
    }
    return best;
}

fn foldHere(m: *Model, a: Allocator, command: Command) !bool {
    var out: std.ArrayList(Model.FoldRange) = .empty;
    var folding = command == .fold;
    for (m.ranges()) |r| {
        const line = m.text.lineAt(r.head);
        if (command != .fold and m.isFolded(line)) {
            try out.append(a, try m.foldStartingAt(line) orelse blk: {
                // Its range may be gone since it was folded.
                for (m.folds.items) |f| if (m.text.lineAt(f.from) == line) break :blk .{ .start = line, .end = m.text.lineAt(f.to) };
                continue;
            });
            continue;
        }
        if (command == .unfold) continue;
        folding = true;
        try out.append(a, try rangeAround(m, line) orelse continue);
    }
    if (out.items.len == 0) return false;
    try m.setFolded(out.items, folding);
    return true;
}

fn foldInside(m: *Model, a: Allocator, folded: bool) !bool {
    const around = try rangeAround(m, m.text.lineAt(m.primary().head)) orelse return false;
    var out: std.ArrayList(Model.FoldRange) = .empty;
    for (try m.foldRanges()) |f| if (f.start >= around.start and f.end <= around.end) try out.append(a, f);
    try m.setFolded(out.items, folded);
    return true;
}

fn foldLevel(m: *Model, a: Allocator, level: u32) !void {
    var out: std.ArrayList(Model.FoldRange) = .empty;
    var open: std.ArrayList(u32) = .empty;
    for (try m.foldRanges()) |f| {
        while (open.items.len > 0 and open.items[open.items.len - 1] < f.start) _ = open.pop();
        if (open.items.len == level) try out.append(a, f);
        try open.append(a, f.end);
    }
    try m.setFolded(out.items, true);
}

fn foldOther(m: *Model, a: Allocator) !void {
    var out: std.ArrayList(Model.FoldRange) = .empty;
    const line = m.text.lineAt(m.primary().head);
    for (try m.foldRanges()) |f| if (line < f.start or line > f.end) try out.append(a, f);
    try m.setFolded(out.items, true);
}
