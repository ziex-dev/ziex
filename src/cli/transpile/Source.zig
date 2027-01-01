/// A source file, what it turns into and what it reaches. Paths are relative to the
/// app's root (`output` to the output directory) and '/'-separated.
const Source = @This();

const std = @import("std");
const lang = @import("lang");

const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Dir = std.Io.Dir;

path: []const u8,
output: []const u8,
// `path` from the working directory: part of component ids, so the same on every machine.
label: []const u8,
contents: []const u8,
zig: []const u8,
map: ?[]const u8 = null,
imports: []const Import = &.{},
embeds: []const Embed = &.{},
components: []const Component = &.{},

pub const Import = struct {
    path: []const u8,
    // `Card` for a top level `const Card = @import("Card.zx");`.
    name: ?[]const u8 = null,
    is_pub: bool = false,
};

pub const Embed = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Component = struct {
    id: []const u8,
    name: []const u8,
};

pub const MapMode = lang.Ast.ParseOptions.MapMode;

pub const Options = struct {
    map: MapMode = .none,
};

const markup_extensions = [_][]const u8{ ".zx", ".mdzx", ".md" };

// `arena` holds the result; `gpa` what is only needed on the way. Files are opened from the
// working directory: on WASI a directory's handle can't read the files in it.
pub fn load(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    path: []const u8,
    label: []const u8,
    options: Options,
) !Source {
    var scratch_instance: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_instance.deinit();
    const scratch = scratch_instance.allocator();

    const contents = try Dir.cwd().readFileAllocOptions(io, try Dir.path.join(scratch, &.{ root, path }), arena, .unlimited, .of(u8), 0);
    var source: Source = .{
        .path = path,
        .output = try outputPath(arena, path),
        .label = label,
        .contents = contents,
        .zig = contents,
    };
    if (isMarkup(path)) {
        const tree: lang.Parse = try .parse(scratch, contents, if (std.mem.endsWith(u8, path, ".mdzx")) .mdzx else if (std.mem.endsWith(u8, path, ".md")) .md else .zx);
        try source.transpile(arena, scratch, &tree, options);
        const asts = try scratch.alloc(*const Ast, tree.codes.len);
        for (asts, tree.codes) |*ast, code| ast.* = &code.ast;
        try source.collect(arena, scratch, io, root, asts);
    } else if (std.mem.endsWith(u8, path, ".zig")) {
        const ast: Ast = try .parse(scratch, contents, .{ .mode = .zig });
        try source.collect(arena, scratch, io, root, &.{&ast});
    }
    return source;
}

// Stands in for a source that failed to load, so that compiling the app reports it.
pub fn broken(arena: Allocator, path: []const u8, label: []const u8, err: anyerror) !Source {
    return .{
        .path = path,
        .output = try outputPath(arena, path),
        .label = label,
        .contents = "",
        .zig = try arena.print("comptime {{\n    @compileError(\"unable to transpile '{f}': {t}\");\n}}\n", .{ std.zig.fmtString(label), err }),
    };
}

fn transpile(
    source: *Source,
    arena: Allocator,
    scratch: Allocator,
    tree: *const lang.Parse,
    options: Options,
) !void {
    const result = try lang.Ast.transpile(scratch, tree, .{ .path = source.label, .map = options.map });

    const components = try arena.alloc(Component, result.client_components.len);
    for (components, result.client_components) |*component, parsed| component.* = .{
        .id = try arena.dupe(u8, parsed.id),
        .name = try arena.dupe(u8, parsed.name),
    };
    source.components = components;

    const zig = result.zig_source;
    source.zig = switch (options.map) {
        .none, .file => try arena.dupe(u8, zig),
        .inlined => try std.mem.concat(arena, u8, &.{ zig, "\n", try result.sourcemap.?.formatEmbed(scratch) }),
    };
    if (options.map == .file) source.map = try result.sourcemap.?.formatHuman(arena, source.contents, zig);
}

// `asts` hold all of the source's Zig, its top level first.
fn collect(source: *Source, arena: Allocator, scratch: Allocator, io: std.Io, root: []const u8, asts: []const *const Ast) !void {
    var imports: std.ArrayList(Import) = .empty;
    var embeds: std.ArrayList(Embed) = .empty;
    for (asts, 0..) |ast, ast_index| for (0..ast.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (ast.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }
        const builtin = ast.tokenSlice(ast.nodeMainToken(node));
        const is_import = std.mem.eql(u8, builtin, "@import");
        if (!is_import and !std.mem.eql(u8, builtin, "@embedFile")) continue;

        const arg = ast.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse continue;
        if (ast.nodeTag(arg) != .string_literal) continue;
        const literal = std.zig.string_literal.parseAlloc(scratch, ast.tokenSlice(ast.nodeMainToken(arg))) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidLiteral => continue,
        };
        // `std`, `zx` and other modules.
        if (is_import and Dir.path.extension(literal).len == 0) continue;
        const path = try resolveWithin(arena, Dir.path.dirnamePosix(source.path) orelse "", literal) orelse continue;

        if (is_import) {
            // Markup imports what other markup turns into.
            const imported = if (isMarkup(source.path)) try outputPath(arena, path) else path;
            const target = try find(arena, io, root, imported) orelse continue;
            var import: Import = .{ .path = target };
            if (ast_index == 0) if (declaration(ast, node)) |variable| {
                import.name = try arena.dupe(u8, ast.tokenSlice(variable.ast.mut_token + 1));
                import.is_pub = variable.visib_token != null;
            };
            try imports.append(arena, import);
        } else {
            const contents = Dir.cwd().readFileAlloc(io, try Dir.path.join(scratch, &.{ root, path }), arena, .unlimited) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => continue,
            };
            try embeds.append(arena, .{ .path = path, .contents = contents });
        }
    };
    source.imports = imports.items;
    source.embeds = embeds.items;
}

// The top level declaration with this value.
fn declaration(ast: *const Ast, value: Ast.Node.Index) ?Ast.full.VarDecl {
    for (ast.rootDecls()) |decl| {
        const variable = ast.fullVarDecl(decl) orelse continue;
        if (variable.ast.init_node.unwrap() == value) return variable;
    }
    return null;
}

// The file that is the component `name`, if it is one: its import needn't be `pub`.
pub fn componentFile(source: *const Source, name: []const u8) ?[]const u8 {
    for (source.imports) |import| {
        if (std.mem.eql(u8, import.name orelse continue, name)) return import.path;
    }
    return null;
}

// The file behind an import of `path`: the markup a `.zig` is made from, or `path` itself.
pub fn find(arena: Allocator, io: std.Io, root: []const u8, path: []const u8) !?[]const u8 {
    if (std.mem.cutSuffix(u8, path, ".zig")) |stem| for (markup_extensions) |extension| {
        const markup = try std.mem.concat(arena, u8, &.{ stem, extension });
        if (try exists(arena, io, root, markup)) return markup;
    };
    return if (try exists(arena, io, root, path)) path else null;
}

fn exists(arena: Allocator, io: std.Io, root: []const u8, path: []const u8) !bool {
    Dir.cwd().access(io, try Dir.path.join(arena, &.{ root, path }), .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    };
    return true;
}

// Null when the path leaves the root: the compiler rejects such an import.
fn resolveWithin(arena: Allocator, dir: []const u8, path: []const u8) !?[]const u8 {
    const resolved = try Dir.path.resolveAllocPosix(arena, &.{ dir, path });
    if (Dir.path.isAbsolute(resolved) or std.mem.eql(u8, resolved, "..") or std.mem.startsWith(u8, resolved, "../")) return null;
    return resolved;
}

pub fn isMarkup(path: []const u8) bool {
    return markupStem(path) != null;
}

fn markupStem(path: []const u8) ?[]const u8 {
    for (markup_extensions) |extension| {
        if (std.mem.cutSuffix(u8, path, extension)) |stem| return stem;
    }
    return null;
}

pub fn outputPath(arena: Allocator, path: []const u8) ![]const u8 {
    const stem = markupStem(path) orelse return path;
    return std.mem.concat(arena, u8, &.{ stem, ".zig" });
}
