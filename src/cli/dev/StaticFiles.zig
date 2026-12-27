//! What's installed under `<prefix>/static`, so an asset-only rebuild can name the URLs it
//! changed: a directory install (`install assets/`) doesn't say which files it copied.
const std = @import("std");

const StaticFiles = @This();

// ctime too: installs keep the source's mtime.
const Stamp = struct { mtime: i96, ctime: i96, size: u64 };

gpa: std.mem.Allocator,
dir_path: []const u8,
stamps: std.StringHashMapUnmanaged(Stamp) = .empty,

pub fn init(gpa: std.mem.Allocator, install_prefix: []const u8) !StaticFiles {
    return .{ .gpa = gpa, .dir_path = try std.Io.Dir.path.join(gpa, &.{ install_prefix, "static" }) };
}

pub fn deinit(self: *StaticFiles) void {
    self.clear();
    self.stamps.deinit(self.gpa);
    self.gpa.free(self.dir_path);
}

/// Re-reads the dir; returns the URLs (`/assets/docs.css`) of files added or changed
/// since the last call, owned by the caller.
pub fn changed(self: *StaticFiles, io: std.Io) ![]const []const u8 {
    var next: std.StringHashMapUnmanaged(Stamp) = .empty;
    errdefer freeMap(self.gpa, &next);
    var urls: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (urls.items) |u| self.gpa.free(u);
        urls.deinit(self.gpa);
    }

    var dir = std.Io.Dir.cwd().openDir(io, self.dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    defer dir.close(io);
    var walker = try dir.walk(self.gpa);
    defer walker.deinit(io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const stamp: Stamp = .{ .mtime = st.mtime.nanoseconds, .ctime = st.ctime.nanoseconds, .size = st.size };
        const key = try self.gpa.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, key, '\\', '/');
        try next.put(self.gpa, key, stamp);
        const prev = self.stamps.get(key);
        if (prev == null or !std.meta.eql(prev.?, stamp)) try urls.append(self.gpa, try self.gpa.print("/{s}", .{key}));
    }

    self.clear();
    self.stamps.deinit(self.gpa);
    self.stamps = next;
    return urls.toOwnedSlice(self.gpa);
}

fn clear(self: *StaticFiles) void {
    var it = self.stamps.keyIterator();
    while (it.next()) |k| self.gpa.free(k.*);
    self.stamps.clearRetainingCapacity();
}

fn freeMap(gpa: std.mem.Allocator, map: *std.StringHashMapUnmanaged(Stamp)) void {
    var it = map.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    map.deinit(gpa);
}
