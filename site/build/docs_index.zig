// docs_index <out.zig> <src dir> [--prose=<file>]... [--code=<file>]... [--id=<hash of src>]
//
// Indexes what the docs refer to, for app/pages/reference/symbols.zig to check at comptime:
//   decls     where each public declaration and field in `src` is, keyed like `@typeName`
//   prose     every `code span` in the docs that names an API; each must resolve
//   code      every `zx.…` path in the snippets; those that resolve become links
//   commands  every `zx …` command line in the docs, without the `zx`
//   sections  every `// --- name ---` snippet, as "<file>/<name>"
const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Set = std.array_hash_map.String(void);

const Loc = struct { path: []const u8, line: usize };

const Index = struct {
    arena: Allocator,
    decls: std.array_hash_map.String(Loc) = .empty,
    prose: Set = .empty,
    code: Set = .empty,
    commands: Set = .empty,
    sections: Set = .empty,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.Usage;
    var index: Index = .{ .arena = arena };

    var src = try Dir.cwd().openDir(io, args[2], .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        try addDecls(&index, path, try src.readFileAllocOptions(io, entry.path, arena, .unlimited, .of(u8), 0));
    }

    for (args[3..]) |arg| {
        const eq = std.mem.findScalar(u8, arg, '=') orelse return error.Usage;
        if (std.mem.eql(u8, arg[0..eq], "--id")) continue;
        const source = try Dir.cwd().readFileAlloc(io, arg[eq + 1 ..], arena, .unlimited);
        if (std.mem.eql(u8, arg[0..eq], "--prose")) {
            const is_zig = std.mem.endsWith(u8, arg, ".zig");
            try addProse(&index, if (is_zig) try std.mem.replaceOwned(u8, arena, source, "\\\"", "\"") else source);
        } else {
            try addPaths(&index, source);
            try addSections(&index, Dir.path.basename(arg[eq + 1 ..]), source);
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("pub const Loc = struct { path: []const u8, line: u32 };\n\npub const decls = struct {\n");
    for (index.decls.keys(), index.decls.values()) |name, loc|
        try w.print("    pub const {f}: Loc = .{{ .path = \"{s}\", .line = {d} }};\n", .{ std.zig.fmtIdFlags(name, .{ .allow_primitive = false }), loc.path, loc.line });
    try w.writeAll("};\n\npub const sections = struct {\n");
    for (index.sections.keys()) |name| try w.print("    pub const @\"{f}\" = {{}};\n", .{std.zig.fmtString(name)});
    try w.writeAll("};\n");
    for ([_][]const u8{ "prose", "code", "commands" }, [_]Set{ index.prose, index.code, index.commands }) |name, set| {
        try w.print("\npub const {s} = [_][]const u8{{\n", .{name});
        for (set.keys()) |key| try w.print("    \"{f}\",\n", .{std.zig.fmtString(key)});
        try w.writeAll("};\n");
    }
    try Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = out.written() });
}

// `@typeName` of a declaration's container is the file path with dots, then the names of the
// declarations around it, so nesting is tracked by braces: each level keeps the last name declared.
fn addDecls(index: *Index, path: []const u8, source: [:0]const u8) !void {
    const arena = index.arena;
    const file = try arena.dupe(u8, path[0 .. path.len - ".zig".len]);
    std.mem.replaceScalar(u8, file, '/', '.');
    try index.decls.put(arena, file, .{ .path = path, .line = 1 });
    // Generated bindings and CSS properties have tens of thousands of members: only their top level.
    const top_only = source.len > 256 * 1024;

    const Level = struct { path: []const u8, name: ?[]const u8 = null };
    var levels: std.ArrayList(Level) = .empty;
    try levels.append(arena, .{ .path = file });

    var tokenizer: std.zig.Tokenizer = .init(source);
    var line: usize = 1;
    var pos: usize = 0;
    var parens: usize = 0;
    var prev: std.zig.Token.Tag = .semicolon;
    var is_pub = false;
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        line += std.mem.countScalar(u8, source[pos..token.loc.start], '\n');
        pos = token.loc.start;
        const text = source[token.loc.start..token.loc.end];
        const level = &levels.items[levels.items.len - 1];
        switch (token.tag) {
            .l_paren => parens += 1,
            .r_paren => parens -|= 1,
            .l_brace => try levels.append(arena, .{
                .path = if (level.name) |name| try std.mem.concat(arena, u8, &.{ level.path, ".", name }) else level.path,
            }),
            .r_brace => if (levels.items.len > 1) {
                _ = levels.pop();
            },
            .semicolon => level.name = null,
            .keyword_pub => is_pub = true,
            .identifier => if (prev == .keyword_const or prev == .keyword_var or prev == .keyword_fn) {
                if (parens == 0) {
                    level.name = text;
                    const is_generic = prev == .keyword_fn and std.ascii.isUpper(text[0]);
                    if ((is_pub or is_generic) and !(top_only and levels.items.len > 1)) try addDecl(index, level.path, text, path, line);
                }
                is_pub = false;
            } else if (parens == 0 and !top_only and source[token.loc.end] == ':') switch (prev) {
                .l_brace, .comma, .semicolon, .r_brace, .doc_comment, .container_doc_comment => try addDecl(index, level.path, text, path, line),
                else => {},
            },
            else => {},
        }
        prev = token.tag;
    }
}

fn addDecl(index: *Index, container: []const u8, name: []const u8, path: []const u8, line: usize) !void {
    const plain = if (std.mem.startsWith(u8, name, "@\"")) name[2 .. name.len - 1] else name;
    const gop = try index.decls.getOrPut(index.arena, try std.mem.concat(index.arena, u8, &.{ container, ".", plain }));
    if (!gop.found_existing) gop.value_ptr.* = .{ .path = path, .line = line };
}

const roots = [_][]const u8{ "zx", "std", "ctx", "page", "layout", "route", "proxy", "socket", "request", "response", "hooks", "" };
const extensions = [_][]const u8{ "zig", "zx", "mdzx", "md", "zon", "css" };

fn addProse(index: *Index, source: []const u8) !void {
    // Code fences and the frontmatter aren't prose.
    var body = source;
    if (std.mem.startsWith(u8, source, "---\n")) {
        const end = std.mem.find(u8, source[4..], "\n---\n") orelse return error.Frontmatter;
        body = source[4 + end + 5 ..];
    }
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "<CodeBlock code=\"")) |code| {
            var commands = std.mem.splitSequence(u8, code[0 .. std.mem.findScalar(u8, code, '"') orelse code.len], "\\n");
            while (commands.next()) |command| try addCommand(index, command);
        }
        var spans = std.mem.splitScalar(u8, line, '`');
        _ = spans.next();
        while (spans.next()) |span| {
            if (spans.next() == null) break;
            try addCommand(index, span);
            const dot = std.mem.findScalar(u8, span, '.') orelse continue;
            const rest = span[dot + 1 ..];
            if (isAny(&extensions, rest) or rest.len == 0) continue;
            if (dot == 0 and !isOption(rest)) continue;
            if (isAny(&roots, span[0..dot])) try index.prose.put(index.arena, span, {});
        }
    }
}

fn addCommand(index: *Index, text: []const u8) !void {
    for ([_][]const u8{ "zx ", "zig build zx -- " }) |prefix| {
        if (std.mem.cutPrefix(u8, text, prefix)) |rest| try index.commands.put(index.arena, rest, {});
    }
}

// `.app.path`: an option path has at least two names, none of them a literal's braces.
fn isOption(rest: []const u8) bool {
    if (std.mem.findScalar(u8, rest, '.') == null or std.mem.startsWith(u8, rest, "env.")) return false;
    for (rest) |c| if (c != '.' and c != '_' and !std.ascii.isAlphanumeric(c)) return false;
    return true;
}

fn isAny(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

fn addPaths(index: *Index, source: []const u8) !void {
    var pos: usize = 0;
    while (std.mem.findPos(u8, source, pos, "zx.")) |start| {
        pos = start + 3;
        if (start > 0 and (isName(source[start - 1]) or source[start - 1] == '.')) continue;
        while (pos < source.len and (isName(source[pos]) or (source[pos] == '.' and pos + 1 < source.len and isName(source[pos + 1])))) pos += 1;
        if (pos > start + 3) try index.code.put(index.arena, source[start..pos], {});
    }
}

fn isName(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

fn addSections(index: *Index, file: []const u8, source: []const u8) !void {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "// --- ") or !std.mem.endsWith(u8, trimmed, " ---")) continue;
        const name = trimmed["// --- ".len .. trimmed.len - " ---".len];
        try index.sections.put(index.arena, try std.mem.concat(index.arena, u8, &.{ file, "/", name }), {});
    }
}
