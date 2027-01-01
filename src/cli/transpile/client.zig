const std = @import("std");
const app = @import("app.zig");
const Source = @import("Source.zig");

const Allocator = std.mem.Allocator;
const Component = app.Component;

// The `@client` components of a module that is transpiled on its own, for the app using it.
pub const filename = "__$app.client.zon";

const Entry = struct {
    id: []const u8,
    name: []const u8,
    path: []const u8,
    route: []const u8,
    // From the module's root, through its `pub` imports.
    decl: []const u8,
};

pub fn render(arena: Allocator, sources: []const Source) ![]const u8 {
    var by_path: std.array_hash_map.String(*const Source) = .empty;
    for (sources) |*source| try by_path.put(arena, source.path, source);

    // Prefixes found breadth first, so each is the shortest.
    const root = &sources[0];
    var prefixes: std.array_hash_map.String([]const u8) = .empty;
    try prefixes.put(arena, root.path, "");
    var i: usize = 0;
    while (i < prefixes.count()) : (i += 1) {
        const source = by_path.get(prefixes.keys()[i]) orelse continue;
        const prefix = prefixes.values()[i];
        for (source.imports) |import| {
            if (!import.is_pub) continue;
            const name = import.name.?;
            if (prefixes.contains(import.path)) continue;
            try prefixes.put(arena, import.path, try std.mem.concat(arena, u8, &.{ prefix, name, "." }));
        }
    }

    var entries: std.ArrayList(Entry) = .empty;
    for (sources) |source| for (source.components) |component| {
        const decl = if (publicFile(prefixes, source, component.name)) |file|
            file
        else if (prefixes.get(source.path)) |prefix|
            try std.mem.concat(arena, u8, &.{ prefix, component.name })
        else {
            std.debug.print("Warning: client component '{s}' in {s} is not reachable from {s} through pub declarations\n", .{
                component.name, source.output, root.output,
            });
            continue;
        };
        try entries.append(arena, .{
            .id = component.id,
            .name = component.name,
            .path = source.output,
            .route = try app.componentRoute(arena, source.label),
            .decl = decl,
        });
    };

    var out: std.Io.Writer.Allocating = .init(arena);
    try std.zon.stringify.serialize(entries.items, .{ .whitespace = true }, &out.writer);
    return out.written();
}

// The path through `pub` imports to the file that is the component `name`.
fn publicFile(prefixes: std.array_hash_map.String([]const u8), source: Source, name: []const u8) ?[]const u8 {
    const prefix = prefixes.get(source.componentFile(name) orelse return null) orelse return null;
    return std.mem.cutSuffix(u8, prefix, ".");
}

// Adds what is in the `<module>.zon` files of `dir_path`.
pub fn read(
    arena: Allocator,
    io: std.Io,
    dir_path: []const u8,
    modules: *std.ArrayList(app.Module),
    components: *std.ArrayList(Component),
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const name = std.mem.cutSuffix(u8, entry.name, ".zon") orelse continue;
        try names.append(arena, try arena.dupe(u8, name));
    }
    std.mem.sort([]const u8, names.items, {}, app.lessThan);

    for (names.items) |name| {
        const path = try std.mem.concat(arena, u8, &.{ name, ".zon" });
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const entries = try std.zon.parse.fromSlice([]const Entry, .{
            .gpa = arena,
            .arena = arena,
            .source = try dir.readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0),
            .diagnostics = &diagnostics,
        });
        try modules.append(arena, .{ .path = name, .client = entries.len > 0, .in_client = entries.len > 0 });
        for (entries) |entry| try components.append(arena, .{
            .id = entry.id,
            .name = entry.name,
            .path = entry.path,
            .route = entry.route,
            .module = name,
            .decl = entry.decl,
        });
    }
}
