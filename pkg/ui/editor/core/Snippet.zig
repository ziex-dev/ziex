/// A parsed snippet (LSP's syntax): the text to insert, and the stops Tab goes through.
const Snippet = @This();

const std = @import("std");

pub const Stop = struct {
    // Stops with the same number are edited together; 0 comes last.
    number: u32,
    from: u32,
    to: u32,
    choices: []const []const u8 = &.{},
};

pub const Variables = struct {
    ctx: ?*const anyopaque = null,
    get: *const fn (?*const anyopaque, name: []const u8) ?[]const u8 = none,

    fn none(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
        return null;
    }
};

text: []const u8,
// In the order Tab visits them.
stops: []const Stop,

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    vars: Variables,
    at: usize = 0,
    out: std.ArrayList(u8) = .empty,
    stops: std.ArrayList(Stop) = .empty,
    // Default texts, for later stops with the same number and none of their own.
    defaults: std.AutoArrayHashMapUnmanaged(u32, []const u8) = .empty,

    fn until(self: *Parser, end: ?u8, depth: u32) std.mem.Allocator.Error!void {
        while (self.at < self.src.len) {
            const c = self.src[self.at];
            if (c == end) return;
            if (c == '\\' and self.at + 1 < self.src.len) {
                const n = self.src[self.at + 1];
                if (n == '$' or n == '}' or n == '\\') {
                    try self.out.append(self.arena, n);
                    self.at += 2;
                    continue;
                }
            }
            if (c == '$' and depth < 32 and try self.dollar(depth)) continue;
            try self.out.append(self.arena, c);
            self.at += 1;
        }
    }

    fn name(self: *Parser) []const u8 {
        const from = self.at;
        while (self.at < self.src.len and (std.ascii.isAlphanumeric(self.src[self.at]) or self.src[self.at] == '_')) self.at += 1;
        return self.src[from..self.at];
    }

    // False, having moved nowhere, when `$` is just a dollar sign.
    fn dollar(self: *Parser, depth: u32) !bool {
        const start = self.at;
        self.at += 1;
        const braced = self.at < self.src.len and self.src[self.at] == '{';
        if (braced) self.at += 1;
        var word = self.name();
        if (!braced and word.len > 0 and std.ascii.isDigit(word[0])) {
            // `$1a` is stop 1, then `a`.
            var n: usize = 1;
            while (n < word.len and std.ascii.isDigit(word[n])) n += 1;
            self.at -= word.len - n;
            word = word[0..n];
        }
        if (word.len == 0) {
            self.at = start;
            return false;
        }
        const from: u32 = @intCast(self.out.items.len);
        const number: ?u32 = std.fmt.parseInt(u32, word, 10) catch null;
        const value: ?[]const u8 = if (number == null) self.vars.get(self.vars.ctx, word) else null;
        if (value) |v| try self.out.appendSlice(self.arena, v);
        var choices: std.ArrayList([]const u8) = .empty;
        if (braced) {
            const next: u8 = if (self.at < self.src.len) self.src[self.at] else 0;
            switch (next) {
                '}' => {},
                ':' => {
                    self.at += 1;
                    const len = self.out.items.len;
                    const stops = self.stops.items.len;
                    try self.until('}', depth + 1);
                    // A variable with a value has no use for its default.
                    if (value != null) {
                        self.out.shrinkRetainingCapacity(len);
                        self.stops.shrinkRetainingCapacity(stops);
                    }
                },
                '|' => {
                    self.at += 1;
                    var choice: std.ArrayList(u8) = .empty;
                    while (self.at < self.src.len) : (self.at += 1) {
                        const c = self.src[self.at];
                        if (c == '\\' and self.at + 1 < self.src.len) {
                            self.at += 1;
                            try choice.append(self.arena, self.src[self.at]);
                        } else if (c == ',' or c == '|') {
                            try choices.append(self.arena, choice.items);
                            choice = .empty;
                            if (c == '|') {
                                self.at += 1;
                                break;
                            }
                        } else try choice.append(self.arena, c);
                    }
                    if (choices.items.len > 0) try self.out.appendSlice(self.arena, choices.items[0]);
                },
                // Transforms are skipped; the text goes in as it is.
                '/' => {
                    var slashes: usize = 0;
                    var nested: usize = 0;
                    while (self.at < self.src.len) : (self.at += 1) switch (self.src[self.at]) {
                        '\\' => self.at += 1,
                        '/' => slashes += 1,
                        '{' => nested += 1,
                        '}' => if (nested > 0) {
                            nested -= 1;
                        } else break,
                        else => {},
                    };
                },
                else => {},
            }
            if (self.at >= self.src.len or self.src[self.at] != '}') {
                self.out.shrinkRetainingCapacity(from);
                self.at = start;
                return false;
            }
            self.at += 1;
        }
        const n = number orelse return true;
        const got = self.defaults.get(n);
        if (self.out.items.len == from) {
            if (got) |d| try self.out.appendSlice(self.arena, d);
        } else if (got == null) try self.defaults.put(self.arena, n, try self.arena.dupe(u8, self.out.items[from..]));
        try self.stops.append(self.arena, .{ .number = n, .from = from, .to = @intCast(self.out.items.len), .choices = choices.items });
        return true;
    }
};

// Results live in `arena`.
pub fn parse(arena: std.mem.Allocator, src: []const u8, vars: Variables) !Snippet {
    var p: Parser = .{ .arena = arena, .src = src, .vars = vars };
    try p.until(null, 0);
    var last = false;
    for (p.stops.items) |s| last = last or s.number == 0;
    if (!last) try p.stops.append(arena, .{ .number = 0, .from = @intCast(p.out.items.len), .to = @intCast(p.out.items.len) });
    std.sort.block(Stop, p.stops.items, {}, struct {
        fn less(_: void, a: Stop, b: Stop) bool {
            const x = if (a.number == 0) std.math.maxInt(u32) else a.number;
            const y = if (b.number == 0) std.math.maxInt(u32) else b.number;
            return if (x == y) a.from < b.from else x < y;
        }
    }.less);
    return .{ .text = p.out.items, .stops = p.stops.items };
}

test "snippet > stops, defaults, choices and variables" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vars: Variables = .{ .get = struct {
        fn get(_: ?*const anyopaque, n: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, n, "TM_SELECTED_TEXT")) "sel" else null;
        }
    }.get };

    var s = try parse(a, "for (${1:items}) |${2:item}| {\n\t$0\n} // $1 \\$5 $", vars);
    try t.expectEqualStrings("for (items) |item| {\n\t\n} // items $5 $", s.text);
    try t.expectEqual(4, s.stops.len);
    try t.expectEqual(1, s.stops[1].number);
    try t.expectEqual(0, s.stops[3].number);
    try t.expectEqual(22, s.stops[3].from);

    s = try parse(a, "${1|one,t\\,wo|} ${TM_SELECTED_TEXT:x} ${NOPE:${2:inner}} ${1/(a)/${1:up}/g}$1b", vars);
    try t.expectEqualStrings("one sel inner oneoneb", s.text);
    try t.expectEqualStrings("t,wo", s.stops[0].choices[1]);
    try t.expectEqual(s.text.len, s.stops[s.stops.len - 1].from);

    s = try parse(a, "a ${1 b", vars);
    try t.expectEqualStrings("a ${1 b", s.text);
}
