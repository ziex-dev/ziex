const std = @import("std");
const zx = @import("zx");

pub const User = struct { id: u32, name: []const u8 };

pub const Result = struct {
    total: usize,
    search: []const u8,
    users: []const User,
};

// Writes redirect back to the page (post/redirect/get), so a reload doesn't repeat them.
pub fn handle(page: zx.Page) Result {
    const qs = page.request.query;
    var users = load(page.arena);

    const changed = if (qs.get("reset") != null) blk: {
        users.clearRetainingCapacity();
        break :blk true;
    } else if (qs.get("delete")) |id| blk: {
        remove(&users, std.fmt.parseInt(u32, id, 10) catch break :blk false);
        break :blk true;
    } else if (qs.get("name")) |name| blk: {
        add(page.arena, &users, std.mem.trim(u8, name, " "));
        break :blk true;
    } else false;

    if (changed) {
        save(page.arena, users.items);
        page.response.redirect("/examples/form", .found);
    }

    const search = qs.get("search") orelse "";
    return .{ .total = users.items.len, .search = search, .users = filter(page.arena, users.items, search) };
}

fn add(arena: std.mem.Allocator, users: *std.ArrayList(User), name: []const u8) void {
    if (name.len == 0) return;
    var next_id: u32 = 1;
    for (users.items) |u| next_id = @max(next_id, u.id + 1);
    users.append(arena, .{ .id = next_id, .name = name }) catch {};
}

fn remove(users: *std.ArrayList(User), id: u32) void {
    for (users.items, 0..) |u, i| if (u.id == id) {
        _ = users.orderedRemove(i);
        return;
    };
}

fn filter(arena: std.mem.Allocator, users: []const User, search: []const u8) []const User {
    if (search.len == 0) return users;
    var out: std.ArrayList(User) = .empty;
    for (users) |u| if (std.ascii.findIgnoreCase(u.name, search) != null) out.append(arena, u) catch {};
    return out.items;
}

fn store() zx.Kv {
    return zx.kv.scoped(.@"examples/form");
}

fn load(arena: std.mem.Allocator) std.ArrayList(User) {
    var users: std.ArrayList(User) = .empty;
    const raw = store().get(arena, "users") catch return users;
    const saved = zx.util.zxon.parse([]User, arena, raw orelse return users, .{}) catch return users;
    users.appendSlice(arena, saved) catch {};
    return users;
}

fn save(arena: std.mem.Allocator, users: []const User) void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    zx.util.zxon.serialize(users, &aw.writer, .{}) catch return;
    store().put("users", aw.written(), .{}) catch {};
}
