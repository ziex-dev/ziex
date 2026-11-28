const std = @import("std");
const ext = @import("window/extern.zig");
const window = @import("window.zig");

pub const is_wasm = window.is_wasm;

/// Wire opcodes -> `pkg/ziex/src/wasm/dom_cmd.ts`.
pub const DomOp = enum(u8) {
    create_element = 1,
    create_text = 2,
    hydrate_insert = 3,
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
};

pub const HEADER_SIZE: usize = 8;
pub const RECORD_SIZE: usize = 24;

threadlocal var active_buf: ?*DomCmdBuffer = null;

/// Activate `buf` as the current encoder; returns the previous buffer (if any).
pub fn activate(buf: *DomCmdBuffer) ?*DomCmdBuffer {
    const prev = active_buf;
    active_buf = buf;
    return prev;
}

pub fn deactivate(prev: ?*DomCmdBuffer) void {
    active_buf = prev;
}

/// Current buffer, or null if none is active.
pub fn current() ?*DomCmdBuffer {
    return active_buf;
}

/// Transfer `s` into the active buffer's owned list. If no active buffer,
/// returns `s` unchanged (caller remains responsible).
pub fn takeOwnedActive(s: []u8) []const u8 {
    if (active_buf) |buf| return buf.takeOwned(s);
    return s;
}

/// Copy `s` into the active buffer's owned storage (lives until flush/clear).
pub fn dupeActive(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (active_buf) |buf| return try buf.dupe(s);
    return try allocator.dupe(u8, s);
}

pub const DomCmdBuffer = struct {
    allocator: std.mem.Allocator,
    /// In-place flush payload: 8-byte header + records.
    bytes: std.ArrayList(u8) = .empty,
    /// Heap strings that must outlive encode until flush.
    owned: std.ArrayList([]u8) = .empty,
    count: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) DomCmdBuffer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DomCmdBuffer) void {
        self.freeOwned();
        self.bytes.deinit(self.allocator);
        self.owned.deinit(self.allocator);
        self.* = undefined;
    }

    fn freeOwned(self: *DomCmdBuffer) void {
        for (self.owned.items) |s| self.allocator.free(s);
        self.owned.clearRetainingCapacity();
    }

    pub fn clear(self: *DomCmdBuffer) void {
        self.freeOwned();
        self.bytes.clearRetainingCapacity();
        self.count = 0;
    }

    /// Take ownership of an allocator-owned slice; kept until flush/clear.
    pub fn takeOwned(self: *DomCmdBuffer, s: []u8) []const u8 {
        self.owned.append(self.allocator, s) catch {
            self.allocator.free(s);
            return "";
        };
        return s;
    }

    /// Duplicate into buffer-owned memory valid until the next `clear`/`flush`/`deinit`.
    pub fn dupe(self: *DomCmdBuffer, s: []const u8) ![]const u8 {
        const copy = try self.allocator.dupe(u8, s);
        try self.owned.append(self.allocator, copy);
        return copy;
    }

    /// Flush in-place (no extra alloc/copy of the record stream).
    pub fn flush(self: *DomCmdBuffer) void {
        if (!is_wasm) {
            self.clear();
            return;
        }
        if (self.count == 0) {
            self.clear();
            return;
        }

        std.mem.writeInt(u32, self.bytes.items[0..4], self.count, .little);
        std.mem.writeInt(u32, self.bytes.items[4..8], 0, .little);
        ext._flush(self.bytes.items.ptr, self.bytes.items.len);
        self.clear();
    }

    fn ensureHeader(self: *DomCmdBuffer) !void {
        if (self.bytes.items.len >= HEADER_SIZE) return;
        try self.bytes.appendNTimes(self.allocator, 0, HEADER_SIZE);
    }

    fn appendRecord(self: *DomCmdBuffer, op: DomOp, p0: u32, p1: u32, p2: u32, p3: u32, p4: u32) !void {
        try self.ensureHeader();
        const rec = try self.bytes.addManyAsArray(self.allocator, RECORD_SIZE);
        const le = std.mem.nativeToLittle;
        const words = [6]u32{ le(u32, @backingInt(op)), le(u32, p0), le(u32, p1), le(u32, p2), le(u32, p3), le(u32, p4) };
        rec.* = @bitCast(words);
        self.count += 1;
    }

    inline fn id32(id: u64) u32 {
        return @truncate(id);
    }

    inline fn ptr32(s: []const u8) u32 {
        if (s.len == 0) return 0;
        return @intCast(@intFromPtr(s.ptr));
    }

    pub fn createElement(self: *DomCmdBuffer, tag_id: usize, vnode_id: u64) !void {
        try self.appendRecord(.create_element, @intCast(tag_id), id32(vnode_id), 0, 0, 0);
    }

    /// Create with an explicit tag name string (web components / `Tag.custom`).
    pub fn createElementNamed(self: *DomCmdBuffer, tag_id: usize, name: []const u8, vnode_id: u64) !void {
        try self.appendRecord(.create_element, @intCast(tag_id), id32(vnode_id), ptr32(name), @intCast(name.len), 0);
    }

    pub fn createText(self: *DomCmdBuffer, text: []const u8, vnode_id: u64) !void {
        try self.appendRecord(.create_text, ptr32(text), @intCast(text.len), id32(vnode_id), 0, 0);
    }

    pub fn hydrateInsert(self: *DomCmdBuffer, vnode_id: u64, end_comment_ref: u32) !void {
        try self.appendRecord(.hydrate_insert, id32(vnode_id), end_comment_ref, 0, 0, 0);
    }

    pub fn setAttr(self: *DomCmdBuffer, vnode_id: u64, name: []const u8, val: []const u8) !void {
        try self.appendRecord(.set_attr, id32(vnode_id), ptr32(name), @intCast(name.len), ptr32(val), @intCast(val.len));
    }

    pub fn setProp(self: *DomCmdBuffer, vnode_id: u64, name: []const u8, val: []const u8) !void {
        try self.appendRecord(.set_prop, id32(vnode_id), ptr32(name), @intCast(name.len), ptr32(val), @intCast(val.len));
    }

    pub fn removeAttr(self: *DomCmdBuffer, vnode_id: u64, name: []const u8) !void {
        try self.appendRecord(.remove_attr, id32(vnode_id), ptr32(name), @intCast(name.len), 0, 0);
    }

    pub fn setNodeValue(self: *DomCmdBuffer, vnode_id: u64, text: []const u8) !void {
        try self.appendRecord(.set_node_value, id32(vnode_id), ptr32(text), @intCast(text.len), 0, 0);
    }

    pub fn setInnerHtml(self: *DomCmdBuffer, vnode_id: u64, html: []const u8) !void {
        try self.appendRecord(.set_inner_html, id32(vnode_id), ptr32(html), @intCast(html.len), 0, 0);
    }

    pub fn appendChild(self: *DomCmdBuffer, parent_id: u64, child_id: u64) !void {
        try self.appendRecord(.append_child, id32(parent_id), id32(child_id), 0, 0, 0);
    }

    pub fn insertBefore(self: *DomCmdBuffer, parent_id: u64, child_id: u64, ref_id: u64) !void {
        try self.appendRecord(.insert_before, id32(parent_id), id32(child_id), id32(ref_id), 0, 0);
    }

    pub fn removeChild(self: *DomCmdBuffer, parent_id: u64, child_id: u64) !void {
        try self.appendRecord(.remove_child, id32(parent_id), id32(child_id), 0, 0, 0);
    }

    pub fn replaceChild(self: *DomCmdBuffer, parent_id: u64, new_id: u64, old_id: u64) !void {
        try self.appendRecord(.replace_child, id32(parent_id), id32(new_id), id32(old_id), 0, 0);
    }

    pub fn clearChildren(self: *DomCmdBuffer, parent_id: u64) !void {
        try self.appendRecord(.clear_children, id32(parent_id), 0, 0, 0, 0);
    }
};

/// Encode into the active buffer, or flush a one-off buffer right away. A one-off
/// owns copies of its strings: callers may free theirs before JS reads them.
fn emit(comptime method: []const u8, args: anytype) void {
    const encode = @field(DomCmdBuffer, method);
    if (active_buf) |buf| {
        @call(.auto, encode, .{buf} ++ args) catch {};
        return;
    }
    var tmp = DomCmdBuffer.init(std.heap.wasm_allocator);
    defer tmp.deinit();
    var owned = args;
    inline for (0..owned.len) |i| {
        if (@TypeOf(owned[i]) == []const u8) owned[i] = tmp.dupe(owned[i]) catch return;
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

pub fn hydrateInsert(vnode_id: u64, end_comment_ref: u32) void {
    emit("hydrateInsert", .{ vnode_id, end_comment_ref });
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
