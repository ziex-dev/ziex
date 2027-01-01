// ZLS can't evaluate what `zx.style.css(@import("style.zig"))` and
// `zx.client.Worker.of(@import("worker.zig"))` return, so it sees another file in the import's
// place: a struct with the result's fields, each on its original's line.
const std = @import("std");
const styles = @import("styles.zig");
const workers = @import("workers.zig");

pub const Kind = enum {
    style,
    worker,

    const all = std.enums.values(Kind);

    fn stem(kind: Kind) []const u8 {
        return @tagName(kind);
    }

    // As long as `stem`, so that offsets stay the same.
    fn shadowStem(kind: Kind) []const u8 {
        return switch (kind) {
            .style => "__css",
            .worker => "__work",
        };
    }

    fn isCallee(kind: Kind, callee: []const u8) bool {
        return switch (kind) {
            .style => callee.len > 0 and isIdent(callee[callee.len - 1]),
            .worker => std.mem.endsWith(u8, callee, "Worker.of"),
        };
    }

    pub fn of(path: []const u8) ?Kind {
        const name = std.mem.cutSuffix(u8, std.Io.Dir.path.basenamePosix(path), ".zig") orelse return null;
        return std.meta.stringToEnum(Kind, name);
    }

    pub fn shadowPath(kind: Kind, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
        const dir = path[0 .. path.len - kind.stem().len - ".zig".len];
        return std.mem.concat(arena, u8, &.{ dir, kind.shadowStem(), ".zig" });
    }

    pub fn shadow(kind: Kind, arena: std.mem.Allocator, source: []const u8) ![]const u8 {
        return switch (kind) {
            .style => styles.fields(arena, source),
            .worker => workers.fields(arena, source),
        };
    }
};

pub fn importShadows(source: []u8) void {
    const start = "(@import(\"";
    var pos: usize = 0;
    while (std.mem.findPos(u8, source, pos, start)) |at| {
        pos = at + start.len;
        const len = std.mem.findScalar(u8, source[pos..], '"') orelse return;
        const path = source[pos..][0..len];
        pos += len;
        const kind = Kind.of(path) orelse continue;
        if (!kind.isCallee(source[0..at]) or !std.mem.startsWith(u8, source[pos..], "\"))")) continue;
        @memcpy(path[path.len - ".zig".len - kind.stem().len ..][0..kind.stem().len], kind.shadowStem());
    }
}

pub fn toOriginal(arena: std.mem.Allocator, v: anytype) error{OutOfMemory}!void {
    const T = @TypeOf(v.*);
    if (T == []const u8) {
        if (try originalText(arena, v.*)) |text| v.* = text;
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (comptime @hasField(T, "changes") and @hasField(T, "documentChanges")) {
                if (v.changes) |*changes| {
                    for (changes.map.keys()) |*uri| try toOriginal(arena, uri);
                    try changes.map.reIndex(arena);
                }
                return toOriginal(arena, &v.documentChanges);
            }
            inline for (info.field_names) |name| try toOriginal(arena, &@field(v.*, name));
        },
        .@"union" => |info| if (info.tag_type != null) switch (v.*) {
            inline else => |*payload| try toOriginal(arena, payload),
        },
        .optional => if (v.*) |*payload| try toOriginal(arena, payload),
        .pointer => |ptr| if (ptr.size == .slice) {
            for (@constCast(v.*)) |*item| try toOriginal(arena, item);
        },
        else => {},
    }
}

fn originalText(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    var out: ?[]u8 = null;
    for (Kind.all) |kind| {
        const stem = kind.shadowStem();
        var pos: usize = 0;
        while (std.mem.findPos(u8, text, pos, stem)) |at| {
            pos = at + stem.len;
            if ((at > 0 and isIdent(text[at - 1])) or (pos < text.len and isIdent(text[pos]))) continue;
            if (out == null) out = try arena.dupe(u8, text);
            @memcpy(out.?[at..pos], kind.stem());
        }
    }
    return out;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
