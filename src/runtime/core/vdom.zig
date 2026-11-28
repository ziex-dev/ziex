pub const VDOMTree = @This();

const zx = @import("../../root.zig");
const std = @import("std");

var next_velement_id: u64 = 0;

pub const VNode = struct {
    id: u64,
    component: zx.Component,
    children: std.ArrayList(*VNode),
    key: ?[]const u8 = null,
    owner_component_id: []const u8 = "",
    owns_owner_component_id: bool = false,

    pub const Id = u64;

    fn nextId() u64 {
        const id = next_velement_id;
        next_velement_id += 1;
        return id;
    }

    /// Host `key` attribute, or a component call's `key`.
    fn extractKey(component: zx.Component) ?[]const u8 {
        return switch (component) {
            .element => |element| findAttrValue(element.attributes orelse &.{}, "key"),
            .component_fn => |comp_fn| comp_fn.key,
            else => null,
        };
    }

    /// Key for list identity: prefer unresolved `component_fn.key` (or host
    /// `key` attr) over the resolved host, which usually has no key.
    fn listKey(unresolved: zx.Component, resolved: zx.Component) ?[]const u8 {
        return extractKey(unresolved) orelse extractKey(resolved);
    }

    fn createFromComponent(
        allocator: zx.Allocator,
        component: zx.Component,
        owner_component_id: []const u8,
        sibling_index: usize,
    ) anyerror!*VNode {
        const self = try allocator.create(VNode);
        errdefer allocator.destroy(self);

        self.* = VNode{
            .id = nextId(),
            .component = component,
            .children = .empty,
            .key = null,
            .owner_component_id = owner_component_id,
            .owns_owner_component_id = false,
        };

        switch (component) {
            .none => {},
            .element => |element| {
                self.key = extractKey(component);
                if (element.children) |children| {
                    try self.children.ensureTotalCapacity(allocator, children.len);
                    for (children, 0..) |child, child_index| {
                        const child_vnode = try createFromComponent(allocator, child, owner_component_id, child_index);
                        self.children.appendAssumeCapacity(child_vnode);
                    }
                }
            },
            .text => {},
            .component_fn => |comp_fn| {
                // Client islands stay as leaves (SSR/hydration boundary).
                if (comp_fn.isIsland()) {
                    self.key = comp_fn.key;
                    return self;
                }
                const next_owner_component_id = try ownerIdAlloc(allocator, comp_fn, owner_component_id, sibling_index);
                errdefer allocator.free(next_owner_component_id);
                const instance_key = comp_fn.key;
                const resolved = try resolveComponent(allocator, component, owner_component_id, sibling_index);
                // Build the resolved tree before freeing the placeholder so errdefer
                // can still destroy `self` if createFromComponent fails.
                const vnode = try createFromComponent(allocator, resolved, next_owner_component_id, 0);
                allocator.destroy(self);
                // Keep list identity on the host vnode so reconcile can match by key.
                if (instance_key) |k| vnode.key = k;
                // Nested expansions allocate their own id (copying our prefix); free ours.
                // Otherwise this host vnode borrows `next_owner_component_id` and owns it.
                if (vnode.owner_component_id.ptr == next_owner_component_id.ptr) {
                    vnode.owns_owner_component_id = true;
                } else {
                    allocator.free(next_owner_component_id);
                }
                return vnode;
            },
        }
        return self;
    }

    pub fn deinit(self: *VNode, allocator: zx.Allocator) void {
        for (self.children.items) |child| {
            child.deinit(allocator);
        }
        self.children.deinit(allocator);
        if (self.owns_owner_component_id) {
            allocator.free(self.owner_component_id);
        }
        allocator.destroy(self);
    }
};

pub const VElement = VNode;

// Fragments have no DOM node of their own, so they resolve to their first descendant's.
pub fn firstDomNodeId(vnode: *const VNode) ?u64 {
    switch (vnode.component) {
        .element => |elem| {
            if (elem.tag != .fragment) return vnode.id;
            return firstDomNodeIdFrom(vnode.children.items);
        },
        .text => return vnode.id,
        else => return null,
    }
}

// Empty fragments (a false `{if}`) are skipped so an insert lands before whatever
// follows them instead of falling through to `appendChild`.
pub fn firstDomNodeIdFrom(siblings: []const *VNode) ?u64 {
    for (siblings) |sibling| {
        if (firstDomNodeId(sibling)) |id| return id;
    }
    return null;
}

pub const PatchType = enum {
    UPDATE,
    PLACEMENT,
    DELETION,
    REPLACE,
    MOVE,
    TEXT,
    RAW_HTML,
    CLEAR,
};

pub const PatchData = union(PatchType) {
    UPDATE: struct {
        vnode_id: u64,
        attributes: std.StringHashMap([]const u8),
        removed_attributes: std.ArrayList([]const u8),
    },
    /// `reference_id` is the next sibling vnode; without one, `index` places it.
    PLACEMENT: struct {
        vnode: *VNode,
        parent_id: u64,
        reference_id: ?u64,
        index: usize,
    },
    DELETION: struct {
        vnode_id: u64,
        parent_id: u64,
    },
    REPLACE: struct {
        old_vnode_id: u64,
        new_vnode: *VNode,
        parent_id: u64,
    },
    /// `reference_id` is the next sibling vnode (null: end of parent).
    MOVE: struct {
        vnode_id: u64,
        parent_id: u64,
        reference_id: ?u64,
    },
    TEXT: struct {
        vnode_id: u64,
        new_text: []const u8,
    },
    RAW_HTML: struct {
        vnode_id: u64,
        html: []const u8,
    },
    /// Remove every child.
    CLEAR: struct {
        vnode_id: u64,
    },
};

pub const Patch = struct {
    type: PatchType,
    data: PatchData,
};

pub const DiffError = error{
    OutOfMemory,
    CannotAppendToTextNode,
};

vtree: *VNode,

pub var current_component_owner: []const u8 = "";

pub fn init(allocator: zx.Allocator, component: zx.Component) VDOMTree {
    const root_vnode = VNode.createFromComponent(allocator, component, current_component_owner, 0) catch @panic("Error creating root VNode");
    return VDOMTree{ .vtree = root_vnode };
}

pub fn diff(
    allocator: zx.Allocator,
    old_vnode: *VNode,
    new_component: zx.Component,
    parent: ?*VNode,
    patches: *std.ArrayList(Patch),
) anyerror!void {
    if (old_vnode.component == .component_fn and new_component == .component_fn) {
        if (old_vnode.component.component_fn.data == new_component.component_fn.data) {
            old_vnode.component = new_component;
            return;
        }
    }

    const resolved_component = try resolveComponent(allocator, new_component, old_vnode.owner_component_id, 0);

    if (!areComponentsSameType(old_vnode.component, resolved_component)) {
        if (parent) |p| try patches.append(allocator, makePatch(.REPLACE, .{
            .old_vnode_id = old_vnode.id,
            .new_vnode = try VNode.createFromComponent(allocator, resolved_component, old_vnode.owner_component_id, 0),
            .parent_id = p.id,
        }));
        return;
    }

    switch (resolved_component) {
        .element => |new_element| {
            // Same type, so the old vnode is an element too.
            const old_element = old_vnode.component.element;
            try diffAttributes(allocator, old_vnode.id, old_element.attributes orelse &.{}, new_element.attributes orelse &.{}, patches);

            if (new_element.escaping == .none) {
                const old_html = try concatRawText(allocator, old_element.children);
                const new_html = try concatRawText(allocator, new_element.children);
                old_vnode.component = resolved_component;
                const new_raw = new_element.children orelse &.{};
                for (old_vnode.children.items, 0..) |child, i| {
                    if (i < new_raw.len) child.component = new_raw[i];
                }
                if (!std.mem.eql(u8, old_html, new_html)) {
                    try patches.append(allocator, .{ .type = .RAW_HTML, .data = .{ .RAW_HTML = .{
                        .vnode_id = old_vnode.id,
                        .html = new_html,
                    } } });
                }
                return;
            }

            old_vnode.component = resolved_component;
            try reconcileChildren(allocator, old_vnode, new_element.children orelse &.{}, patches);
        },
        .text => |new_text| {
            if (!std.mem.eql(u8, old_vnode.component.text, new_text)) {
                try patches.append(allocator, makePatch(.TEXT, .{ .vnode_id = old_vnode.id, .new_text = new_text }));
            }
            // Always repoint: the old slice lives in the previous render's arena.
            old_vnode.component = resolved_component;
        },
        .component_fn => old_vnode.component = resolved_component,
        else => {},
    }
}

pub fn areComponentsSameType(old: zx.Component, new: zx.Component) bool {
    switch (old) {
        .none => return new == .none,
        .element => |old_elem| switch (new) {
            .element => |new_elem| {
                if (old_elem.tag != new_elem.tag) return false;
                if (old_elem.tag == .custom) {
                    const a = old_elem.custom_tag orelse "";
                    const b = new_elem.custom_tag orelse "";
                    return std.mem.eql(u8, a, b);
                }
                return true;
            },
            else => return false,
        },
        .text => switch (new) {
            .text => return true,
            else => return false,
        },
        .component_fn => switch (new) {
            .component_fn => return true,
            else => return false,
        },
    }
}

pub fn diffWithComponent(
    self: *VDOMTree,
    allocator: zx.Allocator,
    new_component: zx.Component,
) !std.ArrayList(Patch) {
    var patches = std.ArrayList(Patch).empty;
    try diff(allocator, self.vtree, new_component, null, &patches);
    return patches;
}

pub fn deinit(self: *VDOMTree, allocator: zx.Allocator) void {
    self.vtree.deinit(allocator);
}

pub fn resolveComponent(allocator: zx.Allocator, component: zx.Component, owner_component_id: []const u8, sibling_index: usize) !zx.Component {
    var curr = component;
    while (curr == .component_fn) {
        const comp_fn = curr.component_fn;
        // Client islands are hydration boundaries, do not call through.
        if (comp_fn.isIsland()) return curr;
        // The id only has to outlive the call: anything keeping it dupes it.
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        if (writeOwnerId(&w, comp_fn, owner_component_id, sibling_index)) {
            curr = try comp_fn.callOwned(w.buffered());
        } else |_| {
            const id = try ownerIdAlloc(allocator, comp_fn, owner_component_id, sibling_index);
            defer allocator.free(id);
            curr = try comp_fn.callOwned(id);
        }
    }
    return curr;
}

fn concatRawText(allocator: zx.Allocator, children: ?[]const zx.Component) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    for (children orelse &.{}) |child| {
        if (child == .text) try aw.writer.writeAll(child.text);
    }
    return aw.written();
}

fn isFragment(component: zx.Component) bool {
    return component == .element and component.element.tag == .fragment;
}

fn makePatch(comptime tag: PatchType, payload: @FieldType(PatchData, @tagName(tag))) Patch {
    return .{ .type = tag, .data = @unionInit(PatchData, @tagName(tag), payload) };
}

fn keyEql(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

fn findAttrValue(attrs: []const zx.Element.Attribute, name: []const u8) ?[]const u8 {
    for (attrs) |attr| {
        if (std.mem.eql(u8, attr.name, name)) return attr.value orelse "";
    }
    return null;
}

/// `key` is vdom-only and `on*` are event handlers; neither is a DOM attribute.
fn isDomAttr(name: []const u8) bool {
    return !std.mem.eql(u8, name, "key") and !std.mem.startsWith(u8, name, "on");
}

fn diffAttributes(
    allocator: zx.Allocator,
    vnode_id: u64,
    old: []const zx.Element.Attribute,
    new: []const zx.Element.Attribute,
    patches: *std.ArrayList(Patch),
) !void {
    var updates = std.StringHashMap([]const u8).init(allocator);
    errdefer updates.deinit();
    var removed = std.ArrayList([]const u8).empty;
    errdefer removed.deinit(allocator);

    const same_names = old.len == new.len and for (old, new) |o, n| {
        if (!std.mem.eql(u8, o.name, n.name)) break false;
    } else true;

    if (same_names) {
        // Same template: names line up, only values can differ.
        for (old, new) |o, n| {
            if (isDomAttr(n.name) and !std.mem.eql(u8, o.value orelse "", n.value orelse "")) {
                try updates.put(n.name, n.value orelse "");
            }
        }
    } else {
        for (old) |o| {
            if (isDomAttr(o.name) and findAttrValue(new, o.name) == null) try removed.append(allocator, o.name);
        }
        for (new) |n| {
            if (!isDomAttr(n.name)) continue;
            const prev = findAttrValue(old, n.name);
            if (prev == null or !std.mem.eql(u8, prev.?, n.value orelse "")) try updates.put(n.name, n.value orelse "");
        }
    }

    if (updates.count() == 0 and removed.items.len == 0) return;
    try patches.append(allocator, makePatch(.UPDATE, .{
        .vnode_id = vnode_id,
        .attributes = updates,
        .removed_attributes = removed,
    }));
}

/// Reconcile children of a parent vnode. Mirrors React's reconcileChildrenArray.
///
/// React's algorithm (from ReactChildFiber.js):
///   Pass 1: advance through old+new in lockstep while keys match.
///             Stops on first key mismatch (not type mismatch).
///             Same key + different type → delete old, insert new in-place (REPLACE).
///   Exit early if new or old children are exhausted after pass 1.
///   Pass 2: build key→old-index map (keyless children use their
///             absolute index as implicit key, per mapRemainingChildren).
///             Iterate remaining new children; for each, look up old by key/index,
///             no match → PLACEMENT. Delete every old child not reused.
///             Unlike React's lastPlacedIndex, reused children on a longest increasing
///             run of old indices stay put and only the rest MOVE (as in Vue/Inferno),
///             so swapping two rows is 2 moves rather than every row in between.
///   Backward pass - emit PLACEMENT/MOVE back-to-front so each reference_id names
///             the next sibling, which is already in its final place.
fn reconcileChildren(
    allocator: zx.Allocator,
    parent: *VNode,
    new_children: []const zx.Component,
    patches: *std.ArrayList(Patch),
) !void {
    const old_children = parent.children.items;
    const owner = parent.owner_component_id;

    // Pass 1: sync the common prefix while keys match.
    var i: usize = 0;
    while (i < old_children.len and i < new_children.len) : (i += 1) {
        const old_child = old_children[i];
        const unresolved = new_children[i];
        const resolved = try resolveComponent(allocator, unresolved, owner, i);
        const key = VNode.listKey(unresolved, resolved);
        if (!keyEql(old_child.key, key)) break;

        if (areComponentsSameType(old_child.component, resolved)) {
            try diff(allocator, old_child, resolved, parent, patches);
            // Repoint: the old key lives in the previous render's arena.
            old_child.key = key;
        } else if (isFragment(old_child.component) or isFragment(resolved)) {
            // Fragments have no DOM node to REPLACE.
            try patches.append(allocator, makePatch(.DELETION, .{ .vnode_id = old_child.id, .parent_id = parent.id }));
            try patches.append(allocator, makePatch(.PLACEMENT, .{
                .vnode = try VNode.createFromComponent(allocator, unresolved, owner, i),
                .parent_id = parent.id,
                .reference_id = null,
                .index = i,
            }));
        } else {
            try patches.append(allocator, makePatch(.REPLACE, .{
                .old_vnode_id = old_child.id,
                .new_vnode = try VNode.createFromComponent(allocator, unresolved, owner, i),
                .parent_id = parent.id,
            }));
        }
    }

    // New children exhausted → delete remaining old.
    if (i == new_children.len) {
        if (i == old_children.len) return;
        // Everything goes: one clear instead of a removal per child.
        if (i == 0) return patches.append(allocator, makePatch(.CLEAR, .{ .vnode_id = parent.id }));
        // Last first, so each removal is at the end of the parent's children.
        var j = old_children.len;
        while (j > i) {
            j -= 1;
            try patches.append(allocator, makePatch(.DELETION, .{ .vnode_id = old_children[j].id, .parent_id = parent.id }));
        }
        return;
    }

    // Old children exhausted → insert remaining new.
    if (i == old_children.len) {
        for (new_children[i..], i..) |unresolved, ni| {
            try patches.append(allocator, makePatch(.PLACEMENT, .{
                .vnode = try VNode.createFromComponent(allocator, unresolved, owner, ni),
                .parent_id = parent.id,
                .reference_id = null,
                .index = ni,
            }));
        }
        return;
    }

    // Pass 2: match the rest by key; keyless children match the old child at the same index.
    var key_map = std.StringHashMap(usize).init(allocator);
    defer key_map.deinit();
    try key_map.ensureTotalCapacity(@intCast(old_children.len - i));
    for (old_children[i..], i..) |old_child, oi| {
        if (old_child.key) |k| key_map.putAssumeCapacity(k, oi);
    }

    const slots = try allocator.alloc(Slot, new_children.len - i);
    defer allocator.free(slots);
    var used = try std.DynamicBitSetUnmanaged.initEmpty(allocator, old_children.len - i);
    defer used.deinit(allocator);

    for (new_children[i..], slots, i..) |unresolved, *slot, ni| {
        const resolved = try resolveComponent(allocator, unresolved, owner, ni);
        const key = VNode.listKey(unresolved, resolved);
        const match: ?usize = if (key) |k|
            key_map.get(k)
        else if (ni < old_children.len and old_children[ni].key == null) ni else null;

        slot.* = reuse: {
            const oi = match orelse break :reuse .{ .insert = try VNode.createFromComponent(allocator, unresolved, owner, ni) };
            const old_child = old_children[oi];
            used.set(oi - i);
            if (!areComponentsSameType(old_child.component, resolved)) {
                try patches.append(allocator, makePatch(.DELETION, .{ .vnode_id = old_child.id, .parent_id = parent.id }));
                break :reuse .{ .insert = try VNode.createFromComponent(allocator, unresolved, owner, ni) };
            }
            try diff(allocator, old_child, resolved, parent, patches);
            old_child.key = key;
            break :reuse .{ .reuse = oi };
        };
    }

    var unused = used.iterator(.{ .kind = .unset, .direction = .reverse });
    while (unused.next()) |offset| {
        try patches.append(allocator, makePatch(.DELETION, .{ .vnode_id = old_children[i + offset].id, .parent_id = parent.id }));
    }

    var stable = try longestIncreasingRun(allocator, slots);
    defer stable.deinit(allocator);

    var ref: ?u64 = null;
    var k = slots.len;
    while (k > 0) {
        k -= 1;
        switch (slots[k]) {
            .insert => |vnode| {
                try patches.append(allocator, makePatch(.PLACEMENT, .{
                    .vnode = vnode,
                    .parent_id = parent.id,
                    .reference_id = ref,
                    .index = i + k,
                }));
                ref = vnode.id;
            },
            .reuse => |oi| {
                const id = old_children[oi].id;
                if (!stable.isSet(k)) try patches.append(allocator, makePatch(.MOVE, .{
                    .vnode_id = id,
                    .parent_id = parent.id,
                    .reference_id = ref,
                }));
                ref = id;
            },
        }
    }
}

const Slot = union(enum) {
    insert: *VNode,
    /// Index of the matched old child.
    reuse: usize,
};

/// Marks the reused slots on a longest run of increasing old indices: they keep
/// their relative order, so everything else can move around them.
fn longestIncreasingRun(allocator: zx.Allocator, slots: []const Slot) !std.DynamicBitSetUnmanaged {
    var stable = try std.DynamicBitSetUnmanaged.initEmpty(allocator, slots.len);
    errdefer stable.deinit(allocator);
    // tails[n] ends the best run of length n + 1; prev links each slot to the one before it.
    const tails = try allocator.alloc(usize, slots.len);
    defer allocator.free(tails);
    const prev = try allocator.alloc(usize, slots.len);
    defer allocator.free(prev);

    var len: usize = 0;
    for (slots, 0..) |slot, si| {
        if (slot != .reuse) continue;
        var lo: usize = 0;
        var hi = len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (slots[tails[mid]].reuse < slot.reuse) lo = mid + 1 else hi = mid;
        }
        if (lo > 0) prev[si] = tails[lo - 1];
        tails[lo] = si;
        if (lo == len) len += 1;
    }

    var si = if (len > 0) tails[len - 1] else return stable;
    for (0..len) |n| {
        stable.set(si);
        if (n + 1 < len) si = prev[si];
    }
    return stable;
}

/// Stable instance id for nested `ComponentCtx` / `ctx.state` / `ctx.bind`:
/// `owner/c<id>:<key>`, falling back to the sibling index without a key.
fn writeOwnerId(w: *std.Io.Writer, comp_fn: zx.Component.ComponentFn, owner: []const u8, sibling_index: usize) std.Io.Writer.Error!void {
    if (owner.len > 0) try w.print("{s}/", .{owner});
    try w.print("c{x:0>8}:", .{comp_fn.id.short()});
    if (comp_fn.key) |key| try w.writeAll(key) else try w.print("{d}", .{sibling_index});
}

fn ownerIdAlloc(allocator: zx.Allocator, comp_fn: zx.Component.ComponentFn, owner: []const u8, sibling_index: usize) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    errdefer aw.deinit();
    writeOwnerId(&aw.writer, comp_fn, owner, sibling_index) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}
