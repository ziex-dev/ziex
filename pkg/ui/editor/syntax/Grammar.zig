/// A tree-sitter language and what its queries say about it.
const Grammar = @This();

const std = @import("std");
const ts = @import("tree_sitter");
const core = @import("core");
const queries = @import("queries");
const Kind = core.tokens.Kind;
const Modifiers = core.tokens.Modifiers;
const Regex = core.Regex;

pub const Name = enum { zx, css, html, json, javascript, sql };

const Raw = *const fn () callconv(.c) *const ts.Language;

language: *const ts.Language,
highlights: Query,
injections: ?Query,

// The built-in grammar for an LSP `languageId`.
pub fn named(id: []const u8) ?Name {
    const map = std.StaticStringMap(Name).initComptime(.{
        .{ "zig", .zx },
        .{ "zx", .zx },
        .{ "css", .css },
        .{ "html", .html },
        .{ "xml", .html },
        .{ "json", .json },
        .{ "importmap", .json },
        .{ "javascript", .javascript },
        .{ "typescript", .javascript },
        .{ "sql", .sql },
    });
    const name = map.get(id) orelse return null;
    return if (source(name) != null) name else null;
}

const RawQuery = *const fn () callconv(.c) *const ts.Query;
const Source = struct { raw: Raw, highlights: RawQuery, injections: ?RawQuery };

// The queries were parsed by the build (see `precompile.zig`).
fn source(name: Name) ?Source {
    switch (name) {
        inline else => |n| {
            const tag = @tagName(n);
            if (!@hasDecl(queries, tag)) return null;
            return .{
                .raw = @extern(Raw, .{ .name = "tree_sitter_" ++ tag }),
                .highlights = @extern(RawQuery, .{ .name = "zx_query_" ++ tag ++ "_highlights" }),
                .injections = if (@field(queries, tag).injections.len > 0) @extern(RawQuery, .{ .name = "zx_query_" ++ tag ++ "_injections" }) else null,
            };
        },
    }
}

pub fn init(gpa: std.mem.Allocator, name: Name) !Grammar {
    const src = source(name).?;
    var highlights: Query = try .init(gpa, src.highlights());
    errdefer highlights.deinit();
    const injections: ?Query = if (src.injections) |q| try .init(gpa, q()) else null;
    return .{ .language = src.raw(), .highlights = highlights, .injections = injections };
}

pub fn deinit(self: *Grammar) void {
    self.highlights.deinit();
    if (self.injections) |*q| q.deinit();
}

// What a capture paints.
pub const Style = union(enum) {
    paint: struct { kind: Kind, modifiers: Modifiers = .{} },
    // The `\\` that starts each line of the node.
    line_prefix,
    ignore,
};

fn styleOf(capture: []const u8) Style {
    const kinds = std.StaticStringMap(Style).initComptime(.{
        .{ "attribute", paint(.attribute) },
        .{ "boolean", paint(.boolean) },
        .{ "comment", paint(.comment) },
        .{ "comment.documentation", Style{ .paint = .{ .kind = .comment, .modifiers = .{ .documentation = true } } } },
        .{ "conditional", paint(.keyword) },
        .{ "constant", paint(.constant) },
        .{ "constructor", paint(.type) },
        .{ "embedded", paint(.none) },
        .{ "escape", paint(.escape) },
        .{ "field", paint(.property) },
        .{ "float", paint(.number) },
        .{ "function", paint(.function) },
        .{ "function.builtin", paint(.builtin) },
        .{ "keyword", paint(.keyword) },
        .{ "label", paint(.label) },
        .{ "lines.prefix", .line_prefix },
        .{ "module", paint(.module) },
        .{ "number", paint(.number) },
        .{ "operator", paint(.operator) },
        .{ "parameter", paint(.parameter) },
        .{ "property", paint(.property) },
        .{ "punctuation", paint(.punctuation) },
        .{ "punctuation.bracket", paint(.bracket) },
        .{ "storageclass", paint(.keyword) },
        .{ "string", paint(.string) },
        .{ "string.escape", paint(.escape) },
        .{ "string.special.key", paint(.property) },
        .{ "tag", paint(.tag) },
        .{ "tag.error", paint(.@"error") },
        .{ "type", paint(.type) },
        .{ "type.builtin", Style{ .paint = .{ .kind = .type, .modifiers = .{ .default_library = true } } } },
        .{ "type.qualifier", paint(.keyword) },
        .{ "variable", paint(.variable) },
        .{ "variable.builtin", paint(.builtin) },
        .{ "variable.member", paint(.property) },
        .{ "variable.parameter", paint(.parameter) },
    });
    // `keyword.import` is a `keyword` unless it's listed itself.
    var name = capture;
    while (true) {
        if (kinds.get(name)) |style| return style;
        name = name[0 .. std.mem.findScalarLast(u8, name, '.') orelse return .ignore];
    }
}

fn paint(kind: Kind) Style {
    return .{ .paint = .{ .kind = kind } };
}

pub const Query = struct {
    arena: std.heap.ArenaAllocator,
    raw: *const ts.Query,
    // By capture id.
    styles: []const Style,
    // By pattern.
    patterns: []const Pattern,
    content: ?u32 = null,

    pub const Pattern = struct {
        predicates: []const Predicate,
        // What `#set! injection.language` names.
        language: ?Name = null,
    };

    // `raw` stays the caller's.
    pub fn init(gpa: std.mem.Allocator, raw: *const ts.Query) !Query {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        var content: ?u32 = null;
        const styles = try arena.alloc(Style, raw.captureCount());
        for (styles, 0..) |*s, i| {
            const name = raw.captureNameForId(@intCast(i)) orelse "";
            if (std.mem.eql(u8, name, "injection.content")) content = @intCast(i);
            s.* = styleOf(name);
        }
        const patterns = try arena.alloc(Pattern, raw.patternCount());
        for (patterns, 0..) |*p, i| p.* = try pattern(arena, raw, @intCast(i));
        return .{ .arena = arena_state, .raw = raw, .styles = styles, .patterns = patterns, .content = content };
    }

    pub fn deinit(self: *Query) void {
        self.arena.deinit();
    }

    fn pattern(arena: std.mem.Allocator, raw: *const ts.Query, index: u32) !Pattern {
        var out: Pattern = .{ .predicates = &.{} };
        var list: std.ArrayList(Predicate) = .empty;
        var steps = raw.predicatesForPattern(index);
        while (steps.len > 0) {
            var n: usize = 0;
            while (n < steps.len and steps[n].type != .done) n += 1;
            const step = steps[0..n];
            steps = steps[@min(n + 1, steps.len)..];
            if (n < 2 or step[0].type != .string) continue;
            const op = raw.stringValueForId(step[0].value_id) orelse continue;
            if (std.mem.eql(u8, op, "set!")) {
                if (n < 3 or step[1].type != .string or step[2].type != .string) continue;
                if (!std.mem.eql(u8, raw.stringValueForId(step[1].value_id) orelse "", "injection.language")) continue;
                out.language = named(raw.stringValueForId(step[2].value_id) orelse "");
            } else if (try Predicate.parse(arena, raw, op, step[1..])) |p| try list.append(arena, p);
        }
        out.predicates = list.items;
        return out;
    }

    pub fn accepts(self: *const Query, gpa: std.mem.Allocator, match: ts.Query.Match, text: []const u8) !bool {
        for (self.patterns[match.pattern_index].predicates) |p| if (!try p.holds(gpa, match, text)) return false;
        return true;
    }
};

const Predicate = struct {
    capture: u32,
    negated: bool,
    is: union(enum) {
        same: u32,
        one_of: []const []const u8,
        like: Regex,
    },

    // Null for those that don't filter, or need what highlighting doesn't track, like `is-not? local`.
    fn parse(arena: std.mem.Allocator, raw: *const ts.Query, op: []const u8, args: []const ts.Query.PredicateStep) !?Predicate {
        const negated = std.mem.startsWith(u8, op, "not-");
        const name = if (negated) op["not-".len..] else op;
        if (args.len < 2 or args[0].type != .capture) return null;
        var out: Predicate = .{ .capture = args[0].value_id, .negated = negated, .is = undefined };
        if (std.mem.eql(u8, name, "match?")) {
            out.is = .{ .like = try .init(arena, raw.stringValueForId(args[1].value_id) orelse "", .{}) };
        } else if (std.mem.eql(u8, name, "eq?") and args[1].type == .capture) {
            out.is = .{ .same = args[1].value_id };
        } else if (std.mem.eql(u8, name, "eq?") or std.mem.eql(u8, name, "any-of?")) {
            const list = try arena.alloc([]const u8, args.len - 1);
            for (list, args[1..]) |*s, a| s.* = raw.stringValueForId(a.value_id) orelse "";
            out.is = .{ .one_of = list };
        } else return null;
        return out;
    }

    fn holds(self: Predicate, gpa: std.mem.Allocator, match: ts.Query.Match, text: []const u8) !bool {
        for (match.captures) |c| {
            if (c.index != self.capture) continue;
            const got = textOf(c.node, text);
            const yes = switch (self.is) {
                .same => |other| for (match.captures) |o| {
                    if (o.index == other and !std.mem.eql(u8, got, textOf(o.node, text))) break false;
                } else true,
                .one_of => |list| for (list) |s| {
                    if (std.mem.eql(u8, got, s)) break true;
                } else false,
                .like => |re| re.matches(gpa, got) catch |err| switch (err) {
                    error.TooComplex => false,
                    error.OutOfMemory => |e| return e,
                },
            };
            if (yes == self.negated) return false;
        }
        return true;
    }
};

fn textOf(node: ts.Node, text: []const u8) []const u8 {
    return text[@min(node.startByte(), text.len)..@min(node.endByte(), text.len)];
}
