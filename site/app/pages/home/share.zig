//! Playground share links for home page code examples, computed while
//! rendering; the playground uses `encodePairs`/`decode` for its own links.
//! A link is `/playground#data=<base64url(zlib(json files map))>`.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Entry = struct {
    code: []const u8,
    filename: []const u8,
    // A file the others import, kept as it is.
    companion: bool = false,
};

pub const Files = std.array_hash_map.String([]const u8);

const zx_import = "const zx = @import(\"zx\");";
const std_import = "const std = @import(\"std\");";

const minimal_layout =
    \\pub fn Layout(layout: zx.Layout, children: zx.Component) zx.Component {
    \\    return (
    \\        <html @allocator={layout.arena} lang="en-US">
    \\            <head>
    \\                <meta charset="UTF-8" />
    \\                <title>Playground</title>
    \\            </head>
    \\            <body>
    \\                {children}
    \\            </body>
    \\        </html>
    \\    );
    \\}
    \\
    \\const zx = @import("zx");
    \\
;

/// The share link for `entries`, or null when none can open in the playground.
pub fn url(gpa: Allocator, entries: []const Entry) !?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var open: std.ArrayList(Entry) = .empty;
    var has_primary = false;
    for (entries) |e| {
        if (!e.companion and !isPlaygroundOpenable(e.filename, e.code)) continue;
        try open.append(a, e);
        has_primary = has_primary or !e.companion;
    }
    if (!has_primary) return null;

    const files = try filesFromEntries(a, open.items);
    return try gpa.print("/playground#data={s}", .{try encode(a, files)});
}

// --- Encoding ---

fn encode(a: Allocator, files: Files) ![]const u8 {
    return encodePairs(a, files.keys(), files.values());
}

/// The `#data=` payload for a files map (also used by the playground's Share button).
pub fn encodePairs(a: Allocator, names: []const []const u8, contents: []const []const u8) ![]const u8 {
    var json: std.Io.Writer.Allocating = .init(a);
    var jw: std.json.Stringify = .{ .writer = &json.writer };
    try jw.beginObject();
    for (names, contents) |k, v| {
        try jw.objectField(k);
        try jw.write(v);
    }
    try jw.endObject();

    // CompressionStream("deflate") is zlib-wrapped deflate.
    var z: std.Io.Writer.Allocating = try .initCapacity(a, 4096);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var c = try std.compress.flate.Compress.init(&z.writer, window, .zlib, .default);
    try c.writer.writeAll(json.written());
    try c.finish();

    const b64 = std.base64.url_safe_no_pad.Encoder;
    const out = try a.alloc(u8, b64.calcSize(z.written().len));
    return b64.encode(out, z.written());
}

/// Inverse of `encodePairs`: the files map in a `#data=` payload, in order.
pub fn decode(a: Allocator, data: []const u8) !Files {
    const trimmed = std.mem.trimEnd(u8, data, "=");
    const b64 = std.base64.url_safe_no_pad.Decoder;
    const z = try a.alloc(u8, try b64.calcSizeForSlice(trimmed));
    try b64.decode(z, trimmed);

    var in: std.Io.Reader = .fixed(z);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var d: std.compress.flate.Decompress = .init(&in, .zlib, window);
    const json = try d.reader.allocRemaining(a, .limited(16 << 20));

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (parsed != .object) return error.InvalidData;
    var files: Files = .empty;
    var it = parsed.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string) continue;
        try files.put(a, e.key_ptr.*, e.value_ptr.string);
    }
    return files;
}

// --- Text matching (stand-ins for the original regexes) ---

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `\b<needle>\b` (boundaries only where `needle` starts/ends with a word char).
fn hasWord(hay: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, hay, i, needle)) |at| : (i = at + 1) {
        const before_ok = !isWord(needle[0]) or at == 0 or !isWord(hay[at - 1]);
        const end = at + needle.len;
        const after_ok = !isWord(needle[needle.len - 1]) or end == hay.len or !isWord(hay[end]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn skipWs(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
    return j;
}

/// Each `\bpub\s+fn\s+NAME\s*(` in `code`, calling `f(name, index_after_paren)`.
fn pubFns(code: []const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), []const u8, usize) bool) void {
    var i: usize = 0;
    while (std.mem.findPos(u8, code, i, "pub")) |at| : (i = at + 3) {
        if (at > 0 and isWord(code[at - 1])) continue;
        var j = at + 3;
        if (j >= code.len or !std.ascii.isWhitespace(code[j])) continue;
        j = skipWs(code, j);
        if (!std.mem.startsWith(u8, code[j..], "fn")) continue;
        j += 2;
        if (j >= code.len or !std.ascii.isWhitespace(code[j])) continue;
        j = skipWs(code, j);
        const start = j;
        while (j < code.len and isWord(code[j])) j += 1;
        if (j == start) continue;
        const name = code[start..j];
        j = skipWs(code, j);
        if (j >= code.len or code[j] != '(') continue;
        if (f(ctx, name, j + 1)) return;
    }
}

fn hasPubFn(code: []const u8, name: []const u8) bool {
    var found = false;
    const Ctx = struct { name: []const u8, found: *bool };
    pubFns(code, Ctx{ .name = name, .found = &found }, struct {
        fn f(c: Ctx, n: []const u8, _: usize) bool {
            if (std.mem.eql(u8, n, c.name)) c.found.* = true;
            return c.found.*;
        }
    }.f);
    return found;
}

fn hasPageExport(code: []const u8) bool {
    return hasPubFn(code, "Page");
}

fn hasLayoutExport(code: []const u8) bool {
    return hasPubFn(code, "Layout");
}

fn basename(path: []const u8) []const u8 {
    const i = std.mem.findLastAny(u8, path, "/\\") orelse return path;
    return if (i + 1 < path.len) path[i + 1 ..] else path;
}

fn dirname(path: []const u8) []const u8 {
    const i = std.mem.findScalarLast(u8, path, '/') orelse return "";
    return path[0..i];
}

fn lowerEql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn lowerEndsWith(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

fn looksLikeRoute(code: []const u8, filename: []const u8) bool {
    if (lowerEql(basename(filename), "route.zig")) return true;
    if (hasWord(code, "zx.Route")) return true;
    const handler = for ([_][]const u8{ "GET", "POST", "PUT", "DELETE", "PATCH", "Socket", "SocketOpen" }) |m| {
        if (hasPubFn(code, m)) break true;
    } else false;
    return handler and std.mem.find(u8, code, "Route") != null;
}

fn needsAppMode(code: []const u8, filename: []const u8) bool {
    const name = basename(filename);
    if (looksLikeRoute(code, filename)) return true;
    if (lowerEql(name, "layout.zx") or lowerEql(name, "page.zx") or lowerEndsWith(name, ".mdzx")) return true;
    if (hasPageExport(code) or hasLayoutExport(code)) return true;
    if (hasWord(code, "@client")) return true;
    if (hasWord(code, "zx.client.")) return true;
    if (hasWord(code, "zx.server.Action")) return true;
    if (hasWord(code, "zx.Page") or hasWord(code, "zx.Layout")) return true;
    if (std.mem.findScalar(u8, filename, '[')) |open| {
        if (std.mem.findScalarPos(u8, filename, open + 2, ']') != null) return true;
    }
    return false;
}

pub fn isPlaygroundOpenable(filename: []const u8, code: []const u8) bool {
    const trimmed = std.mem.trim(u8, code, &std.ascii.whitespace);
    if (trimmed.len == 0) return false;
    const name = basename(filename);
    if (lowerEql(name, "build.zig")) return false;
    for ([_][]const u8{ ".json", ".sh", ".md", ".css", ".html" }) |ext| {
        if (lowerEndsWith(name, ext)) return false;
    }
    if (lowerEndsWith(name, ".mdzx")) return true;
    if (lowerEndsWith(name, ".zx") or lowerEndsWith(name, ".zig")) return showsSomething(trimmed, filename);
    if (needsAppMode(trimmed, filename)) return true;
    // `<[A-Za-z/!]`
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, trimmed, i, '<')) |at| : (i = at + 1) {
        if (at + 1 < trimmed.len and (std.ascii.isAlphabetic(trimmed[at + 1]) or trimmed[at + 1] == '/' or trimmed[at + 1] == '!')) return true;
    }
    return false;
}

// Not only options, styles or helpers.
fn showsSomething(code: []const u8, filename: []const u8) bool {
    return hasPageExport(code) or hasLayoutExport(code) or looksLikeRoute(code, filename) or findPrimaryComponentName(code) != null;
}

// --- Snippet processing ---

fn hasImportLine(code: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, " \t\r");
        // ^const\s+NAME\s*=\s*@import("NAME");$
        if (!std.mem.startsWith(u8, l, "const")) continue;
        var j: usize = 5;
        if (j >= l.len or !std.ascii.isWhitespace(l[j])) continue;
        j = skipWs(l, j);
        if (!std.mem.startsWith(u8, l[j..], name)) continue;
        j = skipWs(l, j + name.len);
        if (j >= l.len or l[j] != '=') continue;
        j = skipWs(l, j + 1);
        var want: [32]u8 = undefined;
        const tail = std.mem.print(&want, "@import(\"{s}\");", .{name}) catch continue;
        if (std.mem.eql(u8, l[j..], tail)) return true;
    }
    return false;
}

fn usesStd(code: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, code, i, "std.")) |at| : (i = at + 1) {
        if (at + 4 < code.len and isWord(code[at + 4])) return true;
    }
    return false;
}

fn appendImport(a: Allocator, code: []const u8, line: []const u8) ![]const u8 {
    const normalized = std.mem.trimEnd(u8, code, &std.ascii.whitespace);
    return a.print("{s}\n\n{s}", .{ normalized, line });
}

fn processSnippetCode(a: Allocator, code: []const u8) ![]const u8 {
    var out = code;
    if (usesStd(out) and !hasImportLine(out, "std")) out = try appendImport(a, out, std_import);
    if (!hasImportLine(out, "zx")) out = try appendImport(a, out, zx_import);
    return out;
}

fn findPrimaryComponentName(code: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    pubFns(code, &found, struct {
        fn f(out: *?[]const u8, name: []const u8, _: usize) bool {
            const skip = [_][]const u8{ "Page", "Layout", "Proxy", "Route", "GET", "POST", "PUT", "DELETE", "PATCH", "Socket", "SocketOpen" };
            if (!std.ascii.isUpper(name[0])) return false;
            for (skip) |s| if (std.mem.eql(u8, name, s)) return false;
            out.* = name;
            return true;
        }
    }.f);
    return found;
}

fn componentTakesAllocator(code: []const u8, name: []const u8) bool {
    const Ctx = struct { code: []const u8, name: []const u8, yes: *bool };
    var yes = false;
    pubFns(code, Ctx{ .code = code, .name = name, .yes = &yes }, struct {
        fn f(c: Ctx, n: []const u8, after: usize) bool {
            if (!std.mem.eql(u8, n, c.name)) return false;
            var j = skipWs(c.code, after);
            if (!std.mem.startsWith(u8, c.code[j..], "allocator")) return false;
            j = skipWs(c.code, j + "allocator".len);
            c.yes.* = j < c.code.len and c.code[j] == ':';
            return true;
        }
    }.f);
    return yes;
}

fn takesPage(code: []const u8, name: []const u8) bool {
    const params = fnParams(code, name) orelse return false;
    const colon = std.mem.findScalar(u8, params, ':') orelse return false;
    return std.mem.eql(u8, std.mem.trim(u8, params[colon + 1 ..], ", \t\r\n"), "zx.Page");
}

fn wrapComponentAsPage(a: Allocator, code: []const u8) ![]const u8 {
    if (hasPageExport(code)) return code;
    const name = findPrimaryComponentName(code) orelse return code;
    if (takesPage(code, name)) return a.print(
        \\pub fn Page(page: zx.Page) !zx.Component {{
        \\    return {s}(page);
        \\}}
        \\
        \\{s}
    , .{ name, code });
    const wants_client = hasWord(code, "@client") or hasWord(code, "zx.client.");
    return a.print(
        \\pub fn Page(page: zx.Page) !zx.Component {{
        \\    return (
        \\        <main @allocator={{page.arena}}>
        \\            <{s}{s}{s} />
        \\        </main>
        \\    );
        \\}}
        \\
        \\{s}
    , .{
        name,
        if (componentTakesAllocator(code, name)) " @allocator={page.arena}" else "",
        if (wants_client) " @client" else "",
        code,
    });
}

// --- Preview: a component with props ---

const chat_room = @embedFile("../../playground/template/websocket/ChatRoom.zx");

const preview_page =
    \\pub fn Page(page: zx.Page) zx.Component {
    \\    return (
    \\        <main @allocator={page.arena}>
    \\            <Preview />
    \\        </main>
    \\    );
    \\}
    \\
    \\const Preview = @import("Preview.zx");
    \\const zx = @import("zx");
    \\
;

const Field = struct { name: []const u8, type: []const u8, default: ?[]const u8 };

/// `Preview.zx`, a file struct whose fields are the primary component's props (each
/// with a value) and whose `render` shows the component with them, plus `Playground.zx`
/// with the declarations those fields name made `pub`. Null when the component takes no props.
fn preview(a: Allocator, code: []const u8) !?struct { file: []const u8, playground: []const u8 } {
    const name = findPrimaryComponentName(code) orelse return null;
    const params = fnParams(code, name) orelse return null;
    var props_type: ?[]const u8 = null;
    var takes_allocator = false;
    for (try splitTop(a, params)) |raw| {
        const colon = std.mem.findScalar(u8, raw, ':') orelse continue;
        const t = std.mem.trim(u8, raw[colon + 1 ..], &std.ascii.whitespace);
        if (std.mem.eql(u8, t, "zx.Allocator") or std.mem.eql(u8, t, "std.mem.Allocator")) {
            takes_allocator = true;
            continue;
        }
        if (std.mem.eql(u8, t, "std.Io") or std.mem.eql(u8, t, "*zx.Hooks") or std.mem.eql(u8, t, "zx.Component")) continue;
        props_type = t;
    }
    const pt = props_type orelse return null;
    const body = structBody(code, pt) orelse return null;
    const fields = try parseFields(a, body);
    if (fields.len == 0) return null;

    // Declarations of the snippet that the fields refer to, made `pub` and reached through `playground`.
    var playground = code;
    const decls = try topDecls(a, code);

    var w: std.Io.Writer.Allocating = .init(a);
    const out = &w.writer;
    try out.print("// `{s}` from Playground.zx, shown with these props. Edit them to try other values.\n\n", .{name});
    for (fields) |f| {
        const ty = try qualify(a, f.type, decls, &playground);
        const value = if (f.default) |d| try qualify(a, d, decls, &playground) else try sample(a, f, ty);
        try out.print("{s}: {s} = {s},\n", .{ f.name, ty, value });
    }
    try out.print("\npub fn render(self: @This(){s}) zx.Component {{\n    return (\n        <playground.{s}{s}", .{
        if (takes_allocator) ", allocator: zx.Allocator" else "",
        name,
        if (takes_allocator) " @{allocator}" else "",
    });
    for (fields) |f| try out.print(" {s}={{self.{s}}}", .{ f.name, f.name });
    try out.writeAll(" />\n    );\n}\n\nconst playground = @import(\"Playground.zx\");\n");
    if (usesStd(w.written())) try out.writeAll(std_import ++ "\n");
    try out.writeAll(zx_import ++ "\n");
    return .{ .file = w.written(), .playground = playground };
}

/// The text between the parens of `pub fn name(`.
fn fnParams(code: []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    const Ctx = struct { code: []const u8, name: []const u8, out: *?[]const u8 };
    pubFns(code, Ctx{ .code = code, .name = name, .out = &found }, struct {
        fn f(c: Ctx, n: []const u8, after: usize) bool {
            if (!std.mem.eql(u8, n, c.name)) return false;
            const close = matching(c.code, after - 1) orelse return true;
            c.out.* = c.code[after..close];
            return true;
        }
    }.f);
    return found;
}

/// Index of the bracket closing the one at `open`, skipping strings and nested brackets.
fn matching(s: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '(', '{', '[' => depth += 1,
        ')', '}', ']' => {
            if (depth <= 1) return if (depth == 1) i else null;
            depth -= 1;
        },
        '"' => {
            i += 1;
            while (i < s.len and s[i] != '"') : (i += 1) {
                if (s[i] == '\\') i += 1;
            }
        },
        else => {},
    };
    return null;
}

/// `s` split at commas outside brackets and strings, trimmed, empty parts dropped.
fn splitTop(a: Allocator, s: []const u8) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= s.len) : (i += 1) {
        if (i < s.len) switch (s[i]) {
            '(', '{', '[' => {
                i = matching(s, i) orelse s.len;
                continue;
            },
            '"' => {
                i += 1;
                while (i < s.len and s[i] != '"') : (i += 1) {
                    if (s[i] == '\\') i += 1;
                }
                continue;
            },
            ',' => {},
            else => continue,
        };
        const part = std.mem.trim(u8, s[start..@min(i, s.len)], &std.ascii.whitespace);
        if (part.len > 0) try parts.append(a, part);
        start = i + 1;
    }
    return parts.items;
}

/// The field list of `struct { ... }`, inline or declared as `const name = struct { ... };`.
fn structBody(code: []const u8, ty: []const u8) ?[]const u8 {
    const src, const at = if (std.mem.startsWith(u8, ty, "struct"))
        .{ ty, 0 }
    else blk: {
        if (!isIdent(ty)) return null;
        var i: usize = 0;
        while (std.mem.findPos(u8, code, i, ty)) |pos| : (i = pos + 1) {
            const line_start = if (std.mem.findScalarLast(u8, code[0..pos], '\n')) |n| n + 1 else 0;
            const head = std.mem.trim(u8, code[line_start..pos], " \t");
            if (!std.mem.eql(u8, head, "const") and !std.mem.eql(u8, head, "pub const")) continue;
            var j = skipWs(code, pos + ty.len);
            if (j >= code.len or code[j] != '=') continue;
            j = skipWs(code, j + 1);
            if (!std.mem.startsWith(u8, code[j..], "struct")) return null;
            break :blk .{ code, j };
        }
        return null;
    };
    const open = std.mem.findScalarPos(u8, src, at, '{') orelse return null;
    const close = matching(src, open) orelse return null;
    return src[open + 1 .. close];
}

fn isIdent(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!isWord(c)) return false;
    return true;
}

fn parseFields(a: Allocator, body: []const u8) ![]const Field {
    // Line comments would hide commas; drop them first.
    var clean: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const cut = if (std.mem.find(u8, line, "//")) |c| line[0..c] else line;
        try clean.appendSlice(a, cut);
        try clean.append(a, '\n');
    }
    var fields: std.ArrayList(Field) = .empty;
    for (try splitTop(a, clean.items)) |part| {
        // Declarations inside the struct end the field list.
        if (std.mem.startsWith(u8, part, "pub ") or std.mem.startsWith(u8, part, "const ") or std.mem.startsWith(u8, part, "fn ")) break;
        const colon = std.mem.findScalar(u8, part, ':') orelse continue;
        const name = std.mem.trim(u8, part[0..colon], &std.ascii.whitespace);
        if (!isIdent(name)) continue;
        const rest = part[colon + 1 ..];
        const eq = topEquals(rest);
        try fields.append(a, .{
            .name = name,
            .type = std.mem.trim(u8, if (eq) |e| rest[0..e] else rest, &std.ascii.whitespace),
            .default = if (eq) |e| std.mem.trim(u8, rest[e + 1 ..], &std.ascii.whitespace) else null,
        });
    }
    return fields.items;
}

/// The `=` that starts a default value: outside brackets, not part of `==`.
fn topEquals(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '(', '{', '[' => i = matching(s, i) orelse return null,
        '=' => if (i + 1 >= s.len or s[i + 1] != '=') return i else {
            i += 1;
        },
        else => {},
    };
    return null;
}

/// Names of the snippet's top-level `const`s.
fn topDecls(a: Allocator, code: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        const rest = if (std.mem.startsWith(u8, line, "pub const ")) line[10..] else if (std.mem.startsWith(u8, line, "const ")) line[6..] else continue;
        var j: usize = 0;
        while (j < rest.len and isWord(rest[j])) j += 1;
        if (j > 0 and !std.mem.eql(u8, rest[0..j], "zx") and !std.mem.eql(u8, rest[0..j], "std")) try names.append(a, rest[0..j]);
    }
    return names.items;
}

/// `text` with each snippet declaration it names written as `playground.Name`, made `pub` in `playground`.
fn qualify(a: Allocator, text: []const u8, decls: []const []const u8, playground: *[]const u8) ![]const u8 {
    var out = text;
    for (decls) |d| {
        if (!hasWord(out, d)) continue;
        var w: std.Io.Writer.Allocating = .init(a);
        var i: usize = 0;
        while (i < out.len) {
            if (std.mem.startsWith(u8, out[i..], d) and (i == 0 or (!isWord(out[i - 1]) and out[i - 1] != '.')) and
                (i + d.len == out.len or !isWord(out[i + d.len])))
            {
                try w.writer.print("playground.{s}", .{d});
                i += d.len;
            } else {
                try w.writer.writeByte(out[i]);
                i += 1;
            }
        }
        out = w.written();
        const plain = try a.print("\nconst {s} ", .{d});
        const made = try a.print("\npub const {s} ", .{d});
        const padded = try a.print("\n{s}", .{playground.*});
        if (std.mem.find(u8, padded, plain) != null) playground.* = (try std.mem.replaceOwned(u8, a, padded, plain, made))[1..];
    }
    return out;
}

/// A value for a field without a default, from its type.
fn sample(a: Allocator, f: Field, ty: []const u8) ![]const u8 {
    const t = f.type;
    if (std.mem.eql(u8, t, "[]const u8")) return a.print("\"{s}\"", .{f.name});
    if (std.mem.eql(u8, t, "[]const []const u8")) return "&.{ \"one\", \"two\", \"three\" }";
    if (std.mem.eql(u8, t, "bool")) return "false";
    if (t.len > 0 and t[0] == '?') return "null";
    if (std.mem.startsWith(u8, t, "[]")) return "&.{}";
    if (std.mem.eql(u8, t, "zx.Component")) return ".none";
    if (std.mem.eql(u8, t, "zx.Component.Slot")) return ".{}";
    if (std.mem.eql(u8, t, "usize") or std.mem.eql(u8, t, "isize") or std.mem.eql(u8, t, "f32") or std.mem.eql(u8, t, "f64")) return "0";
    if (t.len > 1 and (t[0] == 'u' or t[0] == 'i') and std.ascii.isDigit(t[1])) return "0";
    return a.print("std.mem.zeroes({s})", .{ty});
}

// --- App paths ---

fn stripAppPrefix(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "app/")) path[4..] else path;
}

fn normalizePath(a: Allocator, raw: []const u8) ![]const u8 {
    const p = try std.mem.replaceOwned(u8, a, raw, "\\", "/");
    return std.mem.trimStart(u8, p, "/");
}

fn firstRouteParam(code: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.findPos(u8, code, i, "params.get(")) |at| : (i = at + 1) {
        var j = skipWs(code, at + "params.get(".len);
        if (j >= code.len or (code[j] != '"' and code[j] != '\'')) continue;
        j += 1;
        const start = j;
        while (j < code.len and isWord(code[j])) j += 1;
        if (j == start or j >= code.len or (code[j] != '"' and code[j] != '\'')) continue;
        const end = j;
        j = skipWs(code, j + 1);
        if (j < code.len and code[j] == ')') return code[start..end];
    }
    return null;
}

fn normalizeRouteAppPath(a: Allocator, raw: []const u8) ![]const u8 {
    var path = stripAppPrefix(try normalizePath(a, raw));
    // Playground serves API/WebSocket handlers from app/routes/...
    if (std.mem.startsWith(u8, path, "pages/")) {
        path = try a.print("routes/{s}", .{path["pages/".len..]});
    } else if (!std.mem.startsWith(u8, path, "routes/")) {
        path = if (std.mem.findScalar(u8, path, '/') == null or std.mem.eql(u8, path, "route.zig"))
            "routes/api/route.zig"
        else
            try a.print("routes/{s}", .{path});
    }
    if (!std.mem.endsWith(u8, path, "/route.zig") and !std.mem.eql(u8, path, "routes/route.zig")) {
        const dir = dirname(path);
        path = if (dir.len > 0) try a.print("{s}/route.zig", .{dir}) else "routes/api/route.zig";
    }
    return a.print("app/{s}", .{path});
}

fn pagesPath(a: Allocator, raw: []const u8) ![]const u8 {
    const path = stripAppPrefix(try normalizePath(a, raw));
    return a.print("app/pages/{s}", .{std.mem.cutPrefix(u8, path, "pages/") orelse path});
}

fn normalizePageAppPath(a: Allocator, raw: []const u8, code: []const u8) ![]const u8 {
    var path = stripAppPrefix(try normalizePath(a, raw));
    if (std.mem.startsWith(u8, path, "pages/")) path = path["pages/".len..];
    if (std.mem.findScalar(u8, path, '/') == null) {
        if (firstRouteParam(code)) |param| return a.print("app/pages/[{s}]/page.zx", .{param});
        return "app/pages/page.zx";
    }
    // Any *.zx under a route folder becomes that folder's page.zx.
    if (lowerEndsWith(basename(path), ".zx")) return a.print("app/pages/{s}/page.zx", .{dirname(path)});
    return a.print("app/pages/{s}", .{path});
}

fn mapEntryToAppPath(a: Allocator, filename: []const u8, code: []const u8) ![]const u8 {
    const raw = try normalizePath(a, filename);
    if (lowerEndsWith(raw, ".mdzx")) return pagesPath(a, raw);
    if (lowerEql(basename(raw), "layout.zx") or hasLayoutExport(code)) {
        var path = stripAppPrefix(raw);
        if (std.mem.startsWith(u8, path, "pages/")) path = path["pages/".len..];
        if (std.mem.findScalar(u8, path, '/') == null) return "app/pages/layout.zx";
        return a.print("app/pages/{s}/layout.zx", .{dirname(path)});
    }
    if (looksLikeRoute(code, filename)) return normalizeRouteAppPath(a, raw);
    return normalizePageAppPath(a, raw, code);
}

// --- Minimal app shell ---

const Link = struct { href: []const u8, label: []const u8 };

fn urlFromAppPath(a: Allocator, path: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, path, "app/pages/layout.zx") or std.mem.eql(u8, path, "app/main.zig")) return null;
    if (std.mem.endsWith(u8, path, "/page.zx") or std.mem.endsWith(u8, path, "/page.mdzx")) {
        // "app/pages/page.zx" is the root; "app/pages/x/page.zx" is /x.
        const rest = if (std.mem.startsWith(u8, path, "app/pages/")) path["app/pages/".len..] else path;
        const route = dirname(rest);
        if (route.len == 0) return "/";
        return try a.print("/{s}", .{route});
    }
    if (std.mem.endsWith(u8, path, "route.zig")) {
        var route = path;
        for ([_][]const u8{ "app/routes/", "app/pages/" }) |p| {
            if (std.mem.startsWith(u8, route, p)) route = route[p.len..];
        }
        if (std.mem.endsWith(u8, route, "/route.zig")) route = route[0 .. route.len - "/route.zig".len] else if (std.mem.endsWith(u8, route, "route.zig")) route = route[0 .. route.len - "route.zig".len];
        if (route.len == 0) return "/api";
        return try a.print("/{s}", .{route});
    }
    return null;
}

fn exampleValueForParam(param: []const u8) []const u8 {
    if (lowerEndsWith(param, "id")) return "42";
    if (lowerEql(param, "slug") or lowerEql(param, "name")) return "hello";
    return "example";
}

fn concreteExampleHref(a: Allocator, pattern: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < pattern.len) {
        if (pattern[i] == '[') if (std.mem.findScalarPos(u8, pattern, i + 1, ']')) |close| {
            if (close > i + 1) {
                try out.appendSlice(a, exampleValueForParam(pattern[i + 1 .. close]));
                i = close + 1;
                continue;
            }
        };
        try out.append(a, pattern[i]);
        i += 1;
    }
    return out.items;
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn collectExampleLinks(a: Allocator, files: Files) ![]Link {
    const paths = try a.dupe([]const u8, files.keys());
    std.mem.sort([]const u8, paths, {}, lessStr);
    var links: std.ArrayList(Link) = .empty;
    outer: for (paths) |path| {
        // A link can't open a socket.
        if (isSocketRoute(path, files.get(path).?)) continue;
        const pattern = (try urlFromAppPath(a, path)) orelse continue;
        if (std.mem.eql(u8, pattern, "/")) continue;
        const href = try concreteExampleHref(a, pattern);
        for (links.items) |l| if (std.mem.eql(u8, l.href, href)) continue :outer;
        try links.append(a, .{ .href = href, .label = pattern });
    }
    return links.items;
}

fn isSocketRoute(path: []const u8, code: []const u8) bool {
    return std.mem.endsWith(u8, path, "route.zig") and hasWord(code, ".socket.upgrade");
}

fn collectSocketUrls(a: Allocator, files: Files) ![]const []const u8 {
    var urls: std.ArrayList([]const u8) = .empty;
    for (files.keys(), files.values()) |path, code| {
        if (!isSocketRoute(path, code)) continue;
        const pattern = (try urlFromAppPath(a, path)) orelse continue;
        try urls.append(a, try concreteExampleHref(a, pattern));
    }
    return urls.items;
}

fn escapeZigString(a: Allocator, s: []const u8) ![]const u8 {
    const step = try std.mem.replaceOwned(u8, a, s, "\\", "\\\\");
    return std.mem.replaceOwned(u8, a, step, "\"", "\\\"");
}

fn buildSampleHomePage(a: Allocator, files: Files) ![]const u8 {
    const links = try collectExampleLinks(a, files);
    const sockets = try collectSocketUrls(a, files);

    var w: std.Io.Writer.Allocating = .init(a);
    const out = &w.writer;
    try out.writeAll(
        \\pub fn Page(page: zx.Page) !zx.Component {
        \\    return (
        \\        <main @allocator={page.arena}>
        \\            <h1>Playground</h1>
        \\
    );
    if (sockets.len == 0) try out.writeAll("            <p>Minimal app shell for this snippet.</p>\n");
    if (links.len > 0) {
        try out.writeAll("\n            <div>\n                <h2>Try these paths</h2>\n                <ul>\n");
        for (links, 0..) |l, i| {
            if (i > 0) try out.writeAll("\n");
            const href = try escapeZigString(a, l.href);
            try out.print("                <li><a href=\"{s}\">{s}</a> → <code>{s}</code></li>", .{ href, try escapeZigString(a, l.label), href });
        }
        try out.writeAll("\n                </ul>\n            </div>\n");
    } else if (sockets.len == 0) {
        try out.writeAll("\n            <p>Edit files under <code>app/</code> and run to preview.</p>\n");
    }

    for (sockets) |raw| {
        const href = try escapeZigString(a, raw);
        for ([_][]const u8{ "Ada", "Linus" }) |name|
            try out.print("            <ChatRoom name=\"{s}\" url=\"{s}\" @client />\n", .{ name, href });
    }
    if (sockets.len == 0) try out.writeAll("\n");
    try out.writeAll("        </main>\n    );\n}\n\nconst zx = @import(\"zx\");\n");
    if (sockets.len > 0) try out.writeAll("pub const ChatRoom = @import(\"ChatRoom.zx\");\n");
    return w.written();
}

fn ensureMinimalAppShell(a: Allocator, files: *Files) !void {
    if (!files.contains("app/pages/layout.zx")) try files.put(a, "app/pages/layout.zx", minimal_layout);

    const links = try collectExampleLinks(a, files.*);
    const sockets = try collectSocketUrls(a, files.*);
    const needs_home = !files.contains("app/pages/page.zx") or links.len > 0 or sockets.len > 0;

    // A snippet that owns `/` moves to /demo so the generated home can link to it.
    if (needs_home) if (files.get("app/pages/page.zx")) |home| {
        if (!files.contains("app/pages/demo/page.zx")) try files.put(a, "app/pages/demo/page.zx", home);
        _ = files.orderedRemove("app/pages/page.zx");
    };
    if (files.contains("app/pages/page.zx")) return;
    try files.put(a, "app/pages/page.zx", try buildSampleHomePage(a, files.*));
    if (sockets.len > 0) try files.put(a, "app/pages/ChatRoom.zx", chat_room);
}

fn filesFromEntries(a: Allocator, entries: []const Entry) !Files {
    var files: Files = .empty;
    var cleaned: std.ArrayList(Entry) = .empty;
    for (entries) |e| {
        const code = std.mem.trim(u8, e.code, &std.ascii.whitespace);
        if (code.len == 0) continue;
        const name = std.mem.trim(u8, e.filename, &std.ascii.whitespace);
        try cleaned.append(a, .{ .code = code, .filename = if (name.len > 0) name else "Playground.zx", .companion = e.companion });
    }
    if (cleaned.items.len == 0) {
        try files.put(a, "Playground.zx", "");
        return files;
    }

    const use_app = for (cleaned.items) |e| {
        if (!e.companion and needsAppMode(e.code, e.filename)) break true;
    } else false;
    if (!use_app) {
        const code = try processSnippetCode(a, cleaned.items[0].code);
        if (try preview(a, code)) |p| {
            try files.put(a, "Playground.zx", p.playground);
            try files.put(a, "Preview.zx", p.file);
            try files.put(a, "page.zx", preview_page);
        } else {
            try files.put(a, "Playground.zx", code);
        }
        for (cleaned.items[1..]) |e| try files.put(a, basename(e.filename), try processSnippetCode(a, e.code));
        return files;
    }

    for (cleaned.items) |e| {
        if (e.companion) {
            try files.put(a, try pagesPath(a, e.filename), e.code);
            continue;
        }
        var code = if (lowerEndsWith(e.filename, ".mdzx")) e.code else try processSnippetCode(a, e.code);
        const path = try mapEntryToAppPath(a, e.filename, code);
        if (std.mem.endsWith(u8, path, "/page.zx") and !hasPageExport(code) and !looksLikeRoute(code, e.filename)) {
            code = try processSnippetCode(a, try wrapComponentAsPage(a, code));
        }
        // Keep the first entry that maps to a path.
        if (!files.contains(path)) try files.put(a, path, code);
    }
    try ensureMinimalAppShell(a, &files);
    return files;
}

// --- Filenames for home page examples ---

pub fn filenameFromSection(a: Allocator, section: []const u8, label: []const u8) ![]const u8 {
    const lower = try std.ascii.allocLowerString(a, section);
    const fallback = try a.print("{s}.zx", .{try std.mem.replaceOwned(u8, a, try std.ascii.allocLowerString(a, label), " ", "-")});
    if (section.len == 0) return fallback;
    if (std.mem.find(u8, lower, "layout") != null) return "layout.zx";
    if (std.mem.find(u8, lower, "websocket") != null) return "routes/ws/route.zig";
    if (std.mem.find(u8, lower, "api route") != null or isRouteWord(lower)) return "route.zig";
    if (std.mem.find(u8, lower, "dynamic path") != null) return "pages/[id]/page.zx";
    if (std.mem.endsWith(u8, lower, ": page") or std.mem.find(u8, lower, "routing: page") != null) return "page.zx";
    if (std.mem.find(u8, lower, "client-side") != null) return "page.zx";
    return fallback;
}

// `(^|:\s*)route\b`
fn isRouteWord(lower: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, lower, i, "route")) |at| : (i = at + 1) {
        const end = at + 5;
        if (end < lower.len and isWord(lower[end])) continue;
        var j = at;
        while (j > 0 and std.ascii.isWhitespace(lower[j - 1])) j -= 1;
        if (at == 0 or (j > 0 and lower[j - 1] == ':')) return true;
    }
    return false;
}

test "urlFromAppPath maps page paths to routes" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("/", (try urlFromAppPath(a, "app/pages/page.zx")).?);
    const about = (try urlFromAppPath(a, "app/pages/about/page.zx")).?;
    defer a.free(about);
    try std.testing.expectEqualStrings("/about", about);
    try std.testing.expect((try urlFromAppPath(a, "app/pages/layout.zx")) == null);
}

test "share url round trips through zlib + base64url" {
    const gpa = std.testing.allocator;
    const link = (try url(gpa, &.{.{ .code = "pub fn Hello(allocator: zx.Allocator) zx.Component { return (<p @{allocator}>Hi</p>); }", .filename = "hello.zx" }})).?;
    defer gpa.free(link);
    try std.testing.expect(std.mem.startsWith(u8, link, "/playground#data="));
}

test "share payload decodes back to the same files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try encodePairs(a, &.{ "Playground.zx", "style.css" }, &.{ "<p>hi</p>", "body{}" });
    const files = try decode(a, data);
    try std.testing.expectEqual(@as(usize, 2), files.count());
    try std.testing.expectEqualStrings("body{}", files.get("style.css").?);
}

fn expectFiles(entries: []const Entry, names: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const files = try filesFromEntries(arena.allocator(), entries);
    try std.testing.expectEqual(names.len, files.count());
    for (names) |name| try std.testing.expect(files.contains(name));
}

test "markdown pages keep their path and companions" {
    try expectFiles(&.{
        .{ .code = "# About", .filename = "app/pages/about/page.mdzx" },
        .{ .code = "pub fn Card() zx.Component {}", .filename = "app/pages/about/card.zx", .companion = true },
    }, &.{ "app/pages/about/page.mdzx", "app/pages/about/card.zx", "app/pages/layout.zx", "app/pages/page.zx" });
}

test "a WebSocket route opens with a page that connects to it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const files = try filesFromEntries(arena.allocator(), &.{.{
        .code = "pub fn GET(route: zx.Route) !void { try route.socket.upgrade({}); }",
        .filename = "routes/ws/route.zig",
    }});
    try std.testing.expect(files.contains("app/pages/ChatRoom.zx"));
    const home = files.get("app/pages/page.zx").?;
    try std.testing.expect(std.mem.find(u8, home, "url=\"/ws\" @client") != null);
    try std.testing.expect(std.mem.find(u8, home, "<a href") == null);
}

test "snippets with nothing to show don't open" {
    for ([_][]const u8{
        "pub const options = zx.Layout.Options{ .navigation = .segment };",
        "pub fn main(init: zx.Init) !void {}",
        "pub fn auth(req: anytype) !zx.Auth {}",
        "pub const card: zx.Style = .{};",
    }) |code| try std.testing.expect(!isPlaygroundOpenable("a.zx", code));
    try std.testing.expect(isPlaygroundOpenable("a.zx", "pub fn Card() zx.Component {}"));
}

test "preview gives a component with required props a Preview.zx" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code =
        \\const Role = enum { admin, member };
        \\const ButtonProps = struct {
        \\    label: []const u8,
        \\    role: Role = .member,
        \\    count: u32,
        \\};
        \\pub fn Button(props: ButtonProps) zx.Component {
        \\    return (<button>{props.label}</button>);
        \\}
        \\
        \\const zx = @import("zx");
    ;
    const p = (try preview(a, code)).?;
    try std.testing.expect(std.mem.find(u8, p.file, "label: []const u8 = \"label\",") != null);
    try std.testing.expect(std.mem.find(u8, p.file, "role: playground.Role = .member,") != null);
    try std.testing.expect(std.mem.find(u8, p.file, "count: u32 = 0,") != null);
    try std.testing.expect(std.mem.find(u8, p.file, "pub fn render(self: @This()) zx.Component") != null);
    try std.testing.expect(std.mem.find(u8, p.file, "<playground.Button label={self.label} role={self.role} count={self.count} />") != null);
    try std.testing.expect(std.mem.find(u8, p.playground, "pub const Role = enum") != null);
}

test "preview passes the allocator and skips framework parameters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code =
        \\pub fn Card(allocator: zx.Allocator, hooks: *zx.Hooks, props: struct { title: []const u8, open: bool = true }, children: zx.Component) zx.Component {
        \\    _ = hooks;
        \\    return (<div @{allocator}>{props.title}{children}</div>);
        \\}
        \\
        \\const zx = @import("zx");
    ;
    const p = (try preview(a, code)).?;
    try std.testing.expect(std.mem.find(u8, p.file, "pub fn render(self: @This(), allocator: zx.Allocator) zx.Component") != null);
    try std.testing.expect(std.mem.find(u8, p.file, "<playground.Card @{allocator} title={self.title} open={self.open} />") != null);
    try std.testing.expect((try preview(a, "pub fn Plain(allocator: zx.Allocator) zx.Component { return (<p @{allocator}>x</p>); }")) == null);
}
