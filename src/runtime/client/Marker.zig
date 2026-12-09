/// An island's SSR boundary: `<!--$id-->`, `<!--$id {"prop":"value"}-->` or
/// `<!--$id [val1, val2]-->` up to `<!--/$id-->`.
const Marker = @This();

const std = @import("std");
const js = @import("js.zig");
const dom_cmd = @import("dom_cmd.zig");
const render = @import("render.zig");

start: js.Object,
end: js.Object,
/// Props from the start comment (`{...}` or `[...]`), owned.
props_zon: ?[]const u8,

/// An island of `components[component]`, from `scan`.
pub const Found = struct { component: usize, marker: Marker };

/// Every complete island of `components` (anything with an `id`) in document order,
/// from one walk that reads each comment once. `skip_claimed` leaves out mounted ones.
/// Free the slice with `allocator`; each marker is owned by the caller.
pub fn scan(allocator: std.mem.Allocator, components: anytype, skip_claimed: bool) []Found {
    const document = js.global.get(js.Object, "document") catch return &.{};
    defer document.deinit();
    const body = document.get(js.Object, "body") catch return &.{};
    defer body.deinit();
    const show_comment: i32 = 128; // NodeFilter.SHOW_COMMENT
    const walker = document.call(js.Object, "createTreeWalker", .{ body, show_comment }) catch return &.{};
    defer walker.deinit();

    // Starts in document order; `end` is set when the matching `<!--/$id-->` arrives.
    const Slot = struct { component: usize, start: js.Object, end: ?js.Object = null, props_zon: ?[]const u8 };
    var slots: std.ArrayList(Slot) = .empty;
    defer slots.deinit(allocator);
    // Indexes into `slots` still waiting for their end; islands may nest.
    var open: std.ArrayList(usize) = .empty;
    defer open.deinit(allocator);

    while (walker.call(js.Object, "nextNode", .{})) |node| {
        var keep = false;
        defer if (!keep) node.deinit();
        const text = node.getAlloc(js.String, allocator, "textContent") catch continue;
        defer allocator.free(text);

        if (text.len > 1 and text[0] == '$') {
            const space = std.mem.findScalar(u8, text, ' ');
            const ci = indexOf(components, text[1 .. space orelse text.len]) orelse continue;
            if (skip_claimed and (node.get(bool, "__zx") catch false)) continue;
            var props_zon: ?[]const u8 = null;
            if (space) |sp| if (std.mem.findAny(u8, text[sp..], "{[")) |i| {
                props_zon = allocator.dupe(u8, text[sp + i ..]) catch null;
            };
            slots.append(allocator, .{ .component = ci, .start = node, .props_zon = props_zon }) catch {
                if (props_zon) |p| allocator.free(p);
                continue;
            };
            open.append(allocator, slots.items.len - 1) catch {
                _ = slots.pop();
                if (props_zon) |p| allocator.free(p);
                continue;
            };
            keep = true;
        } else if (text.len > 2 and std.mem.startsWith(u8, text, "/$")) {
            const ci = indexOf(components, text[2..]) orelse continue;
            var j = open.items.len;
            while (j > 0) {
                j -= 1;
                const slot = &slots.items[open.items[j]];
                if (slot.component != ci) continue;
                slot.end = node;
                keep = true;
                _ = open.orderedRemove(j);
                break;
            }
        }
    } else |_| {}

    var out: std.ArrayList(Found) = .empty;
    for (slots.items) |slot| {
        const marker: Marker = .{ .start = slot.start, .end = slot.end orelse {
            slot.start.deinit();
            if (slot.props_zon) |p| allocator.free(p);
            continue;
        }, .props_zon = slot.props_zon };
        out.append(allocator, .{ .component = slot.component, .marker = marker }) catch marker.deinit(allocator);
    }
    return out.toOwnedSlice(allocator) catch {
        for (out.items) |f| f.marker.deinit(allocator);
        out.deinit(allocator);
        return &.{};
    };
}

fn indexOf(components: anytype, id: []const u8) ?usize {
    for (components, 0..) |c, i| if (std.mem.eql(u8, c.id, id)) return i;
    return null;
}

/// Flags the start comment as mounted, so `Client.sync` skips it.
pub fn claim(self: Marker) void {
    self.start.set("__zx", true) catch {};
}

pub fn deinit(self: Marker, allocator: std.mem.Allocator) void {
    self.start.deinit();
    self.end.deinit();
    if (self.props_zon) |p| allocator.free(p);
}

/// Adopt the server-rendered nodes between the comments as `vnode`'s DOM.
pub fn hydrate(self: Marker, allocator: std.mem.Allocator, vnode: *render.VNode, client: anytype) !void {
    dom_cmd.hydrateRange(@backingInt(self.start.value), @backingInt(self.end.value));
    defer dom_cmd.hydrateExit();
    _ = try render.createPlatformNodes(allocator, vnode, client, .{ .hydrate = true });
}

/// Insert a vnode's DOM node (from JS `domNodes`) before the end comment.
pub fn insert(self: Marker, vnode_id: u64) void {
    dom_cmd.markerInsert(vnode_id, @backingInt(self.end.value));
}

/// Remove everything between the comments in one Range operation (no JS handle
/// per removed node).
pub fn clear(self: Marker) void {
    const document = js.global.get(js.Object, "document") catch return;
    defer document.deinit();
    const range = document.call(js.Object, "createRange", .{}) catch return;
    defer range.deinit();
    range.call(void, "setStartAfter", .{self.start}) catch return;
    range.call(void, "setEndBefore", .{self.end}) catch return;
    range.call(void, "deleteContents", .{}) catch {};
}
