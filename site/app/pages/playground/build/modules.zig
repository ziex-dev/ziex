// What a build's files can `@import` by name, for the language server: read from the
// arguments Maker compiles build.zig and the app with.
const std = @import("std");
const zx = @import("zx");
const wasi = @import("../wasi.zig");
const sourcemap = @import("../editor/sourcemap.zig");

const Node = wasi.Node;

pub const Module = struct { name: []const u8, path: []const u8 };
pub const Source = struct { name: []const u8, content: []const u8 };

// Paths are relative to the project.
pub const Modules = struct {
    // Null when the build didn't get to compiling it.
    app: ?[]const Module = null,
    // For build.zig, where a package's name is its build.zig.
    build: ?[]const Module = null,
    // The files of the modules that didn't come with the playground.
    sources: []const Source = &.{},
};

const Import = struct { name: []const u8, module: []const u8 };
const Compiled = struct { path: []const u8, imports: []const Import };
const Graph = std.array_hash_map.String(Compiled);

// The last build's.
pub var last: Modules = .{};
var arena_state: std.heap.ArenaAllocator = .init(zx.allocator);

pub fn reset() void {
    last = .{};
    _ = arena_state.reset(.free_all);
}

pub fn record(argv: []const []const u8) !void {
    const arena = arena_state.allocator();
    const graph = try parse(arena, argv);
    if (graph.contains("@build")) last.build = try reachable(arena, graph, "@build");
    if (graph.contains("app") and graph.contains("zx")) last.app = try reachable(arena, graph, "app");
}

pub fn collectSources(project: *Node) !void {
    const arena = arena_state.allocator();
    var sources: std.array_hash_map.String([]const u8) = .empty;
    for ([_]?[]const Module{ last.app, last.build }) |list| {
        for (list orelse continue) |module| try addSource(arena, &sources, project, module.path);
    }
    const out = try arena.alloc(Source, sources.count());
    for (out, sources.keys(), sources.values()) |*source, name, content| source.* = .{ .name = name, .content = content };
    last.sources = out;
}

// `--dep <name>[=<module>]`s belong to the `-M<module>=<path>` after them.
fn parse(arena: std.mem.Allocator, argv: []const []const u8) !Graph {
    var graph: Graph = .empty;
    var imports: std.ArrayList(Import) = .empty;
    for (argv[0 .. argv.len - 1], argv[1..]) |flag, arg| {
        if (std.mem.eql(u8, flag, "--dep")) {
            const name, const module = std.mem.cutScalar(u8, arg, '=') orelse .{ arg, arg };
            try imports.append(arena, .{ .name = try arena.dupe(u8, name), .module = try arena.dupe(u8, module) });
        } else if (std.mem.cutPrefix(u8, arg, "-M")) |module| {
            const name, const path = std.mem.cutScalar(u8, module, '=') orelse continue;
            try graph.put(arena, try arena.dupe(u8, name), .{
                .path = try std.Io.Dir.path.resolvePosix(arena, &.{path}),
                .imports = try imports.toOwnedSlice(arena),
            });
        }
    }
    return graph;
}

// The nearest module of a name wins: imports of `root`, then those of its imports.
fn reachable(arena: std.mem.Allocator, graph: Graph, root: []const u8) ![]const Module {
    var found: std.array_hash_map.String([]const u8) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.append(arena, root);
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const compiled = graph.get(queue.items[i]) orelse continue;
        for (compiled.imports) |import| {
            if (isZiexs(import.name) or found.contains(import.name)) continue;
            const module = graph.get(import.module) orelse continue;
            try found.put(arena, import.name, module.path);
            try queue.append(arena, import.module);
        }
    }
    const out = try arena.alloc(Module, found.count());
    for (out, found.keys(), found.values()) |*module, name, path| module.* = .{ .name = name, .path = path };
    return out;
}

// The language server always has `zx` and `ziex`; the rest is what `ziex.init` generates.
fn isZiexs(name: []const u8) bool {
    for ([_][]const u8{ "zx", "ziex", "app", "app_opts", "manifest" }) |own| if (std.mem.eql(u8, name, own)) return true;
    return std.mem.startsWith(u8, name, "zx_") or std.mem.startsWith(u8, name, "__");
}

// `path` and the files it imports.
fn addSource(arena: std.mem.Allocator, sources: *std.array_hash_map.String([]const u8), project: *Node, path: []const u8) !void {
    if (std.mem.startsWith(u8, path, "..") or sources.contains(path)) return;
    const content = try arena.dupe(u8, sourcemap.stripMap(project.readPath(path) orelse return));
    try sources.put(arena, path, content);

    const open = "@import(\"";
    var rest = content;
    while (std.mem.find(u8, rest, open)) |at| {
        rest = rest[at + open.len ..];
        const import = rest[0 .. std.mem.findScalar(u8, rest, '"') orelse return];
        const dot = std.mem.findScalarLast(u8, import, '.') orelse continue;
        for ([_][]const u8{ ".zig", ".zx", ".zon" }) |ext| {
            if (!std.mem.eql(u8, import[dot..], ext)) continue;
            const dir = std.Io.Dir.path.dirnamePosix(path) orelse "";
            try addSource(arena, sources, project, try std.Io.Dir.path.resolvePosix(arena, &.{ dir, import }));
        }
    }
}
