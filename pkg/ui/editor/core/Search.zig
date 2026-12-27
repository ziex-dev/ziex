/// What the find panel looks for, and replacing it.
const Search = @This();

const std = @import("std");
const Regex = @import("Regex.zig");
const unicode = @import("unicode.zig");

pub const Query = struct {
    text: []const u8 = "",
    match_case: bool = false,
    whole_word: bool = false,
    regex: bool = false,
};

pub const Span = Regex.Span;

gpa: std.mem.Allocator,
regex: Regex,
query: Query,

// Everything is a regex underneath, so options combine.
pub fn init(gpa: std.mem.Allocator, query: Query) Regex.Error!Search {
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(gpa);
    if (query.regex) {
        try pattern.appendSlice(gpa, query.text);
    } else for (query.text) |c| {
        if (std.mem.findScalar(u8, "\\^$.*+?()[]{}|", c) != null) try pattern.append(gpa, '\\');
        try pattern.append(gpa, c);
    }
    return .{ .gpa = gpa, .query = query, .regex = try .init(gpa, pattern.items, .{ .ignore_case = !query.match_case }) };
}

pub fn deinit(self: *Search) void {
    self.regex.deinit();
}

pub fn next(self: *const Search, text: []const u8, from: u32) Regex.FindError!?Regex.Match {
    var at = from;
    while (at <= text.len) {
        const m = try self.regex.find(self.gpa, text, at) orelse return null;
        const s = m.span();
        if (s.to > s.from and (!self.query.whole_word or isWhole(text, s))) return m;
        if (s.from >= text.len) return null;
        at = s.from + unicode.decode(text, s.from).len;
    }
    return null;
}

// Both ends are where a word could end: next to a character of another kind.
fn isWhole(text: []const u8, s: Span) bool {
    const c = unicode.class;
    if (s.from > 0) {
        const first = c(unicode.decode(text, s.from).cp);
        if (first == .word and c(unicode.decodeBefore(text, s.from).cp) == .word) return false;
    }
    if (s.to < text.len) {
        const last = c(unicode.decodeBefore(text, s.to).cp);
        if (last == .word and c(unicode.decode(text, s.to).cp) == .word) return false;
    }
    return true;
}

pub const max_matches = 20_000;

// Matches inside `within`, up to `max_matches`.
pub fn all(self: *const Search, gpa: std.mem.Allocator, text: []const u8, within: Span) Regex.FindError![]Span {
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(gpa);
    var at = within.from;
    while (out.items.len < max_matches) {
        const m = try self.next(text, at) orelse break;
        const s = m.span();
        if (s.to > within.to) break;
        try out.append(gpa, s);
        at = s.to;
    }
    return out.toOwnedSlice(gpa);
}

// What replaces a match: for a regex, with `$1`, `$&`, `$$`, `\n` and `\t`.
pub fn expand(self: *const Search, gpa: std.mem.Allocator, text: []const u8, m: Regex.Match, replacement: []const u8) ![]u8 {
    if (!self.query.regex) return gpa.dupe(u8, replacement);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < replacement.len) : (i += 1) {
        const c = replacement[i];
        const n: u8 = if (i + 1 < replacement.len) replacement[i + 1] else 0;
        if (c == '\\' and (n == 'n' or n == 't' or n == '\\')) {
            try out.append(gpa, switch (n) {
                'n' => '\n',
                't' => '\t',
                else => '\\',
            });
            i += 1;
        } else if (c == '$' and n == '$') {
            try out.append(gpa, '$');
            i += 1;
        } else if (c == '$' and (n == '&' or std.ascii.isDigit(n))) {
            var group: usize = if (n == '&') 0 else n - '0';
            i += 1;
            if (n != '&' and i + 1 < replacement.len and std.ascii.isDigit(replacement[i + 1])) {
                const two = group * 10 + replacement[i + 1] - '0';
                if (two < self.regex.groups) {
                    group = two;
                    i += 1;
                }
            }
            if (group < Regex.max_groups) if (m.groups[group]) |g| try out.appendSlice(gpa, text[g.from..g.to]);
        } else try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

fn count(query: Query, text: []const u8) !usize {
    const t = std.testing;
    var s: Search = try .init(t.allocator, query);
    defer s.deinit();
    const found = try s.all(t.allocator, text, .{ .from = 0, .to = @intCast(text.len) });
    defer t.allocator.free(found);
    return found.len;
}

test "search > options" {
    const t = std.testing;
    const text = "foo Foo foobar f.o\nfoo";
    try t.expectEqual(4, try count(.{ .text = "foo" }, text));
    try t.expectEqual(3, try count(.{ .text = "foo", .match_case = true }, text));
    try t.expectEqual(3, try count(.{ .text = "foo", .whole_word = true }, text));
    try t.expectEqual(1, try count(.{ .text = "f.o" }, text));
    try t.expectEqual(5, try count(.{ .text = "f.o", .regex = true }, text));
    try t.expectEqual(1, try count(.{ .text = "o\nf" }, text));
    try t.expectEqual(0, try count(.{ .text = "x*", .regex = true }, text));
    try t.expectEqual(1, try count(.{ .text = "->", .whole_word = true }, "a->b"));
}

test "search > replacement text" {
    const t = std.testing;
    var s: Search = try .init(t.allocator, .{ .text = "(\\w+) (\\w+)", .regex = true });
    defer s.deinit();
    const text = "hello world";
    const m = (try s.next(text, 0)).?;
    const out = try s.expand(t.allocator, text, m, "$2,\\n$1 $& $$1 $9");
    defer t.allocator.free(out);
    try t.expectEqualStrings("world,\nhello hello world $1 ", out);
}
