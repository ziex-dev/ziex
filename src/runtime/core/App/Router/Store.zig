/// String key/values shared by a request's layouts and page, as `page.store`.
const Store = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const Backing = struct {
    arena: Allocator,
    map: std.StringHashMapUnmanaged([]const u8) = .empty,
};

backing: ?*Backing = null,

pub fn init(arena: Allocator) Store {
    const backing = arena.create(Backing) catch return .{};
    backing.* = .{ .arena = arena };
    return .{ .backing = backing };
}

pub fn set(self: Store, key: []const u8, value: []const u8) void {
    const backing = self.backing orelse return;
    const gop = backing.map.getOrPut(backing.arena, key) catch return;
    if (!gop.found_existing) {
        gop.key_ptr.* = backing.arena.dupe(u8, key) catch {
            _ = backing.map.remove(key);
            return;
        };
    }
    gop.value_ptr.* = backing.arena.dupe(u8, value) catch return;
}

pub fn get(self: Store, key: []const u8) ?[]const u8 {
    const backing = self.backing orelse return null;
    return backing.map.get(key);
}
