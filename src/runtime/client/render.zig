const std = @import("std");
const app_opts = @import("app_opts");

const zx = @import("../../root.zig");
const html_util = @import("../../util/html.zig");
const vdom = @import("../core/vdom.zig");
const dom_cmd = @import("dom_cmd.zig");
const ext = @import("window/extern.zig");
const window = @import("window.zig");

const reactivity = @import("reactivity.zig");

const is_wasm = window.is_wasm;

pub const RenderOptions = struct {
    base_path: ?[]const u8 = base_path,
    /// Append created nodes here (fragment children have no DOM parent of their own).
    dom_parent_id: ?u64 = null,
};

pub const VDOMTree = vdom;
pub const VNode = vdom.VNode;
pub const VElement = vdom.VElement;
pub const PatchType = vdom.PatchType;
pub const PatchData = vdom.PatchData;
pub const Patch = vdom.Patch;
pub const DiffError = vdom.DiffError;
pub const areComponentsSameType = vdom.areComponentsSameType;
/// Base path for the application, read from build options at comptime.
pub const base_path: ?[]const u8 = app_opts.app_base_path;

/// Apply a list of patches to the live DOM and keep each parent's vnode children
/// in step. PLACEMENT/MOVE land before their `reference_id` sibling, which the
/// back-to-front patch order has already put in its final place.
pub fn applyPatches(
    allocator: zx.Allocator,
    client: anytype, // *Client
    patches: std.ArrayList(Patch),
    options: RenderOptions,
) !void {
    dom_parent_cache = null;
    defer dom_parent_cache = null;
    for (patches.items) |patch| switch (patch.data) {
        .UPDATE => |data| {
            var attr_iter = data.attributes.iterator();
            while (attr_iter.next()) |entry| setAttrOrProp(data.vnode_id, entry.key_ptr.*, entry.value_ptr.*);
            for (data.removed_attributes.items) |name| {
                dom_cmd.removeAttr(data.vnode_id, name);
                // Reset the live property too (e.g. unchecking a checkbox).
                if (isDomProperty(name)) dom_cmd.setProp(data.vnode_id, name, "false");
            }
        },
        .TEXT => |data| dom_cmd.setNodeValue(data.vnode_id, data.new_text),
        .RAW_HTML => |data| dom_cmd.setInnerHtml(data.vnode_id, data.html),
        .CLEAR => |data| {
            const parent = client.getVElementById(data.vnode_id) orelse continue;
            // A `{for}` list is a fragment, usually all its DOM parent holds.
            const exclusive = if (isFragment(parent.component)) exclusiveDomParent(client, parent.id) else parent.id;
            if (exclusive) |id| {
                dom_cmd.clearChildren(id);
            } else {
                const dom_parent_id = resolveDomParentId(client, parent.id);
                for (parent.children.items) |child| removeDomRoots(child, dom_parent_id);
            }
            // JS drops the removed nodes' handlers itself.
            for (parent.children.items) |child| {
                client.unregisterVElement(child, false);
                child.deinit(allocator);
            }
            parent.children.clearRetainingCapacity();
        },
        .PLACEMENT => |data| {
            const parent = client.getVElementById(data.parent_id) orelse continue;
            const index = if (data.reference_id) |ref|
                indexOfChild(parent, ref) orelse parent.children.items.len
            else
                @min(data.index, parent.children.items.len);
            _ = try createPlatformNodes(allocator, data.vnode, client, .{ .base_path = options.base_path });
            insertDomRoots(data.vnode, resolveDomParentId(client, data.parent_id), insertReference(client, parent, index));
            try parent.children.insert(allocator, index, data.vnode);
        },
        .MOVE => |data| {
            const parent = client.getVElementById(data.parent_id) orelse continue;
            const from = indexOfChild(parent, data.vnode_id) orelse continue;
            const moved = parent.children.orderedRemove(from);
            const index = if (data.reference_id) |ref| indexOfChild(parent, ref) orelse parent.children.items.len else parent.children.items.len;
            insertDomRoots(moved, resolveDomParentId(client, data.parent_id), insertReference(client, parent, index));
            try parent.children.insert(allocator, index, moved);
        },
        .DELETION => |data| {
            const parent = client.getVElementById(data.parent_id) orelse continue;
            const index = indexOfChild(parent, data.vnode_id) orelse continue;
            const vnode = parent.children.orderedRemove(index);
            removeDomRoots(vnode, resolveDomParentId(client, data.parent_id));
            client.unregisterVElement(vnode, false);
            vnode.deinit(allocator);
        },
        .REPLACE => |data| {
            const parent = client.getVElementById(data.parent_id) orelse continue;
            const index = indexOfChild(parent, data.old_vnode_id) orelse continue;
            const old = parent.children.items[index];
            const dom_parent_id = resolveDomParentId(client, data.parent_id);
            _ = try createPlatformNodes(allocator, data.new_vnode, client, options);
            if (!isFragment(old.component) and !isFragment(data.new_vnode.component)) {
                dom_cmd.replaceChild(dom_parent_id, data.new_vnode.id, old.id);
            } else {
                insertDomRoots(data.new_vnode, dom_parent_id, vdom.firstDomNodeId(old) orelse insertReference(client, parent, index + 1));
                removeDomRoots(old, dom_parent_id);
            }
            client.unregisterVElement(old, false);
            old.deinit(allocator);
            parent.children.items[index] = data.new_vnode;
        },
    };
}

fn isFragment(component: zx.Component) bool {
    return component == .element and component.element.tag == .fragment;
}

/// Searches from the end: deletions arrive last-first and moves target the tail.
fn indexOfChild(parent: *const VNode, id: u64) ?usize {
    var i = parent.children.items.len;
    while (i > 0) {
        i -= 1;
        if (parent.children.items[i].id == id) return i;
    }
    return null;
}

/// DOM node a child placed at `index` of `parent` goes before; null appends.
fn insertReference(client: anytype, parent: *const VNode, index: usize) ?u64 {
    if (vdom.firstDomNodeIdFrom(parent.children.items[@min(index, parent.children.items.len)..])) |id| return id;
    // Past a fragment's last child comes whatever follows the fragment.
    return if (isFragment(parent.component)) findFragmentInsertReference(client, parent.id) else null;
}

/// Fragments have no DOM node; their children's nodes sit directly in the DOM parent.
fn insertDomRoots(vnode: *const VNode, dom_parent_id: u64, ref_id: ?u64) void {
    if (isFragment(vnode.component)) {
        for (vnode.children.items) |child| insertDomRoots(child, dom_parent_id, ref_id);
    } else if (ref_id) |ref| {
        dom_cmd.insertBefore(dom_parent_id, vnode.id, ref);
    } else {
        dom_cmd.appendChild(dom_parent_id, vnode.id);
    }
}

fn removeDomRoots(vnode: *const VNode, dom_parent_id: u64) void {
    if (isFragment(vnode.component)) {
        for (vnode.children.items) |child| removeDomRoots(child, dom_parent_id);
    } else {
        dom_cmd.removeChild(dom_parent_id, vnode.id);
    }
}

/// Calls `f(ctx, id)` for each top-level DOM node of `vnode`, in order.
pub fn eachDomRoot(vnode: *const VNode, ctx: anytype, comptime f: fn (@TypeOf(ctx), u64) void) void {
    if (isFragment(vnode.component)) {
        for (vnode.children.items) |child| eachDomRoot(child, ctx, f);
    } else {
        f(ctx, vnode.id);
    }
}

/// Context stored on the heap so formActionCallback can find the form by vnode_id.
/// When `bound_states` is non-empty the submission is stateful: bound state values
/// are serialised, sent as `__$states`, and the response updates those states.
const FormActionCtx = struct {
    vnode_id: u64,
    action_id: u32 = 1,
    bound_states: []const zx.EventHandler.Bound = &.{},
    pending_state: ?*anyopaque = null,
    on_settle: ?*const fn (zx.ActionHandle.Outcome) void = null,
    reset_policy: zx.ActionHandle.Reset = .none,
};

/// Callback context for form action responses (state round-trip and/or settle).
const FormActionCallbackCtx = struct {
    vnode_id: u64,
    bound_states: []const zx.EventHandler.Bound,
    pending_state: ?*anyopaque = null,
    on_settle: ?*const fn (zx.ActionHandle.Outcome) void = null,
    reset_policy: zx.ActionHandle.Reset = .none,
};

fn pendingFromOpaque(ptr: *anyopaque) *reactivity.State(bool) {
    return @ptrCast(@alignCast(ptr));
}

/// Called when a form action response arrives; applies state updates and settle UX.
fn onFormActionResponse(ctx_ptr: *anyopaque, result: zx.http.Client.Error!zx.http.Client.Result) void {
    const cb_ctx: *FormActionCallbackCtx = @ptrCast(@alignCast(ctx_ptr));
    defer zx.allocator.destroy(cb_ctx);

    const outcome: zx.ActionHandle.Outcome = blk: {
        const resp = result catch break :blk .err;
        if (resp.status.class() != .success) break :blk .err;

        if (cb_ctx.bound_states.len > 0 and resp.body.len > 0) {
            const states = zx.util.zxon.parse([]const []const u8, zx.allocator, resp.body, .{}) catch break :blk .err;
            for (states, 0..) |state_json, i| {
                if (i >= cb_ctx.bound_states.len) break;
                const bs = cb_ctx.bound_states[i];
                bs.applyJson(bs.state_ptr, state_json);
            }
        }
        break :blk .ok;
    };

    if (cb_ctx.pending_state) |ps| {
        pendingFromOpaque(ps).set(false);
    }

    const should_reset = switch (cb_ctx.reset_policy) {
        .none => false,
        .on_success => outcome == .ok,
        .on_complete => true,
    };
    if (should_reset) {
        ext._formReset(cb_ctx.vnode_id);
    }

    if (cb_ctx.on_settle) |settle| {
        settle(outcome);
    }
}

/// onsubmit handler for form elements that carry an action handler.
/// Fire-and-forget when no states are bound and no settle UX is needed;
/// async round-trip otherwise (so pending / reset / on_settle can complete).
///
/// Important: do not re-render (disable controls) until after JS builds
/// `FormData` - disabled fields are omitted from multipart bodies.
fn formActionCallback(ctx: *anyopaque, event: zx.client.Event) void {
    if (!is_wasm) return;
    const form_ctx: *FormActionCtx = @ptrCast(@alignCast(ctx));
    event.preventDefault();

    if (form_ctx.pending_state) |ps| {
        const pending = pendingFromOpaque(ps);
        if (pending.get()) return;
        // Mark in-flight without scheduleRender so inputs stay enabled for FormData.
        pending.value = true;
    }

    const needs_settle = form_ctx.pending_state != null or
        form_ctx.on_settle != null or
        form_ctx.reset_policy != .none;

    if (form_ctx.bound_states.len == 0 and !needs_settle) {
        ext._submitFormAction(form_ctx.vnode_id, form_ctx.action_id);
        return;
    }

    // Serialise bound-state values → JSON array → __$states field (may be `[]`).
    const alloc = zx.allocator;
    var states_list = std.ArrayList([]const u8).empty;
    for (form_ctx.bound_states) |bs| {
        states_list.append(alloc, bs.getJson(alloc, bs.state_ptr)) catch {};
    }
    var aw = std.Io.Writer.Allocating.init(alloc);
    zx.util.zxon.serialize(states_list.items, &aw.writer, .{}) catch {};
    const states_json = aw.written();

    const cb_ctx = alloc.create(FormActionCallbackCtx) catch {
        if (form_ctx.pending_state) |ps| pendingFromOpaque(ps).set(false);
        return;
    };
    cb_ctx.* = .{
        .vnode_id = form_ctx.vnode_id,
        .bound_states = form_ctx.bound_states,
        .pending_state = form_ctx.pending_state,
        .on_settle = form_ctx.on_settle,
        .reset_policy = form_ctx.reset_policy,
    };

    const client_fetch = @import("fetch.zig");
    // On failure the callback has already run and released `cb_ctx`.
    const fetch_id = client_fetch.register(alloc, @ptrCast(cb_ctx), onFormActionResponse) orelse return;
    // FormData is built synchronously inside this extern while inputs are still enabled.
    ext._submitFormActionAsync(form_ctx.vnode_id, form_ctx.action_id, states_json.ptr, states_json.len, fetch_id);

    // Now flip pending UI (disabled / "Adding…").
    if (form_ctx.pending_state) |ps| {
        const pending = pendingFromOpaque(ps);
        reactivity.scheduleRender(pending.component_id);
    }
}

/// Build DOM nodes for a vnode subtree and register every vnode with `client`.
/// Returns the root id, or null for a fragment root, whose children are appended
/// to `options.dom_parent_id` (if any) like any other created node.
pub fn createPlatformNodes(allocator: zx.Allocator, vnode: *VNode, client: anytype, options: RenderOptions) anyerror!?u64 {
    if (!is_wasm) return vnode.id;

    switch (vnode.component) {
        .none => dom_cmd.createText("", vnode.id),
        .text => |text| dom_cmd.createText(text, vnode.id),
        .component_fn => |comp_fn| {
            // Client islands: plain <div id="..." data-name="..."> placeholder.
            const island = comp_fn.island orelse unreachable;
            dom_cmd.createElement(@backingInt(zx.ElementTag.div), vnode.id);
            dom_cmd.setAttr(vnode.id, "id", island.id);
            dom_cmd.setAttr(vnode.id, "data-name", comp_fn.name);
        },
        .element => |elem| {
            if (elem.tag == .fragment) {
                client.registerVElementOnly(vnode);
                for (vnode.children.items) |child| _ = try createPlatformNodes(allocator, child, client, options);
                return null;
            }
            try createElement(allocator, client, vnode, elem, options.base_path);
        },
    }
    if (options.dom_parent_id) |parent_id| dom_cmd.appendChild(parent_id, vnode.id);
    // Children registered themselves while being created.
    client.registerVElementOnly(vnode);
    return vnode.id;
}

fn createElement(allocator: zx.Allocator, client: anytype, vnode: *VNode, elem: zx.Element, base: ?[]const u8) !void {
    if (elem.tag != .custom) {
        dom_cmd.createElement(@backingInt(elem.tag), vnode.id);
    } else if (elem.custom_tag) |name| {
        dom_cmd.createElementNamed(@backingInt(elem.tag), name, vnode.id);
    } else {
        dom_cmd.createElement(@backingInt(zx.ElementTag.div), vnode.id);
    }
    if (elem.attributes) |attrs| try setAttributes(allocator, client, vnode.id, elem.tag, attrs, base);

    // @escaping={.none}: text children are raw HTML and get no DOM nodes of their own.
    if (elem.escaping == .none) {
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        for (vnode.children.items) |child| {
            if (child.component == .text) try aw.writer.writeAll(child.component.text);
        }
        // Copied: must outlive `aw` until the DomCmd flush.
        dom_cmd.setInnerHtml(vnode.id, try dom_cmd.dupeActive(allocator, aw.written()));
        for (vnode.children.items) |child| client.registerVElement(child);
        return;
    }

    for (vnode.children.items) |child| {
        _ = try createPlatformNodes(allocator, child, client, .{ .base_path = base, .dom_parent_id = vnode.id });
    }
}

/// Set DOM attributes; on forms, also route `submit` to the action handler.
fn setAttributes(
    allocator: zx.Allocator,
    client: anytype,
    vnode_id: u64,
    tag: zx.ElementTag,
    attrs: []const zx.Element.Attribute,
    base: ?[]const u8,
) !void {
    const prefix = if (base) |bp| html_util.normalizeBasePathForPrefixing(bp) else null;
    var server_action: ?zx.EventHandler = null;
    var client_action: ?zx.EventHandler = null;
    var has_method = false;

    for (attrs) |attr| {
        if (attr.handler) |handler| {
            if (handler.action_fn != null) {
                server_action = handler;
            } else if (std.mem.eql(u8, attr.name, "action")) {
                client_action = handler;
            }
            continue;
        }
        if (std.mem.eql(u8, attr.name, "key")) continue;
        if (std.mem.eql(u8, attr.name, "method")) has_method = true;
        setAttrOrProp(vnode_id, attr.name, try withBasePath(allocator, prefix, attr.name, attr.value orelse ""));
    }

    if (tag != .form) return;
    const submit = @import("Client.zig").EventType.submit;
    if (server_action) |handler| {
        // Like Next.js: server action forms post multipart.
        if (!has_method) {
            dom_cmd.setAttr(vnode_id, "method", "post");
            dom_cmd.setAttr(vnode_id, "enctype", "multipart/form-data");
        }
        const form_ctx = allocator.create(FormActionCtx) catch return;
        form_ctx.* = .{
            .vnode_id = vnode_id,
            .action_id = handler.handler_id,
            .bound_states = handler.bound_states,
            .pending_state = handler.pending_state,
            .on_settle = handler.on_settle,
            .reset_policy = handler.reset_policy,
        };
        client.registerHandler(vnode_id, submit, .{ .callback = &formActionCallback, .context = @ptrCast(form_ctx) });
    } else if (client_action) |handler| {
        client.registerHandler(vnode_id, submit, handler);
    }
}

/// `href`/`src`/`action` paths get the app's base path prepended.
fn withBasePath(allocator: zx.Allocator, prefix: ?[]const u8, name: []const u8, val: []const u8) ![]const u8 {
    const bp = prefix orelse return val;
    const prefixable = std.mem.eql(u8, name, "href") or std.mem.eql(u8, name, "src") or std.mem.eql(u8, name, "action");
    if (!prefixable or !html_util.shouldPrefixPathWithBasePath(bp, val)) return val;
    // Owned by the DomCmd buffer until flush.
    return dom_cmd.takeOwnedActive(try std.mem.concat(allocator, u8, &.{ bp, val }));
}

fn isDomProperty(name: []const u8) bool {
    // IDL live state: setAttribute alone is wrong or incomplete for these.
    return std.mem.eql(u8, name, "checked") or
        std.mem.eql(u8, name, "value") or
        std.mem.eql(u8, name, "selected") or
        std.mem.eql(u8, name, "muted") or
        std.mem.eql(u8, name, "defaultValue") or
        std.mem.eql(u8, name, "defaultChecked") or
        std.mem.eql(u8, name, "indeterminate");
}

fn setAttrOrProp(vnode_id: u64, name: []const u8, val: []const u8) void {
    if (isDomProperty(name)) {
        dom_cmd.setProp(vnode_id, name, val);
    } else {
        dom_cmd.setAttr(vnode_id, name, val);
    }
}

// Last fragment → DOM parent lookup; list patches hit the same parent repeatedly.
var dom_parent_cache: ?struct { vnode_id: u64, dom_id: u64 } = null;

fn resolveDomParentId(client: anytype, parent_vnode_id: u64) u64 {
    if (dom_parent_cache) |c| if (c.vnode_id == parent_vnode_id) return c.dom_id;
    const parent = client.getVElementById(parent_vnode_id) orelse return parent_vnode_id;
    if (!isFragment(parent.component)) return parent_vnode_id;
    var trees = client.vtrees.valueIterator();
    while (trees.next()) |tree| {
        if (findDomParent(tree.vtree, parent_vnode_id, null)) |id| {
            dom_parent_cache = .{ .vnode_id = parent_vnode_id, .dom_id = id };
            return id;
        }
    }
    return parent_vnode_id;
}

fn findDomParent(node: *const VNode, target_id: u64, dom_ancestor: ?u64) ?u64 {
    const dom_here = if (node.component == .element and !isFragment(node.component)) node.id else dom_ancestor;
    if (node.id == target_id) return dom_here;
    for (node.children.items) |child| {
        if (findDomParent(child, target_id, dom_here)) |found| return found;
    }
    return null;
}

/// DOM parent of fragment `fragment_id` when the fragment is all it holds.
fn exclusiveDomParent(client: anytype, fragment_id: u64) ?u64 {
    var trees = client.vtrees.valueIterator();
    while (trees.next()) |tree| {
        if (exclusiveIn(tree.vtree, fragment_id, null)) |found| return found;
    }
    return null;
}

/// Outer null: `target` is not under `node`. `dom` is the nearest DOM ancestor
/// that `node` fills on its own, if any.
fn exclusiveIn(node: *const VNode, target: u64, dom: ?u64) ??u64 {
    const here = if (isFragment(node.component)) dom else node.id;
    const sole = if (node.children.items.len == 1) here else null;
    for (node.children.items) |child| {
        if (child.id == target) return sole;
        if (exclusiveIn(child, target, sole)) |found| return found;
    }
    return null;
}

/// First DOM node after fragment `fragment_id`, climbing out of enclosing fragments.
fn findFragmentInsertReference(client: anytype, fragment_id: u64) ?u64 {
    var trees = client.vtrees.valueIterator();
    while (trees.next()) |tree| {
        if (domNodeAfter(tree.vtree, fragment_id)) |after| return after;
    }
    return null;
}

/// Outer null: `target` is not under `node`. Inner null: nothing follows it inside
/// `node`'s DOM range, so it ends the enclosing DOM element.
fn domNodeAfter(node: *const VNode, target: u64) ??u64 {
    for (node.children.items, 0..) |child, i| {
        if (child.id != target) {
            const after = domNodeAfter(child, target) orelse continue;
            // Found inside an element, or something after it there: settled.
            if (after != null or !isFragment(child.component)) return after;
        }
        return vdom.firstDomNodeIdFrom(node.children.items[i + 1 ..]);
    }
    return null;
}
