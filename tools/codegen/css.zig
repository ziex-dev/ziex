const std = @import("std");
const astgen = @import("astgen.zig");
const core = @import("style_core");

const Syntaxes = std.array_hash_map.String([]const u8);
const Names = std.array_hash_map.String(void);
const Prose = std.StringHashMapUnmanaged([]const u8);

const Kind = enum { length, percentage, number, color, angle, time, flex };
const Kinds = std.EnumSet(Kind);

const constructors = std.enums.EnumArray(Kind, []const []const u8).init(.{
    .length = &.{ "px", "px2", "px4", "em", "em2", "rem", "rem2", "vh", "vw", "dvh", "vmin", "vmax" },
    .percentage = &.{ "percent", "percent2" },
    .number = &.{"number"},
    .color = &.{ "hex", "rgb", "rgba" },
    .angle = &.{ "deg", "turn" },
    .time = &.{ "s", "ms" },
    .flex = &.{"fr"},
});
const common_constructors = [_][]const u8{ "raw", "variable", "unit", "join", "list" };

const PropMeta = struct {
    keywords: std.array_hash_map.String([]const u8),
    kinds: Kinds,
    href: []const u8,
    prose: []const u8,
    longhands: usize,
};

const breakpoints = .{ .{ "sm", 640 }, .{ "md", 768 }, .{ "lg", 1024 }, .{ "xl", 1280 } };

// css <webref_dir>
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    var webref = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer webref.close(init.io);
    try writeFile(init.io, init.gpa, webref, "src/style/properties.zig");
    std.debug.print("Successfully generated src/style/properties.zig.\n", .{});
}

pub fn writeFile(io: std.Io, allocator: std.mem.Allocator, webref: std.Io.Dir, path: []const u8) !void {
    const source = generate(io, allocator, webref) catch |err| {
        if (err == error.InvalidGeneratedSource) {
            // We can't easily get the raw buffer from File here without changes,
            // but we can try to catch it in generate() or just look at what's happening.
        }
        return err;
    };
    defer allocator.free(source);

    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, source);
}

pub fn generate(io: std.Io, allocator: std.mem.Allocator, webref: std.Io.Dir) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const main_content = try webref.readFileAlloc(io, "ed/css.json", a, .unlimited);
    const main_parsed = try std.json.parseFromSlice(std.json.Value, a, main_content, .{});
    defer main_parsed.deinit();

    const root = main_parsed.value.object;
    const properties = root.get("properties").?.array;
    const types_json = root.get("types").?.array;
    const selectors = root.get("selectors").?.array;

    var types: Syntaxes = .empty;
    for (types_json.items) |t| {
        const syntax = t.object.get("syntax") orelse continue;
        try types.put(a, t.object.get("name").?.string, syntax.string);
    }
    var by_name: std.array_hash_map.String(std.json.ObjectMap) = .empty;
    for (properties.items) |prop| try by_name.put(a, prop.object.get("name").?.string, prop.object);

    var prose_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer prose_map.deinit(a);
    var kw_prose_map: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .empty;
    defer kw_prose_map.deinit(a);
    var dir = try webref.openDir(io, "ed/css/", .{ .iterate = true });
    defer dir.close(io);
    var dir_it = dir.iterate();
    while (try dir_it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const fc = try dir.readFileAlloc(io, entry.name, a, .unlimited);
        const p = std.json.parseFromSlice(std.json.Value, a, fc, .{}) catch continue;
        defer p.deinit();
        if (p.value.object.get("properties")) |props| {
            for (props.array.items) |prop| {
                const name = prop.object.get("name").?.string;
                if (prop.object.get("prose")) |pr| {
                    if (!prose_map.contains(name)) try prose_map.put(a, name, pr.string);
                }
                if (prop.object.get("values")) |vals| {
                    var kmap: std.StringHashMapUnmanaged([]const u8) = kw_prose_map.get(name) orelse .empty;
                    for (vals.array.items) |val| {
                        const kname = val.object.get("name").?.string;
                        if (val.object.get("prose")) |pr| {
                            if (!kmap.contains(kname)) try kmap.put(a, kname, pr.string);
                        }
                    }
                    try kw_prose_map.put(a, name, kmap);
                }
            }
        }
    }

    var prop_data: std.array_hash_map.String(PropMeta) = .empty;
    for (by_name.keys(), by_name.values()) |name, prop| {
        var meta: PropMeta = .{
            .keywords = .empty,
            .kinds = .empty,
            .href = if (prop.get("href")) |h| h.string else "",
            .prose = prose_map.get(name) orelse "",
            .longhands = countLonghands(name, &by_name),
        };
        for ([_][]const u8{ "inherit", "initial", "revert", "revert-layer", "unset" }) |keyword| {
            try meta.keywords.put(a, keyword, "");
        }
        var resolver: Resolver = .{ .arena = a, .types = &types, .props = &by_name, .prose = kw_prose_map.get(name), .meta = &meta };
        if (prop.get("syntax")) |syntax| try resolver.resolve(syntax.string) else meta.kinds = .full;
        try prop_data.put(a, name, meta);
    }
    // A shorthand resets what it covers, so it's written before those.
    const BroadestFirst = struct {
        metas: []const PropMeta,
        pub fn lessThan(ctx: @This(), i: usize, j: usize) bool {
            return ctx.metas[i].longhands > ctx.metas[j].longhands;
        }
    };
    prop_data.sort(BroadestFirst{ .metas = prop_data.values() });

    var file = astgen.File.init(allocator);
    defer file.deinit();
    const fa = file.arena.allocator();

    try file.addRaw("//! Generated by tools/codegen/css.zig from webref - do not edit.\n//! Run `zig build gen -- css` to regenerate.");
    try file.addImport("std", "std");
    try file.addImport("core", "core.zig");

    for (prop_data.keys(), prop_data.values()) |name, meta| {
        const type_name = try cleanName(a, name, .pascal);
        const value = try file.addStruct(type_name);
        try value.setDoc(fa, try docText(fa, name, meta.prose, meta.href));
        try value.addField(fa, "", "value", "core.Value", null);

        var methods: Names = .empty;
        for (common_constructors) |method| try methods.put(a, method, {});
        var kinds = meta.kinds.iterator();
        while (kinds.next()) |kind| for (constructors.get(kind)) |method| try methods.put(a, method, {});
        const has_calc = meta.kinds.contains(.length) or meta.kinds.contains(.percentage);
        if (has_calc) try methods.put(a, "calc", {});

        try methods.put(a, "format", {});
        try methods.put(a, "value", {});
        for (meta.keywords.keys(), meta.keywords.values()) |keyword, prose| {
            const clean = try cleanName(a, keyword, .snake);
            const decl = if (methods.contains(clean)) try a.print("{s}_", .{clean}) else clean;
            const doc = if (prose.len > 0) try docText(fa, null, prose, null) else "";
            try value.addConst(fa, doc, decl, type_name, try a.print(".{{ .value = .{{ .raw = \"{s}\" }} }}", .{keyword}));
        }
        for (methods.keys()[0 .. methods.count() - 2]) |method| {
            try value.addConst(fa, "", method, "", try a.print("core.Constructors({s}).{s}", .{ type_name, method }));
        }
        const signature = try a.print("(self: {s}, w: *std.Io.Writer) std.Io.Writer.Error!void", .{type_name});
        _ = try value.addMethod(fa, "", "format", signature, "return self.value.format(w);");
    }

    const style_struct = try file.addStruct("Style");
    try style_struct.addField(fa, "Custom properties, named without their leading dashes.", "vars", "[]const core.Variable", "&.{}");
    var fields: Names = .empty;
    for (prop_data.keys()) |name| {
        const field = try cleanName(a, name, .snake);
        try expectRoundTrip(field, name);
        try fields.put(a, field, {});
        try style_struct.addField(fa, "", field, try a.print("?{s}", .{try cleanName(a, name, .pascal)}), "null");
    }
    try style_struct.addField(fa, "Declarations written as they are.", "extra", "?[]const u8", "null");

    var table: std.Io.Writer.Allocating = .init(a);
    try table.writer.writeAll(".{\n");
    // `::before` before `:before`, its legacy spelling.
    for ([_][]const u8{ "::", ":" }) |colons| {
        for (selectors.items) |sel| {
            const name = sel.object.get("name").?.string;
            if (std.mem.findScalar(u8, name, '(') != null) continue;
            if (std.mem.startsWith(u8, name, "::") != (colons.len == 2)) continue;
            var field = try cleanName(a, name, .snake);
            if (field.len == 0) continue;
            if (colons.len == 1 and fields.contains(field) and std.mem.find(u8, table.written(), try a.print("\"&::{s}\"", .{name[1..]})) != null) continue;
            if (fields.contains(field)) field = try a.print("{s}_", .{field});
            try fields.put(a, field, {});
            try style_struct.addField(fa, "", field, "?*const Style", "null");
            try table.writer.print("    .{s} = \"&{s}\",\n", .{ field, name });
        }
    }
    try style_struct.addField(fa, "Other nested rules: `.{ \"> svg\", .{ … } }` or `.{ \"@media print\", .{ … } }`.", "nest", "[]const Nested", "&.{}");
    inline for (breakpoints) |breakpoint| {
        try style_struct.addField(fa, std.fmt.comptimePrint("At least {d}px wide.", .{breakpoint[1]}), breakpoint[0], "?*const Style", "null");
        try table.writer.print("    .{s} = \"@media (min-width: {d}px)\",\n", breakpoint);
    }
    try table.writer.writeByte('}');

    _ = try style_struct.addMethod(fa, "", "format", "(self: *const Style, w: *std.Io.Writer) std.Io.Writer.Error!void", "return core.formatStyle(self, selectors, w);");

    var prop_union: std.Io.Writer.Allocating = .init(a);
    try prop_union.writer.writeAll("union(enum) {\n");
    for (prop_data.keys()) |name| {
        try prop_union.writer.print("    {s}: {s},\n", .{ try cleanName(a, name, .snake), try cleanName(a, name, .pascal) });
    }
    try prop_union.writer.writeAll(
        \\
        \\    pub fn format(self: Prop, w: *std.Io.Writer) std.Io.Writer.Error!void {
        \\        return core.formatProp(&self, w);
        \\    }
        \\}
    );
    _ = try file.addConst("Prop", "", prop_union.written());
    _ = try file.addConst("Nested", "", "struct { []const u8, Style }");
    _ = try file.addConst("selectors", "", table.written());

    return try file.finish();
}

fn countLonghands(name: []const u8, props: *const std.array_hash_map.String(std.json.ObjectMap)) usize {
    if (std.mem.eql(u8, name, "all")) return std.math.maxInt(usize);
    const prop = props.get(name) orelse return 1;
    const longhands = prop.get("longhands") orelse return 1;
    var count: usize = 0;
    for (longhands.array.items) |longhand| count += countLonghands(longhand.string, props);
    return count;
}

fn expectRoundTrip(name: []const u8, css_name: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try core.formatName(name, &w);
    if (std.ascii.eqlIgnoreCase(w.buffered(), css_name)) return;
    std.log.err("{s} would be written as {s}, not {s}", .{ name, w.buffered(), css_name });
    return error.NameMismatch;
}

fn cleanName(allocator: std.mem.Allocator, name: []const u8, case: enum { pascal, camel, snake }) ![]const u8 {
    if (name.len == 0) return "";
    var start: usize = 0;
    while (start < name.len and (name[start] == '-' or name[start] == ':')) : (start += 1) {}
    if (start >= name.len) return "";

    if (!std.ascii.isAlphabetic(name[start]) and !std.ascii.isDigit(name[start])) {
        return "";
    }

    var list: std.ArrayList(u8) = .empty;
    var next_upper = (case == .pascal);

    for (name[start..]) |c| {
        if (c == '-' or c == ':') {
            if (case == .snake) {
                try list.append(allocator, '_');
            } else {
                next_upper = true;
            }
        } else {
            if (next_upper) {
                try list.append(allocator, std.ascii.toUpper(c));
                next_upper = false;
            } else {
                try list.append(allocator, if (case == .snake) std.ascii.toLower(c) else c);
            }
        }
    }
    const result = try list.toOwnedSlice(allocator);
    if (std.ascii.isDigit(result[0])) {
        return try std.mem.concat(allocator, u8, &.{ "_", result });
    }
    if (isZigKeyword(result)) {
        return try std.mem.concat(allocator, u8, &.{ result, "_" });
    }
    return result;
}

// Collects the keywords and kinds of value a grammar allows, following the types and
// properties it refers to.
const Resolver = struct {
    arena: std.mem.Allocator,
    types: *const Syntaxes,
    props: *const std.array_hash_map.String(std.json.ObjectMap),
    prose: ?Prose,
    meta: *PropMeta,
    seen: Names = .empty,

    fn resolve(self: *Resolver, syntax: []const u8) std.mem.Allocator.Error!void {
        var i: usize = 0;
        while (i < syntax.len) {
            const rest = syntax[i..];
            const len = switch (rest[0]) {
                '<' => (std.mem.findScalar(u8, rest, '>') orelse (rest.len - 1)) + 1,
                '{' => (std.mem.findScalar(u8, rest, '}') orelse (rest.len - 1)) + 1,
                'a'...'z', 'A'...'Z', '0'...'9', '-' => std.mem.findNone(u8, rest, word_chars) orelse rest.len,
                else => 1,
            };
            i += len;
            if (rest[0] == '<') {
                const name = rest[1 .. len - 1];
                try self.reference(name[0 .. std.mem.findScalar(u8, name, ' ') orelse name.len]);
            } else if (len == rest.len or rest[len] != '(') {
                if (isKeyword(rest[0..len])) try self.keyword(rest[0..len]);
            }
        }
    }

    fn reference(self: *Resolver, name: []const u8) !void {
        if ((try self.seen.getOrPut(self.arena, name)).found_existing) return;
        if (name.len > 2 and name[0] == '\'') {
            const prop = self.props.get(std.mem.trim(u8, name, "'")) orelse return;
            if (prop.get("syntax")) |syntax| try self.resolve(syntax.string);
            return;
        }
        for (kindsOf(name)) |kind| self.meta.kinds.insert(kind);
        if (self.types.get(name)) |syntax| try self.resolve(syntax);
        // Webref's `<paint>` leaves out the colors that SVG allows.
        if (std.mem.eql(u8, name, "paint")) try self.reference("color");
    }

    fn keyword(self: *Resolver, word: []const u8) !void {
        const entry = try self.meta.keywords.getOrPut(self.arena, word);
        if (entry.found_existing) return;
        const prose = if (self.prose) |prose| prose.get(word) else null;
        entry.value_ptr.* = try self.arena.dupe(u8, prose orelse "");
    }
};

fn kindsOf(type_name: []const u8) []const Kind {
    const map: std.StaticStringMap([]const Kind) = .initComptime(.{
        .{ "length", &.{.length} },
        .{ "percentage", &.{.percentage} },
        .{ "length-percentage", &.{ .length, .percentage } },
        .{ "number", &.{.number} },
        .{ "integer", &.{.number} },
        .{ "number-percentage", &.{ .number, .percentage } },
        .{ "color", &.{.color} },
        .{ "angle", &.{.angle} },
        .{ "angle-percentage", &.{ .angle, .percentage } },
        .{ "time", &.{.time} },
        .{ "time-percentage", &.{ .time, .percentage } },
        .{ "flex", &.{.flex} },
    });
    return map.get(type_name) orelse &.{};
}

const word_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-";

fn isKeyword(word: []const u8) bool {
    if (word.len == 1) return std.ascii.isAlphanumeric(word[0]);
    const start = if (word[0] == '-') word[1..] else word;
    return start.len > 1 and std.ascii.isAlphabetic(start[0]);
}

fn docText(allocator: std.mem.Allocator, title: ?[]const u8, prose: []const u8, href: ?[]const u8) ![]const u8 {
    var list: std.Io.Writer.Allocating = .init(allocator);
    defer list.deinit();
    const w = &list.writer;
    var first = true;
    if (title) |t| {
        try w.print("{s}", .{t});
        first = false;
    }
    if (prose.len > 0) {
        if (!first) try w.writeAll("\n\n");
        try w.writeAll(prose);
        first = false;
    }
    if (href) |h| {
        if (!first) try w.writeAll("\n\n");
        try w.print("- **W3C**: {s}", .{h});
    }
    return try allocator.dupe(u8, list.written());
}

fn isZigKeyword(name: []const u8) bool {
    const keywords = [_][]const u8{
        "addrspace", "align",       "and",   "asm",    "async",       "await",          "break",     "catch",    "comptime",
        "const",     "continue",    "defer", "else",   "enum",        "errdefer",       "error",     "export",   "extern",
        "fn",        "for",         "if",    "inline", "noalias",     "noinline",       "nosuspend", "opaque",   "or",
        "orelse",    "packed",      "pub",   "resume", "return",      "linksection",    "struct",    "suspend",  "switch",
        "test",      "threadlocal", "try",   "union",  "unreachable", "usingnamespace", "var",       "volatile", "while",
    };
    for (keywords) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    return false;
}
