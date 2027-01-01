pub const VTree = @This();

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
            .@"fn" => |comp_fn| comp_fn.key,
            else => null,
        };
    }

    /// Key for list identity: prefer unresolved `@"fn".key` (or host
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
            .@"fn" => |comp_fn| {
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

/// Where an insert right after a vnode lands in the DOM.
pub const After = union(enum) {
    before: u64,
    /// Nothing follows within the enclosing DOM element.
    append,
    /// A fragment ran out: keep looking after it.
    open,
};

/// What follows `target` in the DOM, climbing out of enclosing fragments.
/// Null: `target` is not under `node`.
pub fn domNodeAfter(node: *const VNode, target: u64) ?After {
    for (node.children.items, 0..) |child, i| {
        if (child.id != target) {
            const after = domNodeAfter(child, target) orelse continue;
            if (after != .open) return after;
        }
        if (firstDomNodeIdFrom(node.children.items[i + 1 ..])) |id| return .{ .before = id };
        const fragment = node.component == .element and node.component.element.tag == .fragment;
        return if (fragment) .open else .append;
    }
    return null;
}

/// DOM changes from one diff. Slices live in the diff's scratch allocator; vnodes
/// handed over (`placement`, `replace`) belong to the tree's allocator.
pub const Patch = union(enum) {
    update: struct {
        vnode_id: u64,
        attributes: []const Attr,
        removed_attributes: []const []const u8,
        /// `on*`/action handlers were added or removed: re-register them with JS.
        handlers_changed: bool,
    },
    /// `reference_id` is the next sibling vnode; without one, `index` places it.
    placement: struct {
        vnode: *VNode,
        parent_id: u64,
        reference_id: ?u64,
        index: usize,
    },
    deletion: struct {
        vnode_id: u64,
        parent_id: u64,
    },
    replace: struct {
        old_vnode_id: u64,
        new_vnode: *VNode,
        parent_id: u64,
    },
    /// `reference_id` is the next sibling vnode (null: end of parent).
    move: struct {
        vnode_id: u64,
        parent_id: u64,
        reference_id: ?u64,
    },
    text: struct {
        vnode_id: u64,
        new_text: []const u8,
    },
    raw_html: struct {
        vnode_id: u64,
        html: []const u8,
    },
    /// Remove every child.
    clear: struct {
        vnode_id: u64,
    },

    pub const Attr = struct { name: []const u8, value: []const u8 };
};

pub const PatchType = std.meta.Tag(Patch);

vtree: *VNode,

pub var current_component_owner: []const u8 = "";

pub fn init(allocator: zx.Allocator, component: zx.Component) !VTree {
    return .{ .vtree = try VNode.createFromComponent(allocator, component, current_component_owner, 0) };
}

pub fn deinit(self: *VTree, allocator: zx.Allocator) void {
    self.vtree.deinit(allocator);
}

/// Diff the tree against `new_component`, updating it in place. `gpa` is the
/// tree's allocator; the patches live in `scratch` until the caller resets it.
pub fn diffWithComponent(self: *VTree, gpa: zx.Allocator, scratch: zx.Allocator, new_component: zx.Component) ![]const Patch {
    var d: Diff = .{ .gpa = gpa, .scratch = scratch };
    try d.node(self.vtree, new_component, null);
    return d.patches.items;
}

/// `diffWithComponent` for an unresolved root. Null when it became another type, which
/// takes a new tree.
pub fn update(self: *VTree, gpa: zx.Allocator, scratch: zx.Allocator, component: zx.Component) !?[]const Patch {
    const resolved = try resolveComponent(scratch, component, current_component_owner, 0);
    if (!areComponentsSameType(self.vtree.component, resolved)) return null;
    return try self.diffWithComponent(gpa, scratch, resolved);
}

const Diff = struct {
    gpa: zx.Allocator,
    scratch: zx.Allocator,
    patches: std.ArrayList(Patch) = .empty,

    fn emit(d: *Diff, patch: Patch) !void {
        try d.patches.append(d.scratch, patch);
    }

    fn create(d: *Diff, component: zx.Component, owner: []const u8, sibling_index: usize) !*VNode {
        return VNode.createFromComponent(d.gpa, component, owner, sibling_index);
    }

    fn node(d: *Diff, old_vnode: *VNode, new_component: zx.Component, parent: ?*VNode) anyerror!void {
        if (old_vnode.component == .@"fn" and new_component == .@"fn") {
            if (old_vnode.component.@"fn".data == new_component.@"fn".data) {
                old_vnode.component = new_component;
                return;
            }
        }

        const resolved = try resolveComponent(d.scratch, new_component, old_vnode.owner_component_id, 0);
        if (!areComponentsSameType(old_vnode.component, resolved)) {
            if (parent) |p| try d.emit(.{ .replace = .{
                .old_vnode_id = old_vnode.id,
                .new_vnode = try d.create(resolved, old_vnode.owner_component_id, 0),
                .parent_id = p.id,
            } });
            return;
        }

        switch (resolved) {
            .element => |new_element| {
                // Same type, so the old vnode is an element too.
                const old_element = old_vnode.component.element;
                if (unchanged(old_element, new_element)) {
                    old_vnode.component = resolved;
                    return;
                }
                try d.attributes(old_vnode.id, old_element.attributes orelse &.{}, new_element.attributes orelse &.{});
                // Repoint: the old component lives in the previous render's arena.
                old_vnode.component = resolved;

                if (new_element.escaping == .none) {
                    const new_raw = new_element.children orelse &.{};
                    for (old_vnode.children.items, 0..) |child, i| {
                        if (i < new_raw.len) child.component = new_raw[i];
                    }
                    const new_html = try concatRawText(d.scratch, new_element.children);
                    if (!std.mem.eql(u8, try concatRawText(d.scratch, old_element.children), new_html)) {
                        try d.emit(.{ .raw_html = .{ .vnode_id = old_vnode.id, .html = new_html } });
                    }
                    return;
                }
                try d.children(old_vnode, new_element.children orelse &.{});
            },
            .text => |new_text| {
                if (!std.mem.eql(u8, old_vnode.component.text, new_text)) {
                    try d.emit(.{ .text = .{ .vnode_id = old_vnode.id, .new_text = new_text } });
                }
                old_vnode.component = resolved;
            },
            .@"fn" => old_vnode.component = resolved,
            .none => {},
        }
    }

    fn attributes(d: *Diff, vnode_id: u64, old: []const zx.Element.Attribute, new: []const zx.Element.Attribute) !void {
        var updates: std.ArrayList(Patch.Attr) = .empty;
        var removed: std.ArrayList([]const u8) = .empty;
        var handlers_changed = false;

        const same_names = old.len == new.len and for (old, new) |o, n| {
            if (!std.mem.eql(u8, o.name, n.name)) break false;
        } else true;

        if (same_names) {
            // Same template: names line up, only values can differ.
            for (old, new) |o, n| {
                handlers_changed = handlers_changed or (o.handler == null) != (n.handler == null);
                if (isDomAttr(n.name) and !std.mem.eql(u8, o.value orelse "", n.value orelse "")) {
                    try updates.append(d.scratch, .{ .name = n.name, .value = n.value orelse "" });
                }
            }
        } else {
            for (old) |o| {
                handlers_changed = handlers_changed or o.handler != null;
                if (isDomAttr(o.name) and findAttrValue(new, o.name) == null) try removed.append(d.scratch, o.name);
            }
            for (new) |n| {
                handlers_changed = handlers_changed or n.handler != null;
                if (!isDomAttr(n.name)) continue;
                const prev = findAttrValue(old, n.name);
                if (prev == null or !std.mem.eql(u8, prev.?, n.value orelse "")) {
                    try updates.append(d.scratch, .{ .name = n.name, .value = n.value orelse "" });
                }
            }
        }

        if (updates.items.len == 0 and removed.items.len == 0 and !handlers_changed) return;
        try d.emit(.{ .update = .{
            .vnode_id = vnode_id,
            .attributes = updates.items,
            .removed_attributes = removed.items,
            .handlers_changed = handlers_changed,
        } });
    }

    fn children(d: *Diff, parent: *VNode, new_children: []const zx.Component) !void {
        const old_children = parent.children.items;
        const owner = parent.owner_component_id;

        // Pass 1: sync the common prefix while keys match.
        var i: usize = 0;
        while (i < old_children.len and i < new_children.len) : (i += 1) {
            const old_child = old_children[i];
            const unresolved = new_children[i];
            const resolved = try resolveComponent(d.scratch, unresolved, owner, i);
            const key = VNode.listKey(unresolved, resolved);
            if (!keyEql(old_child.key, key)) break;

            if (areComponentsSameType(old_child.component, resolved)) {
                try d.node(old_child, resolved, parent);
                // Repoint: the old key lives in the previous render's arena.
                old_child.key = key;
            } else if (isFragment(old_child.component) or isFragment(resolved)) {
                // Fragments have no DOM node to REPLACE.
                try d.emit(.{ .deletion = .{ .vnode_id = old_child.id, .parent_id = parent.id } });
                try d.emit(.{ .placement = .{
                    .vnode = try d.create(unresolved, owner, i),
                    .parent_id = parent.id,
                    .reference_id = null,
                    .index = i,
                } });
            } else {
                try d.emit(.{ .replace = .{
                    .old_vnode_id = old_child.id,
                    .new_vnode = try d.create(unresolved, owner, i),
                    .parent_id = parent.id,
                } });
            }
        }

        // New children exhausted → delete remaining old.
        if (i == new_children.len) {
            if (i == old_children.len) return;
            // Everything goes: one clear instead of a removal per child.
            if (i == 0) return d.emit(.{ .clear = .{ .vnode_id = parent.id } });
            // Last first, so each removal is at the end of the parent's children.
            var j = old_children.len;
            while (j > i) {
                j -= 1;
                try d.emit(.{ .deletion = .{ .vnode_id = old_children[j].id, .parent_id = parent.id } });
            }
            return;
        }

        // Old children exhausted → insert remaining new.
        if (i == old_children.len) {
            for (new_children[i..], i..) |unresolved, ni| {
                try d.emit(.{ .placement = .{
                    .vnode = try d.create(unresolved, owner, ni),
                    .parent_id = parent.id,
                    .reference_id = null,
                    .index = ni,
                } });
            }
            return;
        }

        // Pass 2: match the rest by key; keyless children match the old child at the same index.
        var key_map: std.StringHashMapUnmanaged(usize) = .empty;
        try key_map.ensureTotalCapacity(d.scratch, @intCast(old_children.len - i));
        for (old_children[i..], i..) |old_child, oi| {
            if (old_child.key) |k| key_map.putAssumeCapacity(k, oi);
        }

        const slots = try d.scratch.alloc(Slot, new_children.len - i);
        var used = try std.DynamicBitSetUnmanaged.initEmpty(d.scratch, old_children.len - i);

        for (new_children[i..], slots, i..) |unresolved, *slot, ni| {
            const resolved = try resolveComponent(d.scratch, unresolved, owner, ni);
            const key = VNode.listKey(unresolved, resolved);
            const match: ?usize = if (key) |k|
                key_map.get(k)
            else if (ni < old_children.len and old_children[ni].key == null) ni else null;

            slot.* = reuse: {
                const oi = match orelse break :reuse .{ .insert = try d.create(unresolved, owner, ni) };
                const old_child = old_children[oi];
                used.set(oi - i);
                if (!areComponentsSameType(old_child.component, resolved)) {
                    try d.emit(.{ .deletion = .{ .vnode_id = old_child.id, .parent_id = parent.id } });
                    break :reuse .{ .insert = try d.create(unresolved, owner, ni) };
                }
                try d.node(old_child, resolved, parent);
                old_child.key = key;
                break :reuse .{ .reuse = oi };
            };
        }

        var unused = used.iterator(.{ .kind = .unset, .direction = .reverse });
        while (unused.next()) |offset| {
            try d.emit(.{ .deletion = .{ .vnode_id = old_children[i + offset].id, .parent_id = parent.id } });
        }

        var stable = try longestIncreasingRun(d.scratch, slots);

        var ref: ?u64 = null;
        var k = slots.len;
        while (k > 0) {
            k -= 1;
            switch (slots[k]) {
                .insert => |vnode| {
                    try d.emit(.{ .placement = .{
                        .vnode = vnode,
                        .parent_id = parent.id,
                        .reference_id = ref,
                        .index = i + k,
                    } });
                    ref = vnode.id;
                },
                .reuse => |oi| {
                    const id = old_children[oi].id;
                    if (!stable.isSet(k)) try d.emit(.{ .move = .{
                        .vnode_id = id,
                        .parent_id = parent.id,
                        .reference_id = ref,
                    } });
                    ref = id;
                },
            }
        }
    }
};

pub fn areComponentsSameType(old: zx.Component, new: zx.Component) bool {
    return switch (old) {
        .none => new == .none,
        .text => new == .text,
        .@"fn" => new == .@"fn",
        .element => |old_elem| switch (new) {
            .element => |new_elem| old_elem.tag == new_elem.tag and
                (old_elem.tag != .custom or std.mem.eql(u8, old_elem.tagName(), new_elem.tagName())),
            else => false,
        },
    };
}

/// Call through component functions down to a host component (or a client island).
pub fn resolveComponent(allocator: zx.Allocator, component: zx.Component, owner_component_id: []const u8, sibling_index: usize) !zx.Component {
    var curr = component;
    while (curr == .@"fn") {
        const comp_fn = curr.@"fn";
        // Client islands are hydration boundaries, do not call through.
        if (comp_fn.isIsland()) return curr;
        // The id only has to outlive the call: anything keeping it copies it.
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

// Static subtrees are immutable comptime data: the same slices mean nothing below changed.
fn unchanged(a: zx.Element, b: zx.Element) bool {
    return a.static and b.static and a.tag == b.tag and a.custom_tag == b.custom_tag and
        a.escaping == b.escaping and same(a.children, b.children) and same(a.attributes, b.attributes);
}

fn same(a: anytype, b: @TypeOf(a)) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x.ptr == y.ptr and x.len == y.len;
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

/// Stable instance id for nested `zx.Hooks` (`hooks.state`, `hooks.bind`):
/// `owner/c<id>:<key>`, falling back to the sibling index without a key.
fn writeOwnerId(w: *std.Io.Writer, comp_fn: *const zx.Component.Fn, owner: []const u8, sibling_index: usize) std.Io.Writer.Error!void {
    if (owner.len > 0) try w.print("{s}/", .{owner});
    try w.print("c{x:0>8}:", .{comp_fn.id.short()});
    if (comp_fn.key) |key| try w.writeAll(key) else try w.print("{d}", .{sibling_index});
}

fn ownerIdAlloc(allocator: zx.Allocator, comp_fn: *const zx.Component.Fn, owner: []const u8, sibling_index: usize) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    errdefer aw.deinit();
    writeOwnerId(&aw.writer, comp_fn, owner, sibling_index) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}
