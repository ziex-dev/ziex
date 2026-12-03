//! An island's SSR boundary: `<!--$id-->`, `<!--$id {"prop":"value"}-->` or
//! `<!--$id [val1, val2]-->` up to `<!--/$id-->`.
const Marker = @This();

const std = @import("std");
const js = @import("js.zig");
const dom_cmd = @import("dom_cmd.zig");
const render = @import("render.zig");

start: js.Object,
end: js.Object,
/// Props from the start comment (`{...}` or `[...]`), owned.
props_zon: ?[]const u8,

/// The `occurrence`-th (0-based, document order) island with component `id`.
pub fn find(allocator: std.mem.Allocator, id: []const u8, occurrence: usize) error{MarkerNotFound}!Marker {
    const document = js.global.get(js.Object, "document") catch return error.MarkerNotFound;
    defer document.deinit();
    const body = document.get(js.Object, "body") catch return error.MarkerNotFound;
    defer body.deinit();
    const show_comment: i32 = 128; // NodeFilter.SHOW_COMMENT
    const walker = document.call(js.Object, "createTreeWalker", .{ body, show_comment }) catch return error.MarkerNotFound;
    defer walker.deinit();

    var start: ?js.Object = null;
    errdefer if (start) |c| c.deinit();
    var props_zon: ?[]const u8 = null;
    errdefer if (props_zon) |p| allocator.free(p);
    // Islands sharing an id never nest, so the n-th start pairs with the n-th end.
    var starts_seen: usize = 0;
    var ends_seen: usize = 0;

    while (walker.call(js.Object, "nextNode", .{})) |node| {
        var keep = false;
        defer if (!keep) node.deinit();
        const text = node.getAlloc(js.String, allocator, "textContent") catch continue;
        defer allocator.free(text);

        if (text.len > id.len and text[0] == '$' and std.mem.eql(u8, text[1 .. id.len + 1], id)) {
            const rest = text[id.len + 1 ..];
            if (rest.len > 0 and rest[0] != ' ') continue;
            if (starts_seen < occurrence) {
                starts_seen += 1;
            } else if (start == null) {
                keep = true;
                start = node;
                if (std.mem.findAny(u8, rest, "{[")) |i| props_zon = allocator.dupe(u8, rest[i..]) catch null;
            }
        } else if (text.len == id.len + 2 and std.mem.startsWith(u8, text, "/$") and std.mem.eql(u8, text[2..], id)) {
            if (ends_seen < occurrence) {
                ends_seen += 1;
            } else if (start) |s| {
                keep = true;
                return .{ .start = s, .end = node, .props_zon = props_zon };
            }
        }
    } else |_| {}

    return error.MarkerNotFound;
}

/// The island starting at comment `start` (owned on success), up to its `<!--/$id-->`.
pub fn fromStart(allocator: std.mem.Allocator, start: js.Object, id: []const u8) error{MarkerNotFound}!Marker {
    const document = js.global.get(js.Object, "document") catch return error.MarkerNotFound;
    defer document.deinit();
    const body = document.get(js.Object, "body") catch return error.MarkerNotFound;
    defer body.deinit();
    const walker = document.call(js.Object, "createTreeWalker", .{ body, @as(i32, 128) }) catch return error.MarkerNotFound;
    defer walker.deinit();
    walker.set("currentNode", start) catch return error.MarkerNotFound;

    const text = start.getAlloc(js.String, allocator, "textContent") catch return error.MarkerNotFound;
    defer allocator.free(text);
    var props_zon: ?[]const u8 = null;
    if (std.mem.findAny(u8, text, "{[")) |i| props_zon = allocator.dupe(u8, text[i..]) catch null;
    errdefer if (props_zon) |p| allocator.free(p);

    while (walker.call(js.Object, "nextNode", .{})) |node| {
        const t = node.getAlloc(js.String, allocator, "textContent") catch {
            node.deinit();
            continue;
        };
        defer allocator.free(t);
        if (t.len == id.len + 2 and std.mem.startsWith(u8, t, "/$") and std.mem.eql(u8, t[2..], id)) {
            return .{ .start = start, .end = node, .props_zon = props_zon };
        }
        node.deinit();
    } else |_| {}
    return error.MarkerNotFound;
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
