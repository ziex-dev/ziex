const std = @import("std");
const zx = @import("../../root.zig");
const Component = zx.Component;

/// Recursively search for an element by tag name.
/// Resolves function components lazily during search.
pub fn getElementByName(self: *Component, allocator: std.mem.Allocator, io: std.Io, tag: zx.Element.Tag) ?*Component {
    return find(self, allocator, io, tag).found;
}

const Found = struct { found: ?*Component = null, changed: bool = false };

// Children slices may be immutable, so a level is copied only when the walk
// changes it (a resolved function component below, or the path to the match).
fn find(self: *Component, allocator: std.mem.Allocator, io: std.Io, tag: zx.Element.Tag) Found {
    switch (self.*) {
        .element => |*elem| {
            if (elem.tag == tag) {
                // Callers append to the match.
                elem.invalidate();
                return .{ .found = self };
            }
            // Components called here lose `@caching` and `@async`, so only go where a match can be.
            if ((tag == .head or tag == .body) and elem.tag != .html and elem.tag != .fragment) return .{};
            const children = elem.children orelse return .{};
            var copy: ?[]Component = null;
            for (children, 0..) |child, i| {
                if (child == .text or child == .none) continue;
                var c = child;
                const r = find(&c, allocator, io, tag);
                if (!r.changed and r.found == null) continue;
                const m = copy orelse blk: {
                    const m = allocator.alloc(Component, children.len) catch return .{};
                    @memcpy(m, children);
                    elem.invalidate();
                    elem.children = m;
                    copy = m;
                    break :blk m;
                };
                m[i] = c;
                if (r.found) |f| return .{ .found = if (f == &c) &m[i] else f, .changed = true };
            }
            return .{ .changed = copy != null };
        },
        .@"fn" => |func| {
            if (func.isIsland()) return .{};
            self.* = func.callIn(null, io) catch return .{};
            return .{ .found = find(self, allocator, io, tag).found, .changed = true };
        },
        .none, .text => return .{},
    }
}

pub fn appendChild(self: *Component, allocator: std.mem.Allocator, child: Component) !void {
    switch (self.*) {
        .element => |*elem| {
            elem.invalidate();
            if (elem.children) |existing| {
                const new_children = try allocator.alloc(Component, existing.len + 1);
                @memcpy(new_children[0..existing.len], existing);
                new_children[existing.len] = child;
                elem.children = new_children;
            } else {
                const new_children = try allocator.alloc(Component, 1);
                new_children[0] = child;
                elem.children = new_children;
            }
        },
        else => return error.NotAnElement,
    }
}

pub fn prependChild(self: *Component, allocator: std.mem.Allocator, child: Component) !void {
    switch (self.*) {
        .element => |*elem| {
            elem.invalidate();
            if (elem.children) |existing| {
                const new_children = try allocator.alloc(Component, existing.len + 1);
                new_children[0] = child;
                @memcpy(new_children[1..], existing);
                elem.children = new_children;
            } else {
                const new_children = try allocator.alloc(Component, 1);
                new_children[0] = child;
                elem.children = new_children;
            }
        },
        else => return error.NotAnElement,
    }
}
