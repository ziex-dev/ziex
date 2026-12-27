/// Regular expressions with JavaScript's syntax, over UTF-8. `^` and `$` match at every line.
const Regex = @This();

const std = @import("std");
const unicode = @import("unicode.zig");

arena: std.heap.ArenaAllocator,
code: []const Inst,
// Capture groups, the whole match included.
groups: u32,
marks: u32,
fold: bool,
// Set when every match starts with it.
first: ?u21,

pub const Options = struct { ignore_case: bool = false };

pub const Error = error{ InvalidRegex, OutOfMemory };

pub const Span = struct { from: u32, to: u32 };

pub const Match = struct {
    // Groups that took no part are null; the first is the whole match.
    groups: [max_groups]?Span = @splat(null),

    pub fn span(self: Match) Span {
        return self.groups[0].?;
    }
};

pub const max_groups = 32;
const max_code = 20_000;
const max_steps = 2_000_000;

const Set = struct { ranges: []const [2]u21, negated: bool };

// Jumps are relative, so a repeated piece can be copied.
const Inst = union(enum) {
    char: u21,
    any,
    set: Set,
    line_start,
    line_end,
    word_boundary: bool,
    save: u32,
    // Tries the first, then the second.
    split: [2]i32,
    jump: i32,
    backref: u32,
    // The length of the piece that follows, which ends in `match`.
    look: struct { len: u32, negated: bool, behind: bool },
    // Stops a loop whose body matched nothing.
    mark: u32,
    progress: u32,
    match,
};

pub fn init(gpa: std.mem.Allocator, pattern: []const u8, options: Options) Error!Regex {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var p: Parser = .{ .arena = arena.allocator(), .src = pattern, .fold = options.ignore_case };
    var code: std.ArrayList(Inst) = .empty;
    try p.alternatives(&code, 0);
    if (p.at < pattern.len) return error.InvalidRegex;
    for (p.backrefs.items) |n| if (n > p.groups) return error.InvalidRegex;
    try code.append(p.arena, .match);
    const first: ?u21 = if (code.items[0] == .char) code.items[0].char else null;
    return .{ .arena = arena, .code = code.items, .groups = p.groups + 1, .marks = p.marks, .fold = options.ignore_case, .first = first };
}

pub fn deinit(self: *Regex) void {
    self.arena.deinit();
}

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    fold: bool,
    at: usize = 0,
    groups: u32 = 0,
    marks: u32 = 0,
    backrefs: std.ArrayList(u32) = .empty,

    const Code = std.ArrayList(Inst);

    fn peek(self: *Parser) ?u8 {
        return if (self.at < self.src.len) self.src[self.at] else null;
    }

    fn eat(self: *Parser, s: []const u8) bool {
        if (!std.mem.startsWith(u8, self.src[self.at..], s)) return false;
        self.at += s.len;
        return true;
    }

    fn next(self: *Parser) Error!u21 {
        if (self.at >= self.src.len) return error.InvalidRegex;
        const d = unicode.decode(self.src, self.at);
        self.at += d.len;
        return d.cp;
    }

    fn alternatives(self: *Parser, out: *Code, depth: u32) Error!void {
        if (depth > 100) return error.InvalidRegex;
        var left: Code = .empty;
        try self.sequence(&left, depth);
        while (self.eat("|")) {
            var right: Code = .empty;
            try self.sequence(&right, depth);
            var both: Code = .empty;
            try both.append(self.arena, .{ .split = .{ 1, @intCast(left.items.len + 2) } });
            try both.appendSlice(self.arena, left.items);
            try both.append(self.arena, .{ .jump = @intCast(right.items.len + 1) });
            try both.appendSlice(self.arena, right.items);
            left = both;
            if (left.items.len > max_code) return error.InvalidRegex;
        }
        try out.appendSlice(self.arena, left.items);
    }

    fn sequence(self: *Parser, out: *Code, depth: u32) Error!void {
        while (self.peek()) |c| {
            if (c == '|' or c == ')') return;
            var atom: Code = .empty;
            const repeatable = try self.piece(&atom, depth);
            try self.quantified(out, atom.items, repeatable);
            if (out.items.len > max_code) return error.InvalidRegex;
        }
    }

    fn quantified(self: *Parser, out: *Code, atom: []const Inst, repeatable: bool) Error!void {
        var min: u32 = 1;
        var max: ?u32 = 1;
        if (self.eat("*")) {
            min = 0;
            max = null;
        } else if (self.eat("+")) {
            max = null;
        } else if (self.eat("?")) {
            min = 0;
        } else if (self.peek() == '{') {
            if (try self.counts()) |c| {
                min = c[0].?;
                max = c[1];
            } else return out.appendSlice(self.arena, atom);
        } else return out.appendSlice(self.arena, atom);
        if (!repeatable) return error.InvalidRegex;
        const lazy = self.eat("?");
        if (max) |m| if (m < min) return error.InvalidRegex;
        if (@max(min, max orelse 0) * atom.len > max_code) return error.InvalidRegex;

        for (0..min) |_| try out.appendSlice(self.arena, atom);
        const n: i32 = @intCast(atom.len);
        if (max) |m| {
            for (0..m - min) |i| {
                const rest: i32 = (n + 1) * @as(i32, @intCast(m - min - i));
                try out.append(self.arena, .{ .split = if (lazy) .{ rest, 1 } else .{ 1, rest } });
                try out.appendSlice(self.arena, atom);
            }
        } else {
            const mark = self.marks;
            self.marks += 1;
            try out.append(self.arena, .{ .split = if (lazy) .{ n + 4, 1 } else .{ 1, n + 4 } });
            try out.append(self.arena, .{ .mark = mark });
            try out.appendSlice(self.arena, atom);
            try out.append(self.arena, .{ .progress = mark });
            try out.append(self.arena, .{ .jump = -(n + 3) });
        }
    }

    // `{2}`, `{2,}`, `{2,5}`; anything else is a literal brace.
    fn counts(self: *Parser) Error!?[2]?u32 {
        const close = std.mem.findScalarPos(u8, self.src, self.at, '}') orelse return null;
        const inner = self.src[self.at + 1 .. close];
        const comma = std.mem.findScalar(u8, inner, ',');
        const min = std.fmt.parseInt(u32, inner[0 .. comma orelse inner.len], 10) catch return null;
        const max: ?u32 = if (comma) |c| (if (c + 1 == inner.len) null else std.fmt.parseInt(u32, inner[c + 1 ..], 10) catch return null) else min;
        if (min > 1000 or (max orelse 0) > 1000) return error.InvalidRegex;
        self.at = close + 1;
        return .{ min, max };
    }

    // False for what can't be repeated.
    fn piece(self: *Parser, out: *Code, depth: u32) Error!bool {
        const c = try self.next();
        switch (c) {
            '^' => {
                try out.append(self.arena, .line_start);
                return false;
            },
            '$' => {
                try out.append(self.arena, .line_end);
                return false;
            },
            '.' => try out.append(self.arena, .any),
            '*', '+', '?' => return error.InvalidRegex,
            '(' => return self.group(out, depth),
            '[' => try out.append(self.arena, .{ .set = try self.set() }),
            '\\' => return self.escape(out),
            else => try out.append(self.arena, .{ .char = self.folded(c) }),
        }
        return true;
    }

    fn folded(self: *Parser, c: u21) u21 {
        return if (self.fold) unicode.lower(c) else c;
    }

    fn group(self: *Parser, out: *Code, depth: u32) Error!bool {
        var look: ?struct { negated: bool, behind: bool } = null;
        var capture: ?u32 = null;
        if (self.eat("?:")) {} else if (self.eat("?=")) {
            look = .{ .negated = false, .behind = false };
        } else if (self.eat("?!")) {
            look = .{ .negated = true, .behind = false };
        } else if (self.eat("?<=")) {
            look = .{ .negated = false, .behind = true };
        } else if (self.eat("?<!")) {
            look = .{ .negated = true, .behind = true };
        } else {
            if (self.eat("?<")) {
                const end = std.mem.findScalarPos(u8, self.src, self.at, '>') orelse return error.InvalidRegex;
                self.at = end + 1;
            } else if (self.peek() == '?') return error.InvalidRegex;
            self.groups += 1;
            if (self.groups >= max_groups) return error.InvalidRegex;
            capture = self.groups;
        }
        var body: Code = .empty;
        try self.alternatives(&body, depth + 1);
        if (!self.eat(")")) return error.InvalidRegex;
        if (look) |l| {
            try out.append(self.arena, .{ .look = .{ .len = @intCast(body.items.len + 1), .negated = l.negated, .behind = l.behind } });
            try out.appendSlice(self.arena, body.items);
            try out.append(self.arena, .match);
            return false;
        }
        if (capture) |n| try out.append(self.arena, .{ .save = n * 2 });
        try out.appendSlice(self.arena, body.items);
        if (capture) |n| try out.append(self.arena, .{ .save = n * 2 + 1 });
        return true;
    }

    const digit = [_][2]u21{.{ '0', '9' }};
    const word = [_][2]u21{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } };
    const space = [_][2]u21{ .{ 9, 13 }, .{ ' ', ' ' }, .{ 0xa0, 0xa0 }, .{ 0x1680, 0x1680 }, .{ 0x2000, 0x200a }, .{ 0x2028, 0x2029 }, .{ 0x202f, 0x202f }, .{ 0x205f, 0x205f }, .{ 0x3000, 0x3000 }, .{ 0xfeff, 0xfeff } };

    fn classOf(c: u21) ?Set {
        return switch (c) {
            'd' => .{ .ranges = &digit, .negated = false },
            'D' => .{ .ranges = &digit, .negated = true },
            'w' => .{ .ranges = &word, .negated = false },
            'W' => .{ .ranges = &word, .negated = true },
            's' => .{ .ranges = &space, .negated = false },
            'S' => .{ .ranges = &space, .negated = true },
            else => null,
        };
    }

    fn escape(self: *Parser, out: *Code) Error!bool {
        const c = try self.next();
        if (classOf(c)) |s| {
            try out.append(self.arena, .{ .set = s });
            return true;
        }
        switch (c) {
            'b', 'B' => {
                try out.append(self.arena, .{ .word_boundary = c == 'b' });
                return false;
            },
            '1'...'9' => {
                var n: u32 = c - '0';
                while (self.peek()) |d| : (self.at += 1) {
                    if (!std.ascii.isDigit(d) or n > 99) break;
                    n = n * 10 + (d - '0');
                }
                if (n >= max_groups) return error.InvalidRegex;
                try self.backrefs.append(self.arena, n);
                try out.append(self.arena, .{ .backref = n });
            },
            else => try out.append(self.arena, .{ .char = self.folded(try self.literal(c)) }),
        }
        return true;
    }

    // The character an escape stands for.
    fn literal(self: *Parser, c: u21) Error!u21 {
        return switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => 0x0c,
            'v' => 0x0b,
            '0' => 0,
            'x' => self.hex(2),
            'u' => if (self.eat("{")) blk: {
                const end = std.mem.findScalarPos(u8, self.src, self.at, '}') orelse return error.InvalidRegex;
                defer self.at = end + 1;
                break :blk std.fmt.parseInt(u21, self.src[self.at..end], 16) catch error.InvalidRegex;
            } else self.hex(4),
            else => c,
        };
    }

    fn hex(self: *Parser, n: usize) Error!u21 {
        if (self.at + n > self.src.len) return error.InvalidRegex;
        defer self.at += n;
        return std.fmt.parseInt(u21, self.src[self.at..][0..n], 16) catch error.InvalidRegex;
    }

    fn set(self: *Parser) Error!Set {
        const negated = self.eat("^");
        var ranges: std.ArrayList([2]u21) = .empty;
        while (!self.eat("]")) {
            const from = switch (try self.member(&ranges)) {
                .class => continue,
                .char => |c| c,
            };
            // `a-z`, but not the last `-` of `[a-]`.
            const ranged = self.peek() == '-' and self.at + 1 < self.src.len and self.src[self.at + 1] != ']';
            if (!ranged) {
                try self.addRange(&ranges, from, from);
                continue;
            }
            self.at += 1;
            switch (try self.member(&ranges)) {
                .class => {
                    try self.addRange(&ranges, from, from);
                    try self.addRange(&ranges, '-', '-');
                },
                .char => |to| {
                    if (to < from) return error.InvalidRegex;
                    try self.addRange(&ranges, from, to);
                },
            }
        }
        return .{ .ranges = ranges.items, .negated = negated };
    }

    fn addRange(self: *Parser, ranges: *std.ArrayList([2]u21), from: u21, to: u21) Error!void {
        try ranges.append(self.arena, .{ from, to });
        if (!self.fold) return;
        // Text is lowercased before it's compared.
        const f = @max(from, 'A');
        const t = @min(to, 'Z');
        if (f <= t) try ranges.append(self.arena, .{ f + 32, t + 32 });
        if (from >= 0x80 and to - from < 0x400) {
            var c = from;
            while (c <= to) : (c += 1) if (unicode.lower(c) != c) try ranges.append(self.arena, .{ unicode.lower(c), unicode.lower(c) });
        }
    }

    fn member(self: *Parser, ranges: *std.ArrayList([2]u21)) Error!union(enum) { class, char: u21 } {
        const c = try self.next();
        if (c != '\\') return .{ .char = c };
        const e = try self.next();
        if (e == 'b') return .{ .char = 8 };
        const s = classOf(e) orelse return .{ .char = try self.literal(e) };
        if (!s.negated) {
            try ranges.appendSlice(self.arena, s.ranges);
            return .class;
        }
        var from: u21 = 0;
        for (s.ranges) |r| {
            if (r[0] > from) try ranges.append(self.arena, .{ from, r[0] - 1 });
            from = r[1] + 1;
        }
        try ranges.append(self.arena, .{ from, 0x10ffff });
        return .class;
    }
};

const Frame = union(enum) {
    branch: struct { pc: u32, pos: u32 },
    slot: struct { index: u32, value: ?u32 },
    mark: struct { index: u32, value: u32 },
};

const Machine = struct {
    re: *const Regex,
    text: []const u8,
    gpa: std.mem.Allocator,
    stack: std.ArrayList(Frame) = .empty,
    slots: [max_groups * 2]?u32 = @splat(null),
    marks: []u32,
    steps: u32 = 0,

    fn step(self: *Machine, pos: *u32) ?u21 {
        if (pos.* >= self.text.len) return null;
        const d = unicode.decode(self.text, pos.*);
        pos.* += d.len;
        return if (self.re.fold) unicode.lower(d.cp) else d.cp;
    }

    // Where the match that starts at `start` ends.
    fn run(self: *Machine, start_pc: u32, start: u32) error{ OutOfMemory, TooComplex }!?u32 {
        const base = self.stack.items.len;
        var pc = start_pc;
        var pos = start;
        while (true) {
            self.steps += 1;
            if (self.steps > max_steps) return error.TooComplex;
            const ok = switch (self.re.code[pc]) {
                .match => {
                    // Keeps captures, drops the other ways to match.
                    self.stack.shrinkRetainingCapacity(base);
                    return pos;
                },
                .char => |c| self.step(&pos) == c,
                .any => if (self.step(&pos)) |c| c != '\n' and c != '\r' else false,
                .set => |s| if (self.step(&pos)) |c| inSet(s, c) else false,
                .line_start => pos == 0 or self.text[pos - 1] == '\n',
                .line_end => pos == self.text.len or self.text[pos] == '\n',
                .word_boundary => |want| want == (self.wordAt(pos) != (pos > 0 and self.wordBefore(pos))),
                .save => |n| blk: {
                    try self.stack.append(self.gpa, .{ .slot = .{ .index = n, .value = self.slots[n] } });
                    self.slots[n] = pos;
                    break :blk true;
                },
                .mark => |n| blk: {
                    try self.stack.append(self.gpa, .{ .mark = .{ .index = n, .value = self.marks[n] } });
                    self.marks[n] = pos;
                    break :blk true;
                },
                .progress => |n| self.marks[n] != pos,
                .split => |to| {
                    try self.stack.append(self.gpa, .{ .branch = .{ .pc = offset(pc, to[1]), .pos = pos } });
                    pc = offset(pc, to[0]);
                    continue;
                },
                .jump => |to| {
                    pc = offset(pc, to);
                    continue;
                },
                .backref => |n| self.repeats(n, &pos),
                .look => |l| blk: {
                    const found = try self.looks(pc + 1, pos, l.behind);
                    if (found == l.negated) break :blk false;
                    pc += 1 + l.len;
                    continue;
                },
            };
            if (ok) {
                pc += 1;
                continue;
            }
            while (true) {
                if (self.stack.items.len == base) return null;
                switch (self.stack.pop().?) {
                    .slot => |s| self.slots[s.index] = s.value,
                    .mark => |m| self.marks[m.index] = m.value,
                    .branch => |b| {
                        pc = b.pc;
                        pos = b.pos;
                        break;
                    },
                }
            }
        }
    }

    fn looks(self: *Machine, pc: u32, pos: u32, behind: bool) error{ OutOfMemory, TooComplex }!bool {
        if (!behind) return try self.run(pc, pos) != null;
        // Tries every start before it, nearest first; enough for the short ones people write.
        var from = pos;
        while (true) {
            if (try self.run(pc, from)) |end| if (end == pos) return true;
            if (from == 0 or pos - from > 256) return false;
            from -= unicode.decodeBefore(self.text, from).len;
        }
    }

    fn repeats(self: *Machine, n: u32, pos: *u32) bool {
        const from = self.slots[n * 2] orelse return true;
        const to = self.slots[n * 2 + 1] orelse return true;
        var at = from;
        while (at < to) if (self.step(&at) != self.step(pos)) return false;
        return true;
    }

    fn wordAt(self: *Machine, pos: u32) bool {
        return pos < self.text.len and unicode.class(unicode.decode(self.text, pos).cp) == .word;
    }

    fn wordBefore(self: *Machine, pos: u32) bool {
        return unicode.class(unicode.decodeBefore(self.text, pos).cp) == .word;
    }
};

fn offset(pc: u32, by: i32) u32 {
    return @intCast(@as(i64, pc) + by);
}

fn inSet(s: Set, c: u21) bool {
    for (s.ranges) |r| if (c >= r[0] and c <= r[1]) return !s.negated;
    return s.negated;
}

pub const FindError = error{ OutOfMemory, TooComplex };

// The first match at or after `from`.
pub fn find(self: *const Regex, gpa: std.mem.Allocator, text: []const u8, from: u32) FindError!?Match {
    var buf: [64]u32 = undefined;
    const marks = if (self.marks <= buf.len) buf[0..self.marks] else try gpa.alloc(u32, self.marks);
    defer if (self.marks > buf.len) gpa.free(marks);
    @memset(marks, 0);
    var m: Machine = .{ .re = self, .text = text, .gpa = gpa, .marks = marks };
    defer m.stack.deinit(gpa);
    const literal: ?u8 = if (self.first) |c| (if (!self.fold and c < 0x80) @intCast(c) else null) else null;
    var start = from;
    while (true) {
        if (literal) |c| start = @intCast(std.mem.findScalarPos(u8, text, start, c) orelse return null);
        m.steps = 0;
        if (try m.run(0, start)) |end| {
            var match: Match = .{};
            match.groups[0] = .{ .from = start, .to = end };
            for (match.groups[1..self.groups], 1..) |*g, i| {
                const f = m.slots[i * 2] orelse continue;
                g.* = .{ .from = f, .to = m.slots[i * 2 + 1] orelse continue };
            }
            return match;
        }
        if (start >= text.len) return null;
        m.slots = @splat(null);
        start += unicode.decode(text, start).len;
    }
}

pub fn matches(self: *const Regex, gpa: std.mem.Allocator, text: []const u8) FindError!bool {
    return try self.find(gpa, text, 0) != null;
}

fn expectMatch(pattern: []const u8, text: []const u8, want: ?[]const u8) !void {
    return expectGroup(pattern, text, 0, want, .{});
}

fn expectGroup(pattern: []const u8, text: []const u8, group: usize, want: ?[]const u8, options: Options) !void {
    const t = std.testing;
    var re = try init(t.allocator, pattern, options);
    defer re.deinit();
    const m = try re.find(t.allocator, text, 0);
    const got: ?[]const u8 = if (m) |x| (if (x.groups[group]) |g| text[g.from..g.to] else null) else null;
    if (want) |w| try t.expectEqualStrings(w, got orelse return error.NoMatch) else try t.expectEqual(null, got);
}

test "regex > syntax" {
    try expectMatch("a.c", "xabcx", "abc");
    try expectMatch("a.c", "a\nc", null);
    try expectMatch("^b+$", "a\nbbb\nc", "bbb");
    try expectMatch("a*?b", "aaab", "aaab");
    try expectMatch("<.+?>", "<a><b>", "<a>");
    try expectMatch("<.+>", "<a><b>", "<a><b>");
    try expectMatch("cat|dog|bird", "a bird", "bird");
    try expectMatch("(?:ab){2,3}", "ababababab", "ababab");
    try expectMatch("a{2}", "aaa", "aa");
    try expectMatch("a{2,}", "caaaa", "aaaa");
    try expectMatch("x{", "x{", "x{");
    try expectMatch("[^a-c\\d]+", "ab1xyz2", "xyz");
    try expectMatch("[\\w-]+", "  foo-bar ", "foo-bar");
    try expectMatch("[a-]+", "b-a-", "-a-");
    try expectMatch("\\bfoo\\b", "xfoo foo", "foo");
    try expectMatch("\\u{1F600}|\\x41", "A", "A");
    try expectMatch("é+", "caféé", "éé");
    try expectMatch("[α-ω]+", "abc λόγος", "λ");
    try expectMatch("a(?=b)", "ac ab", "a");
    try expectMatch("a(?!c)\\w", "ac ab", "ab");
    try expectMatch("(?<=\\$)\\d+", "5 $42", "42");
    try expectMatch("(?<!\\$)\\b\\d+", "$42 5", "5");
    try expectMatch("", "abc", "");
}

test "regex > groups and backreferences" {
    try expectGroup("(\\w+)@(\\w+)", "me@home", 2, "home", .{});
    try expectGroup("(a)|(b)", "b", 1, null, .{});
    try expectGroup("(?<year>\\d{4})", "in 2026", 1, "2026", .{});
    try expectMatch("(['\"]).*?\\1", "x 'a\"b' y", "'a\"b'");
    try expectGroup("(a|b)*", "abab", 1, "b", .{});
}

test "regex > ignoring case" {
    try expectGroup("ÉCOLE", "l'école", 0, "école", .{ .ignore_case = true });
    try expectGroup("[A-C]+", "xaBc", 0, "aBc", .{ .ignore_case = true });
    try expectGroup("(x)\\1", "aXx", 0, "Xx", .{ .ignore_case = true });
}

test "regex > empty loops end and runaway patterns stop" {
    const t = std.testing;
    try expectMatch("(a*)*b", "aab", "aab");
    try expectMatch("(?:)*x", "x", "x");
    var re = try init(t.allocator, "(a+)+$", .{});
    defer re.deinit();
    try t.expectError(error.TooComplex, re.find(t.allocator, &@as([40]u8, @splat('a')) ++ "!", 0));
}

test "regex > errors" {
    for ([_][]const u8{ "(", ")", "[a", "*a", "a**", "\\", "a{3,1}", "(?x)", "[z-a]", "\\1", "^*" }) |bad| {
        try std.testing.expectError(error.InvalidRegex, init(std.testing.allocator, bad, .{}));
    }
}
