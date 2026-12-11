//! DOM mutations encoded as fixed-size records and applied by JS in batches
//! (`pkg/ziex/src/wasm/dom_cmd.ts`), one wasm→JS call per batch.
const std = @import("std");
const zx = @import("../../root.zig");
const ext = @import("../wasm/browser.zig");
const delegation = @import("delegation.zig");

const is_client = zx.platform.isClient();

/// Wire opcodes -> `pkg/ziex/src/wasm/dom_cmd.ts`.
pub const DomOp = enum(u8) {
    create_element = 1,
    create_text = 2,
    /// Insert before an island's end comment (a JS handle).
    marker_insert = 3,
    set_attr = 4,
    set_prop = 5,
    remove_attr = 6,
    set_node_value = 7,
    set_inner_html = 8,
    append_child = 9,
    insert_before = 10,
    remove_child = 11,
    replace_child = 12,
    clear_children = 13,
    /// Delegate an event to this node: id, DOM name and flags (`delegation.zig`).
    listen = 14,
    /// Drop every delegated event type of this node.
    unlisten = 15,
    /// Like `create_*`, but adopt the server node at the hydration cursor if it matches.
    claim_element = 16,
    claim_text = 17,
    /// Push a hydration cursor over a node's children, or between two comments.
    hydrate_enter = 18,
    hydrate_range = 19,
    /// Pop the cursor, dropping server nodes nothing claimed.
    hydrate_exit = 20,
};

/// `u32` record count, then `u32` flags.
pub const header_size: usize = 8;
pub const record_size: usize = 24;
/// Header flag: more records follow in this render (JS defers after-connect work).
pub const flag_more: u32 = 1;
/// Flush mid-render past this size, so the buffer stays small instead of holding
/// a whole 10k-row mount (and leaving its outgrown copies behind).
const flush_bytes = 256 * 1024;

threadlocal var active_buf: ?*Buffer = null;

/// Activate `buf` as the current encoder; returns the previous buffer (if any).
pub fn activate(buf: *Buffer) ?*Buffer {
    const prev = active_buf;
    active_buf = buf;
    return prev;
}

pub fn deactivate(prev: ?*Buffer) void {
    active_buf = prev;
}

/// Allocator for strings a record points at, valid until that record is applied.
/// Null without an active buffer.
pub fn stringAllocator() ?std.mem.Allocator {
    const buf = active_buf orelse return null;
    return buf.strings.allocator();
}

pub const Buffer = struct {
    allocator: std.mem.Allocator,
    /// Flush payload, applied in place: header + records.
    bytes: std.ArrayList(u8) = .empty,
    /// Strings records point at; reset with the records.
    strings: std.heap.ArenaAllocator,
    count: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) Buffer {
        return .{ .allocator = allocator, .strings = .init(allocator) };
    }

    pub fn deinit(self: *Buffer) void {
        self.bytes.deinit(self.allocator);
        self.strings.deinit();
        self.* = undefined;
    }

    pub fn clear(self: *Buffer) void {
        _ = self.strings.reset(.retain_capacity);
        self.bytes.clearRetainingCapacity();
        self.count = 0;
    }

    /// Apply everything encoded so far; `more` while the render keeps encoding.
    fn send(self: *Buffer, more: bool) void {
        if (is_client and self.count > 0) {
            std.mem.writeInt(u32, self.bytes.items[0..4], self.count, .little);
            std.mem.writeInt(u32, self.bytes.items[4..8], if (more) flag_more else 0, .little);
            ext.flushDom(self.bytes.items.ptr, self.bytes.items.len);
        }
        self.clear();
    }

    pub fn flush(self: *Buffer) void {
        self.send(false);
    }

    fn appendRecord(self: *Buffer, op: DomOp, p0: u32, p1: u32, p2: u32, p3: u32, p4: u32) !void {
        if (self.bytes.items.len == 0) try self.bytes.appendNTimes(self.allocator, 0, header_size);
        const le = std.mem.nativeToLittle;
        const words = [6]u32{ le(u32, @backingInt(op)), le(u32, p0), le(u32, p1), le(u32, p2), le(u32, p3), le(u32, p4) };
        (try self.bytes.addManyAsArray(self.allocator, record_size)).* = @bitCast(words);
        self.count += 1;
        if (self.bytes.items.len >= flush_bytes) self.send(true);
    }

    fn id32(id: u64) u32 {
        return @truncate(id);
    }

    fn ptr32(s: []const u8) u32 {
        return if (s.len == 0) 0 else @intCast(@intFromPtr(s.ptr));
    }

    fn len32(s: []const u8) u32 {
        return @intCast(s.len);
    }

    pub fn createElement(self: *Buffer, tag_id: usize, vnode_id: u64) !void {
        try self.appendRecord(.create_element, @intCast(tag_id), id32(vnode_id), 0, 0, 0);
    }

    /// Create with an explicit tag name string (web components / `Tag.custom`).
    pub fn createElementNamed(self: *Buffer, tag_id: usize, name: []const u8, vnode_id: u64) !void {
        try self.appendRecord(.create_element, @intCast(tag_id), id32(vnode_id), ptr32(name), len32(name), 0);
    }

    pub fn createText(self: *Buffer, text: []const u8, vnode_id: u64) !void {
        try self.appendRecord(.create_text, ptr32(text), len32(text), id32(vnode_id), 0, 0);
    }

    pub fn markerInsert(self: *Buffer, vnode_id: u64, end_comment_ref: u32) !void {
        try self.appendRecord(.marker_insert, id32(vnode_id), end_comment_ref, 0, 0, 0);
    }

    /// `name` is the tag name for `Tag.custom`, else empty.
    pub fn claimElement(self: *Buffer, tag_id: usize, name: []const u8, vnode_id: u64) !void {
        try self.appendRecord(.claim_element, @intCast(tag_id), id32(vnode_id), ptr32(name), len32(name), 0);
    }

    pub fn claimText(self: *Buffer, text: []const u8, vnode_id: u64) !void {
        try self.appendRecord(.claim_text, ptr32(text), len32(text), id32(vnode_id), 0, 0);
    }

    pub fn hydrateEnter(self: *Buffer, vnode_id: u64) !void {
        try self.appendRecord(.hydrate_enter, id32(vnode_id), 0, 0, 0, 0);
    }

    pub fn hydrateRange(self: *Buffer, start_comment_ref: u32, end_comment_ref: u32) !void {
        try self.appendRecord(.hydrate_range, start_comment_ref, end_comment_ref, 0, 0, 0);
    }

    pub fn hydrateExit(self: *Buffer) !void {
        try self.appendRecord(.hydrate_exit, 0, 0, 0, 0, 0);
    }

    pub fn setAttr(self: *Buffer, vnode_id: u64, name: []const u8, val: []const u8) !void {
        try self.appendRecord(.set_attr, id32(vnode_id), ptr32(name), len32(name), ptr32(val), len32(val));
    }

    pub fn setProp(self: *Buffer, vnode_id: u64, name: []const u8, val: []const u8) !void {
        try self.appendRecord(.set_prop, id32(vnode_id), ptr32(name), len32(name), ptr32(val), len32(val));
    }

    pub fn removeAttr(self: *Buffer, vnode_id: u64, name: []const u8) !void {
        try self.appendRecord(.remove_attr, id32(vnode_id), ptr32(name), len32(name), 0, 0);
    }

    pub fn setNodeValue(self: *Buffer, vnode_id: u64, text: []const u8) !void {
        try self.appendRecord(.set_node_value, id32(vnode_id), ptr32(text), len32(text), 0, 0);
    }

    pub fn setInnerHtml(self: *Buffer, vnode_id: u64, html: []const u8) !void {
        try self.appendRecord(.set_inner_html, id32(vnode_id), ptr32(html), len32(html), 0, 0);
    }

    pub fn appendChild(self: *Buffer, parent_id: u64, child_id: u64) !void {
        try self.appendRecord(.append_child, id32(parent_id), id32(child_id), 0, 0, 0);
    }

    pub fn insertBefore(self: *Buffer, parent_id: u64, child_id: u64, ref_id: u64) !void {
        try self.appendRecord(.insert_before, id32(parent_id), id32(child_id), id32(ref_id), 0, 0);
    }

    pub fn removeChild(self: *Buffer, parent_id: u64, child_id: u64) !void {
        try self.appendRecord(.remove_child, id32(parent_id), id32(child_id), 0, 0, 0);
    }

    pub fn replaceChild(self: *Buffer, parent_id: u64, new_id: u64, old_id: u64) !void {
        try self.appendRecord(.replace_child, id32(parent_id), id32(new_id), id32(old_id), 0, 0);
    }

    pub fn clearChildren(self: *Buffer, parent_id: u64) !void {
        try self.appendRecord(.clear_children, id32(parent_id), 0, 0, 0, 0);
    }

    pub fn listen(self: *Buffer, vnode_id: u64, event: delegation.Event) !void {
        const name = delegation.domName(event);
        const flags: u8 = @bitCast(delegation.flags(event));
        try self.appendRecord(.listen, id32(vnode_id), @backingInt(event), ptr32(name), len32(name), flags);
    }

    pub fn unlisten(self: *Buffer, vnode_id: u64) !void {
        try self.appendRecord(.unlisten, id32(vnode_id), 0, 0, 0, 0);
    }
};

/// Encode into the active buffer, or apply a one-off buffer right away. A one-off
/// owns copies of its strings: callers may free theirs before JS reads them.
fn emit(comptime method: []const u8, args: anytype) void {
    const encode = @field(Buffer, method);
    if (active_buf) |buf| {
        @call(.auto, encode, .{buf} ++ args) catch {};
        return;
    }
    var tmp = Buffer.init(@import("../../root.zig").allocator);
    defer tmp.deinit();
    var owned = args;
    inline for (0..owned.len) |i| {
        if (@TypeOf(owned[i]) == []const u8) owned[i] = tmp.strings.allocator().dupe(u8, owned[i]) catch return;
    }
    @call(.auto, encode, .{&tmp} ++ owned) catch return;
    tmp.flush();
}

pub fn createElement(tag_id: usize, vnode_id: u64) void {
    emit("createElement", .{ tag_id, vnode_id });
}

pub fn createElementNamed(tag_id: usize, name: []const u8, vnode_id: u64) void {
    emit("createElementNamed", .{ tag_id, name, vnode_id });
}

pub fn createText(text: []const u8, vnode_id: u64) void {
    emit("createText", .{ text, vnode_id });
}

pub fn markerInsert(vnode_id: u64, end_comment_ref: u32) void {
    emit("markerInsert", .{ vnode_id, end_comment_ref });
}

pub fn claimElement(tag_id: usize, name: []const u8, vnode_id: u64) void {
    emit("claimElement", .{ tag_id, name, vnode_id });
}

pub fn claimText(text: []const u8, vnode_id: u64) void {
    emit("claimText", .{ text, vnode_id });
}

pub fn hydrateEnter(vnode_id: u64) void {
    emit("hydrateEnter", .{vnode_id});
}

pub fn hydrateRange(start_comment_ref: u32, end_comment_ref: u32) void {
    emit("hydrateRange", .{ start_comment_ref, end_comment_ref });
}

pub fn hydrateExit() void {
    emit("hydrateExit", .{});
}

pub fn setAttr(vnode_id: u64, name: []const u8, val: []const u8) void {
    emit("setAttr", .{ vnode_id, name, val });
}

pub fn setProp(vnode_id: u64, name: []const u8, val: []const u8) void {
    emit("setProp", .{ vnode_id, name, val });
}

pub fn removeAttr(vnode_id: u64, name: []const u8) void {
    emit("removeAttr", .{ vnode_id, name });
}

pub fn setNodeValue(vnode_id: u64, text: []const u8) void {
    emit("setNodeValue", .{ vnode_id, text });
}

pub fn setInnerHtml(vnode_id: u64, html: []const u8) void {
    emit("setInnerHtml", .{ vnode_id, html });
}

pub fn appendChild(parent_id: u64, child_id: u64) void {
    emit("appendChild", .{ parent_id, child_id });
}

pub fn insertBefore(parent_id: u64, child_id: u64, ref_id: u64) void {
    emit("insertBefore", .{ parent_id, child_id, ref_id });
}

pub fn removeChild(parent_id: u64, child_id: u64) void {
    emit("removeChild", .{ parent_id, child_id });
}

pub fn replaceChild(parent_id: u64, new_id: u64, old_id: u64) void {
    emit("replaceChild", .{ parent_id, new_id, old_id });
}

/// Remove every child of `parent_id` in one go.
pub fn clearChildren(parent_id: u64) void {
    emit("clearChildren", .{parent_id});
}

pub fn listen(vnode_id: u64, event: delegation.Event) void {
    emit("listen", .{ vnode_id, event });
}

pub fn unlisten(vnode_id: u64) void {
    emit("unlisten", .{vnode_id});
}
