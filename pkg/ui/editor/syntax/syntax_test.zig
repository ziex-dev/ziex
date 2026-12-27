const std = @import("std");
const core = @import("core");
const Document = @import("Document.zig");
const Grammar = @import("Grammar.zig");
const t = std.testing;

fn expectKinds(name: Grammar.Name, src: []const u8, want: []const struct { []const u8, core.tokens.Kind }) !void {
    var grammars: Document.Grammars = .init(t.allocator);
    defer grammars.deinit();
    var doc: Document = try .init(t.allocator, &grammars, name, src);
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const tokens = try doc.tokens(arena.allocator(), 0, doc.text.len());
    var at: usize = 0;
    for (want) |w| {
        const pos = std.mem.findPos(u8, src, at, w[0]) orelse return error.NotInSource;
        at = pos + w[0].len;
        const got: core.tokens.Kind = for (tokens) |k| {
            if (k.from <= pos and k.to >= at) break k.kind;
        } else .none;
        if (got == w[1]) continue;
        std.debug.print("{s}: expected {t}, found {t}\n", .{ w[0], w[1], got });
        for (tokens) |k| std.debug.print("  {t} {s}\n", .{ k.kind, src[k.from..k.to] });
        return error.WrongKind;
    }
}

test "syntax > zig" {
    try expectKinds(.zx,
        \\/// Doc.
        \\const std = @import("std");
        \\pub fn add(a: u32, b: Foo) !void {
        \\    const s = "x\n";
        \\    if (a and true) return std.debug.print("hi", .{ .n = 1.5 });
        \\    const m =
        \\        \\one
        \\    ;
        \\}
    , &.{
        .{ "/// Doc.", .comment },
        .{ "const", .keyword },
        .{ "std", .module },
        .{ "@import", .keyword },
        .{ "\"std\"", .string },
        .{ "pub", .keyword },
        .{ "add", .function },
        .{ "(", .bracket },
        .{ "a", .parameter },
        .{ "u32", .type },
        .{ "Foo", .type },
        .{ "\"x", .string },
        .{ "\\n", .escape },
        .{ "and", .keyword },
        .{ "true", .boolean },
        .{ "print", .function },
        .{ "1.5", .number },
        .{ "\\\\", .string_prefix },
        .{ "one", .string },
    });
}

test "syntax > zx" {
    try expectKinds(.zx,
        \\pub fn Page(ctx: zx.PageContext) zx.Component {
        \\    return (
        \\        <main @allocator={ctx.arena} class="big">
        \\            <Button title={name} />
        \\            {if (ok) (<p>Yes</p>) else (<b>No</b>)}
        \\        </main>
        \\    );
        \\}
    , &.{
        .{ "<", .bracket },
        .{ "main", .tag },
        .{ "@allocator", .builtin },
        .{ "ctx", .variable },
        .{ "class", .attribute },
        .{ "\"big\"", .string },
        .{ "Button", .tag },
        .{ "title", .attribute },
        .{ "if", .keyword },
        .{ "p", .tag },
        .{ "Yes", .none },
        .{ "</", .bracket },
    });
}

test "syntax > the rest" {
    try expectKinds(.css, "/* c */\n.card > a:hover { --gap: 4px; color: #fff; margin: var(--gap); }\n@media (min-width: 2em) {}", &.{
        .{ "/* c */", .comment },
        .{ "card", .property },
        .{ "a", .tag },
        .{ "hover", .attribute },
        .{ "--gap", .variable },
        .{ "4", .number },
        .{ "px", .type },
        .{ "color", .property },
        .{ "#fff", .string },
        .{ "var", .function },
        .{ "--gap", .variable },
        .{ "@media", .keyword },
    });
    try expectKinds(.json, "{\"a\\n\": [1, true, null, \"b\"]}", &.{
        .{ "{", .bracket },
        .{ "\"a", .property },
        .{ "\\n", .escape },
        .{ "1", .number },
        .{ "null", .constant },
        .{ "\"b\"", .string },
    });
    try expectKinds(.javascript, "class A { m(x) { return `a${x + 1}b`; } }\nconst el = <div id=\"q\">{A.B}</div>;", &.{
        .{ "class", .keyword },
        .{ "A", .type },
        .{ "m", .function },
        .{ "x", .parameter },
        .{ "`a", .string },
        .{ "x", .variable },
        .{ "+", .operator },
        .{ "1", .number },
        .{ "b`", .string },
        .{ "div", .tag },
        .{ "id", .attribute },
    });
    try expectKinds(.sql, "SELECT u.name, count(*) FROM users u WHERE id = 1 -- c", &.{
        .{ "SELECT", .keyword },
        .{ "name", .property },
        .{ "count", .function },
        .{ "users", .type },
        .{ "1", .number },
        .{ "-- c", .comment },
    });
}

test "syntax > languages inside others" {
    try expectKinds(.html,
        \\<!DOCTYPE html>
        \\<style>.a { color: red }</style>
        \\<script>const x = 1;</script>
        \\<script type="application/json">{"k": 2}</script>
        \\<p class="b">&amp; text</p>
    , &.{
        .{ "style", .tag },
        .{ "color", .property },
        .{ "const", .keyword },
        .{ "\"k\"", .property },
        .{ "class", .attribute },
        .{ "\"b\"", .string },
        .{ "&amp;", .escape },
        .{ "text", .none },
    });
    try expectKinds(.zx,
        \\fn f() void {
        \\    db.run("SELECT id FROM users", .{"SELECT"});
        \\    db.run(
        \\        \\SELECT id
        \\        \\FROM users
        \\    , .{});
        \\}
    , &.{
        .{ "SELECT", .keyword },
        .{ "id", .property },
        .{ "\"SELECT\"", .string },
        .{ "\\\\", .string_prefix },
        .{ "SELECT", .keyword },
        .{ "\\\\", .string_prefix },
        .{ "FROM", .keyword },
        .{ "users", .type },
    });
}

fn expectFolds(name: Grammar.Name, src: []const u8, want: []const [2]u32) !void {
    var grammars: Document.Grammars = .init(t.allocator);
    defer grammars.deinit();
    var doc: Document = try .init(t.allocator, &grammars, name, src);
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try doc.folds(arena.allocator());
    errdefer for (got) |f| std.debug.print("{d}-{d}\n", .{ f.start, f.end });
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| try t.expectEqual(w, [2]u32{ g.start, g.end });
}

test "syntax > folds" {
    try expectFolds(.zx,
        \\// one
        \\// two
        \\const a = 1; // x
        \\const b = 1; // y
        \\fn f() void {
        \\    g(.{
        \\        1,
        \\    });
        \\    const s =
        \\        \\a
        \\        \\b
        \\    ;
        \\    return (
        \\        <div>
        \\            <p>x</p>
        \\        </div>
        \\    );
        \\}
    , &.{ .{ 0, 1 }, .{ 4, 16 }, .{ 5, 6 }, .{ 9, 10 }, .{ 12, 15 }, .{ 13, 14 } });
    try expectFolds(.html, "<style>\n.a {\n  color: red\n}\n</style>\n<!--\nx\n-->", &.{ .{ 0, 3 }, .{ 1, 2 }, .{ 5, 7 } });
    try expectFolds(.json, "{\n  \"a\": [\n    1\n  ]\n}", &.{ .{ 0, 3 }, .{ 1, 2 } });
    // The bracket left open doesn't hide the one around it.
    try expectFolds(.javascript, "f({\n  a: [1,\n  b: 2\n});", &.{.{ 0, 2 }});
}

// Whatever is typed, an updated tree says what a new one would.
test "syntax > edits match a fresh parse" {
    const cases = [_]struct { Grammar.Name, []const u8, []const []const u8 }{
        .{ .zx, "const a = 1;\npub fn P(a: T) zx.Component {\n    db.run(\"SELECT 1\", .{});\n    return (<p class=\"a\">{a}</p>);\n}\n", &.{ "\"", "{", "}", "<b>", "</b>", "\n", "x", "//", "\\\\ é", "SELECT", "" } },
        .{ .html, "<style>a { b: c }</style>\n<script>let a = 1;</script>\n<p a=\"b\">x</p>\n", &.{ "<style>", "</style>", "<script>", "</script>", "{", "}", "\"", "x", "\n", "é", "" } },
        .{ .css, "a { b: c }\n@media x { .d { --e: 1px } }\n", &.{ "{", "}", "/*", "*/", ";", "x", "\n", "" } },
        .{ .javascript, "const f = (a) => `x${a}`;\n", &.{ "`", "${", "}", "/", "\n", "a", "(", "" } },
    };
    var grammars: Document.Grammars = .init(t.allocator);
    defer grammars.deinit();
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    for (cases) |case| {
        var doc: Document = try .init(t.allocator, &grammars, case[0], case[1]);
        defer doc.deinit();
        for (0..400) |round| {
            var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const text = &doc.text;
            const a = text.boundary(r.uintAtMost(u32, text.len()));
            const b = text.boundary(@min(text.len(), a + r.uintAtMost(u32, 4)));
            const c = text.boundary(b + r.uintAtMost(u32, text.len() - b));
            const pieces = case[2];
            try doc.edit(&.{
                .{ .from = @min(a, b), .to = @max(a, b), .insert = pieces[r.uintLessThan(usize, pieces.len)] },
                .{ .from = @max(b, c), .to = @max(b, c), .insert = if (round % 3 == 0) pieces[r.uintLessThan(usize, pieces.len)] else "" },
            });
            if (round % 4 == 0) continue;
            const got = try doc.tokens(arena, 0, text.len());
            var fresh: Document = try .init(t.allocator, &grammars, case[0], text.all());
            defer fresh.deinit();
            const want = try fresh.tokens(arena, 0, text.len());
            t.expectEqualSlices(core.tokens.Token, want, got) catch |err| {
                std.debug.print("round {d} of {t}:\n{s}\n", .{ round, case[0], text.all() });
                return err;
            };
            // A window says what the whole does there.
            const from = r.uintAtMost(u32, text.len());
            const to = @min(text.len(), from + 20);
            for (try doc.tokens(arena, from, to)) |k| {
                const whole = for (want) |w| {
                    if (w.from <= k.from and w.to >= k.to) break w;
                } else return error.NotInWhole;
                try t.expectEqual(whole.kind, k.kind);
            }
            if (text.len() > 600) try doc.edit(&.{.{ .from = 0, .to = text.boundary(400) }});
        }
    }
}

test "syntax > a service keeps texts by id" {
    const Service = @import("Service.zig");
    var s: Service = .init(t.allocator);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const edits: []const []const core.change.Change = &.{ &.{.{ .from = 0, .to = 1, .insert = "[" }}, &.{.{ .from = 2, .to = 3, .insert = ",\n2\n]" }} };
    try t.expect((try s.highlight(arena, .{ .id = 1, .language = "json", .edits = edits, .from = 0, .to = 9 })).unknown);
    _ = try s.highlight(arena, .{ .id = 1, .language = "json", .text = "{1}", .from = 0, .to = 9 });
    const got = try s.highlight(arena, .{ .id = 1, .language = "json", .edits = edits, .from = 0, .to = 9 });
    try t.expectEqualStrings("[1,\n2\n]", s.documents.get(1).?.text.all());
    try t.expectEqual(core.tokens.Kind.number, got.tokens[1].kind);
    try t.expectEqual(1, got.folds.?.len);
    try t.expectEqual(0, (try s.highlight(arena, .{ .id = 2, .language = "cobol", .text = "x", .from = 0, .to = 1 })).tokens.len);
    s.close(1);
    try t.expect((try s.highlight(arena, .{ .id = 1, .language = "json", .from = 0, .to = 9 })).unknown);
}

test "syntax > the build's queries are what tree-sitter parses" {
    const ts = @import("tree_sitter");
    const sources = @import("sources.zig");
    inline for (@typeInfo(@import("queries")).@"struct".decl_names) |tag| {
        var g: Grammar = try .init(t.allocator, @field(Grammar.Name, tag));
        defer g.deinit();
        try expectSameQuery(g.language, comptime sources.highlights(tag), g.highlights.raw);
        const injections = comptime sources.injections(tag);
        try t.expectEqual(injections.len > 0, g.injections != null);
        if (g.injections) |q| try expectSameQuery(g.language, injections, q.raw);

        // The same captures, in the same order.
        const parser: *ts.Parser = .create();
        defer parser.destroy();
        try parser.setLanguage(g.language);
        const text = switch (@field(Grammar.Name, tag)) {
            .zx => @embedFile("Document.zig") ++ "\nfn P() zx.Component {\n    return (<div class=\"a\" id={x}>Hi {name}<style>a { color: red; }</style></div>);\n}\n",
            .css => "@media (min-width: 1px) { a:hover, .b > #c { --x: 1px; color: #fff !important; width: calc(1px + 2%); } }",
            .html => "<!doctype html><script type=\"importmap\">{}</script><style>a{}</style><p class=\"a\">&amp;</p></b>",
            .json => "{\"a\": [1, true, null, \"x\\n\"]}",
            .javascript => "class A { b = 1; get(x) { return this.x?.y(`${x}\\n`); } }\nfoo.bar = () => <B c={1} />; const { d } = new E(/r/g);",
            .sql => "SELECT a, count(*) FROM \"b\" AS c WHERE d = 'x' AND e > 1.5 -- y\nORDER BY a;",
        };
        const tree = parser.parseString(text, null).?;
        defer tree.destroy();
        var at: u32 = 0;
        const parsed: *ts.Query = try .create(g.language, comptime sources.highlights(tag), &at);
        defer parsed.destroy();
        const a: *ts.QueryCursor = .create();
        defer a.destroy();
        const b: *ts.QueryCursor = .create();
        defer b.destroy();
        a.exec(parsed, tree.rootNode());
        b.exec(g.highlights.raw, tree.rootNode());
        var count: usize = 0;
        while (a.nextMatch()) |want| : (count += 1) {
            const got = b.nextMatch() orelse return error.MissingMatch;
            try t.expectEqual(want.pattern_index, got.pattern_index);
            try t.expectEqual(want.captures.len, got.captures.len);
            for (want.captures, got.captures) |w, c| {
                try t.expectEqual(w.index, c.index);
                try t.expectEqual(w.node.id, c.node.id);
            }
        }
        try t.expect(b.nextMatch() == null);
        try t.expect(count > 3);
    }
}

fn expectSameQuery(language: anytype, src: []const u8, got: anytype) !void {
    const ts = @import("tree_sitter");
    var at: u32 = 0;
    const want: *ts.Query = try .create(language, src, &at);
    defer want.destroy();
    try t.expectEqual(want.patternCount(), got.patternCount());
    try t.expectEqual(want.captureCount(), got.captureCount());
    try t.expectEqual(want.stringCount(), got.stringCount());
    for (0..want.captureCount()) |i| try t.expectEqualStrings(want.captureNameForId(@intCast(i)).?, got.captureNameForId(@intCast(i)).?);
    for (0..want.stringCount()) |i| try t.expectEqualStrings(want.stringValueForId(@intCast(i)).?, got.stringValueForId(@intCast(i)).?);
    for (0..want.patternCount()) |i| {
        const n: u32 = @intCast(i);
        try t.expectEqualSlices(ts.Query.PredicateStep, want.predicatesForPattern(n), got.predicatesForPattern(n));
        try t.expectEqual(want.isPatternRooted(n), got.isPatternRooted(n));
        try t.expectEqual(want.isPatternNonLocal(n), got.isPatternNonLocal(n));
        for (0..want.captureCount()) |c| try t.expectEqual(want.captureQuantifierForId(n, @intCast(c)), got.captureQuantifierForId(n, @intCast(c)));
    }
    for (0..src.len) |i| try t.expectEqual(want.isPatternGuaranteedAtStep(@intCast(i)), got.isPatternGuaranteedAtStep(@intCast(i)));
}
