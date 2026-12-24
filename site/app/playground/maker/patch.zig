// patch <zig lib> <Host.zig> <maker.patch> <out>: copies the parts of Zig's lib that the
// playground needs, with the patch applied. A hunk goes where its old lines are, so it
// survives moving but not a change to them.
const std = @import("std");
const Dir = std.Io.Dir;

const Hunk = struct { old: []const u8, new: []const u8 };
const Patch = std.array_hash_map.String([]const Hunk);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) return error.Usage;
    const cwd = Dir.cwd();
    var patch = try parse(arena, try cwd.readFileAlloc(io, args[3], arena, .unlimited));

    var lib = try cwd.openDir(io, args[1], .{ .iterate = true });
    defer lib.close(io);
    var out = try cwd.openDir(io, args[4], .{});
    defer out.close(io);

    var top = lib.iterate();
    while (try top.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".zig")) try lib.copyFile(entry.name, out, entry.name, io, .{});
    }
    for ([_][]const u8{ "std", "compiler", "compiler_rt" }) |name| {
        var dir = try lib.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const path = try std.mem.concat(arena, u8, &.{ name, "/", entry.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            if (patch.fetchOrderedRemove(path)) |file| {
                const source = try dir.readFileAlloc(io, entry.path, arena, .unlimited);
                try write(io, out, path, try apply(arena, path, source, file.value));
            } else try dir.copyFile(entry.path, out, path, io, .{ .make_path = true });
        }
    }
    for (patch.keys()) |path| std.process.fatal("maker.patch: Zig's lib has no {s}", .{path});
    try cwd.copyFile(args[2], out, "compiler/Maker/Host.zig", io, .{ .make_path = true });
}

fn write(io: std.Io, out: Dir, path: []const u8, data: []const u8) !void {
    try out.createDirPath(io, Dir.path.dirname(path).?);
    try out.writeFile(io, .{ .sub_path = path, .data = data });
}

fn apply(arena: std.mem.Allocator, path: []const u8, source: []const u8, hunks: []const Hunk) ![]const u8 {
    var text = source;
    for (hunks) |hunk| {
        if (std.mem.count(u8, text, hunk.old) != 1)
            std.process.fatal("maker.patch doesn't fit this Zig's {s}, which should have this once:\n{s}", .{ path, hunk.old });
        text = try std.mem.replaceOwned(u8, arena, text, hunk.old, hunk.new);
    }
    return text;
}

// A unified diff, as `diff -ru a b` writes it.
fn parse(arena: std.mem.Allocator, source: []const u8) !Patch {
    var patch: Patch = .empty;
    var hunks: std.ArrayList(Hunk) = .empty;
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    var path: []const u8 = "";
    // What's left of the hunk, from its header: a removed line can look like a file's.
    var old_left: usize = 0;
    var new_left: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (old_left + new_left > 0) {
            const kind = if (line.len == 0) ' ' else line[0];
            const text = if (line.len == 0) "" else line[1..];
            if (kind != ' ' and kind != '-' and kind != '+') return error.InvalidPatch;
            if (kind != '+') {
                try old.print(arena, "{s}\n", .{text});
                old_left = std.math.sub(usize, old_left, 1) catch return error.InvalidPatch;
            }
            if (kind != '-') {
                try new.print(arena, "{s}\n", .{text});
                new_left = std.math.sub(usize, new_left, 1) catch return error.InvalidPatch;
            }
            if (old_left + new_left > 0) continue;
            try hunks.append(arena, .{ .old = try old.toOwnedSlice(arena), .new = try new.toOwnedSlice(arena) });
            try patch.put(arena, path, try arena.dupe(Hunk, hunks.items));
        } else if (std.mem.cutPrefix(u8, line, "+++ b/")) |name| {
            path = name;
            hunks.clearRetainingCapacity();
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            var parts = std.mem.tokenizeScalar(u8, line, ' ');
            _ = parts.next();
            old_left = try length(parts.next());
            new_left = try length(parts.next());
        } else if (line.len > 0 and !std.mem.startsWith(u8, line, "--- a/")) return error.InvalidPatch;
    }
    if (old_left + new_left > 0) return error.InvalidPatch;
    return patch;
}

// Of `-12,7` or `-12`.
fn length(range: ?[]const u8) !usize {
    const text = range orelse return error.InvalidPatch;
    _, const n = std.mem.cutScalar(u8, text, ',') orelse return 1;
    return std.fmt.parseInt(usize, n, 10);
}
