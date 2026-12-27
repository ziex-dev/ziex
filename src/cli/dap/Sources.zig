/// An app's sources and the transpiled copies its executable was built from.
const Sources = @This();

const std = @import("std");
const CodeMap = @import("lang").sourcemap.CodeMap;
const Position = @import("lang").sourcemap.Position;

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

const File = struct { generated: []const u8, map: CodeMap };

by_generated: std.array_hash_map.String(File) = .empty,
by_source: std.array_hash_map.String(File) = .empty,

pub const Location = struct { path: []const u8, position: Position };

// `cwd` is what the paths in the maps are relative to.
pub fn load(arena: Allocator, io: std.Io, transpile_dir: []const u8, cwd: []const u8) !Sources {
    var sources: Sources = .{};
    var dir = try Dir.cwd().openDir(io, transpile_dir, .{ .iterate = true });
    defer dir.close(io);
    var copies: std.ArrayList([]const u8) = .empty;
    var app_dir: ?[]const u8 = null;
    var walker = try dir.walk(arena);
    defer walker.deinit(io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const rel = try arena.dupe(u8, entry.path);
        const zig = try dir.readFileAlloc(io, rel, arena, .unlimited);
        // The marker of a map can also be in ordinary code.
        const parsed = CodeMap.parse(arena, zig) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => null,
        };
        var map = parsed orelse {
            try copies.append(arena, rel);
            continue;
        };
        map.path = try Dir.path.resolveAlloc(arena, &.{ cwd, map.path });
        Dir.cwd().access(io, map.path, .{}) catch continue;
        try sources.add(arena, try Dir.path.join(arena, &.{ transpile_dir, rel }), map);

        const stem = map.path[0 .. map.path.len - Dir.path.extension(map.path).len];
        if (std.mem.cutSuffix(u8, stem, rel[0 .. rel.len - ".zig".len])) |root| {
            if (std.mem.endsWith(u8, root, "/")) app_dir = root;
        }
    }
    if (app_dir) |root| for (copies.items) |rel| {
        const path = try Dir.path.join(arena, &.{ root, rel });
        Dir.cwd().access(io, path, .{}) catch continue;
        try sources.add(arena, try Dir.path.join(arena, &.{ transpile_dir, rel }), .{ .path = path });
    };
    return sources;
}

fn add(sources: *Sources, arena: Allocator, generated: []const u8, map: CodeMap) !void {
    const file: File = .{ .generated = generated, .map = map };
    try sources.by_generated.put(arena, generated, file);
    try sources.by_source.put(arena, map.path, file);
}

pub fn toSource(sources: *const Sources, generated: []const u8, position: Position) ?Location {
    const file = sources.by_generated.get(generated) orelse return null;
    return .{ .path = file.map.path, .position = file.map.toSource(position) };
}
