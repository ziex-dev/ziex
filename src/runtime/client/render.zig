const std = @import("std");
const app_opts = @import("app_opts");

const zx = @import("../../root.zig");
const html_util = @import("../../util/html.zig");
const vdom = @import("../core/vdom.zig");
const dom_cmd = @import("dom_cmd.zig");
const ext = @import("../wasm/browser.zig");

const reactivity = @import("reactivity.zig");
const EventType = @import("event_type.zig").EventType;

const is_wasm = zx.platform.role == .client;

pub const RenderOptions = struct {
    base_path: ?[]const u8 = base_path,
    /// Append created nodes here (fragment children have no DOM parent of their own).
    dom_parent_id: ?u64 = null,
    /// Adopt server-rendered nodes at the hydration cursor instead of creating them.
    hydrate: bool = false,
};

pub const VDOMTree = vdom;
pub const VNode = vdom.VNode;
pub const VElement = vdom.VElement;
pub const PatchType = vdom.PatchType;
pub const Patch = vdom.Patch;
pub const areComponentsSameType = vdom.areComponentsSameType;
/// Base path for the application, read from build options at comptime.
pub const base_path: ?[]const u8 = app_opts.app_base_path;

/// Apply a list of patches to the live DOM and keep each parent's vnode children
/// in step. PLACEMENT/MOVE land before their `reference_id` sibling, which the
/// back-to-front patch order has already put in its final place.
pub fn applyPatches(
    allocator: zx.Allocator,
    client: anytype, // *Client
    patches: []const Patch,
    options: RenderOptions,
) !void {
    dom_parent_cache = null;
    defer dom_parent_cache = null;
    for (patches) |patch| switch (patch) {
        .update => |data| {
            for (data.attributes) |attr| setAttrOrProp(data.vnode_id, attr.name, attr.value);
            for (data.removed_attributes) |name| {
                dom_cmd.removeAttr(data.vnode_id, name);
                // Reset the live property too (e.g. unchecking a checkbox).
                if (isDomProperty(name)) dom_cmd.setProp(data.vnode_id, name, "false");
            }
            if (data.handlers_changed) if (client.getVElementById(data.vnode_id)) |vnode| {
                dom_cmd.unlisten(data.vnode_id);
                listenHandlers(data.vnode_id, vnode.component.element);
            };
        },
        .text => |data| dom_cmd.setNodeValue(data.vnode_id, data.new_text),
        .raw_html => |data| dom_cmd.setInnerHtml(data.vnode_id, data.html),
        .clear => |data| {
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
        .placement => |data| {
            const parent = client.getVElementById(data.parent_id) orelse continue;
            const index = if (data.reference_id) |ref|
                indexOfChild(parent, ref) orelse parent.children.items.len
            else
                @min(data.index, parent.children.items.len);
            _ = try createPlatformNodes(allocator, data.vnode, client, .{ .base_path = options.base_path });
            insertDomRoots(data.vnode, resolveDomParentId(client, data.parent_id), insertReference(client, parent, index));
            try parent.children.insert(allocator, index, data.vnode);
        },
        .move => |data| {
            const parent = client.getVElementById(data.parent_id) orelse continue;
            const from = indexOfChild(parent, data.vnode_id) orelse continue;
            const moved = parent.children.orderedRemove(from);
            const index = if (data.reference_id) |ref| indexOfChild(parent, ref) orelse parent.children.items.len else parent.children.items.len;
            insertDomRoots(moved, resolveDomParentId(client, data.parent_id), insertReference(client, parent, index));
            try parent.children.insert(allocator, index, moved);
        },
        .deletion => |data| {
            const parent = client.getVElementById(data.parent_id) orelse continue;
            const index = indexOfChild(parent, data.vnode_id) orelse continue;
            const vnode = parent.children.orderedRemove(index);
            removeDomRoots(vnode, resolveDomParentId(client, data.parent_id));
            client.unregisterVElement(vnode, false);
            vnode.deinit(allocator);
        },
        .replace => |data| {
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

pub const Handler = union(enum) {
    handler: zx.EventHandler,
    /// A form's server action, run as its `submit` handler.
    form_action: zx.EventHandler,
};

/// The handler `element` has for `event_type`: an `on*` attribute first, then for
/// forms the `action={...}` handler on submit.
pub fn handlerFor(element: zx.Element, event_type: EventType) ?Handler {
    const attrs = element.attributes orelse return null;
    for (attrs) |attr| {
        const handler = attr.handler orelse continue;
        if (EventType.fromAttributeName(attr.name) == event_type) return .{ .handler = handler.* };
    }
    if (event_type != .submit or element.tag != .form) return null;
    for (attrs) |attr| {
        const handler = attr.handler orelse continue;
        if (handler.action_fn != null) return .{ .form_action = handler.* };
        if (std.mem.eql(u8, attr.name, "action")) return .{ .handler = handler.* };
    }
    return null;
}

/// Tell JS which events `element` handles, so delegation dispatches them here.
fn listenHandlers(vnode_id: u64, element: zx.Element) void {
    const attrs = element.attributes orelse return;
    var listened: std.EnumSet(EventType) = .empty;
    for (attrs) |attr| {
        const handler = attr.handler orelse continue;
        if (EventType.fromAttributeName(attr.name)) |event_type| listened.insert(event_type);
        if (element.tag == .form and (handler.action_fn != null or std.mem.eql(u8, attr.name, "action"))) listened.insert(.submit);
    }
    var it = listened.iterator();
    while (it.next()) |event_type| dom_cmd.listen(vnode_id, @backingInt(event_type));
}

/// Callback context for form action responses (state round-trip and/or settle).
const FormActionReply = struct {
    vnode_id: u64,
    /// Owned copy: the handler's states live in a render arena.
    bound_states: []zx.EventHandler.Bound,
    pending_state: ?*anyopaque,
    on_settle: ?*const fn (zx.ActionHandle.Outcome) void,
    reset_policy: zx.ActionHandle.Reset,

    fn deinit(self: *FormActionReply) void {
        zx.allocator.free(self.bound_states);
        zx.allocator.destroy(self);
    }
};

fn pendingFromOpaque(ptr: *anyopaque) *reactivity.State(bool) {
    return @ptrCast(@alignCast(ptr));
}

/// Called when a form action response arrives; applies state updates and settle UX.
fn onFormActionResponse(ctx_ptr: *anyopaque, result: zx.http.Client.Error!zx.http.Client.Result) void {
    const reply: *FormActionReply = @ptrCast(@alignCast(ctx_ptr));
    defer reply.deinit();

    const outcome: zx.ActionHandle.Outcome = blk: {
        const resp = result catch break :blk .err;
        if (resp.status.class() != .success) break :blk .err;
        if (reply.bound_states.len > 0 and resp.body.len > 0) {
            var arena: std.heap.ArenaAllocator = .init(zx.allocator);
            defer arena.deinit();
            const states = zx.util.zxon.parse([]const []const u8, arena.allocator(), resp.body, .{}) catch break :blk .err;
            const n = @min(states.len, reply.bound_states.len);
            for (reply.bound_states[0..n], states[0..n]) |bs, json| bs.applyJson(bs.state_ptr, json);
        }
        break :blk .ok;
    };

    if (reply.pending_state) |ps| pendingFromOpaque(ps).set(false);
    const should_reset = switch (reply.reset_policy) {
        .none => false,
        .on_success => outcome == .ok,
        .on_complete => true,
    };
    if (should_reset) ext.resetForm(reply.vnode_id);
    if (reply.on_settle) |settle| settle(outcome);
}

/// Submit form `vnode_id` to its server action. Fire-and-forget when no states are
/// bound and no settle UX is needed; async round-trip otherwise (so pending /
/// reset / on_settle can complete).
///
/// Important: do not re-render (disable controls) until after JS builds
/// `FormData` - disabled fields are omitted from multipart bodies.
pub fn submitFormAction(vnode_id: u64, handler: zx.EventHandler, event: zx.client.Event) void {
    if (!is_wasm) return;
    event.preventDefault();

    if (handler.pending_state) |ps| {
        const pending = pendingFromOpaque(ps);
        if (pending.get()) return;
        // Mark in-flight without scheduleRender so inputs stay enabled for FormData.
        pending.value = true;
    }

    const needs_settle = handler.pending_state != null or handler.on_settle != null or handler.reset_policy != .none;
    if (handler.bound_states.len == 0 and !needs_settle) {
        ext.submitForm(vnode_id, handler.handler_id, "".ptr, 0, 0);
        return;
    }

    const gpa = zx.allocator;
    const reply = blk: {
        const reply = gpa.create(FormActionReply) catch break :blk null;
        const bound_states = gpa.dupe(zx.EventHandler.Bound, handler.bound_states) catch {
            gpa.destroy(reply);
            break :blk null;
        };
        reply.* = .{
            .vnode_id = vnode_id,
            .bound_states = bound_states,
            .pending_state = handler.pending_state,
            .on_settle = handler.on_settle,
            .reset_policy = handler.reset_policy,
        };
        break :blk reply;
    } orelse {
        if (handler.pending_state) |ps| pendingFromOpaque(ps).set(false);
        return;
    };

    // Bound-state values → JSON array → `__$states` field (may be `[]`).
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const states = a.alloc([]const u8, handler.bound_states.len) catch return reply.deinit();
    for (handler.bound_states, states) |bs, *json| json.* = bs.getJson(a, bs.state_ptr);
    var aw = std.Io.Writer.Allocating.init(a);
    zx.util.zxon.serialize(states, &aw.writer, .{}) catch return reply.deinit();
    const states_json = aw.written();

    // On failure the callback has already run and released `reply`.
    const fetch_id = @import("fetch.zig").register(gpa, @ptrCast(reply), onFormActionResponse) orelse return;
    // FormData is built synchronously inside this extern while inputs are still enabled.
    ext.submitForm(vnode_id, handler.handler_id, states_json.ptr, states_json.len, fetch_id);

    // Now flip pending UI (disabled / "Adding…").
    if (handler.pending_state) |ps| reactivity.scheduleRender(pendingFromOpaque(ps).component_id);
}

/// Build DOM nodes for a vnode subtree and register every vnode with `client`.
/// Returns the root id, or null for a fragment root, whose children are appended
/// to `options.dom_parent_id` (if any) like any other created node.
/// With `options.hydrate`, nodes come from the hydration cursor instead.
pub fn createPlatformNodes(allocator: zx.Allocator, vnode: *VNode, client: anytype, options: RenderOptions) anyerror!?u64 {
    if (!is_wasm) return vnode.id;

    switch (vnode.component) {
        .none => newText("", vnode.id, options.hydrate),
        .text => |text| newText(text, vnode.id, options.hydrate),
        .component_fn => |comp_fn| {
            // Client islands: plain <div id="..." data-name="..."> placeholder.
            const island = comp_fn.island orelse unreachable;
            newElement(.div, "", vnode.id, options.hydrate);
            dom_cmd.setAttr(vnode.id, "id", island.id);
            dom_cmd.setAttr(vnode.id, "data-name", comp_fn.name);
        },
        .element => |elem| {
            if (elem.tag == .fragment) {
                client.registerVElementOnly(vnode);
                for (vnode.children.items) |child| _ = try createPlatformNodes(allocator, child, client, options);
                return null;
            }
            try createElement(allocator, client, vnode, elem, options);
        },
    }
    if (options.dom_parent_id) |parent_id| dom_cmd.appendChild(parent_id, vnode.id);
    // Children registered themselves while being created.
    client.registerVElementOnly(vnode);
    return vnode.id;
}

fn newText(text: []const u8, vnode_id: u64, hydrate: bool) void {
    if (hydrate) dom_cmd.claimText(text, vnode_id) else dom_cmd.createText(text, vnode_id);
}

/// `name` is the tag name for `.custom`.
fn newElement(tag: zx.ElementTag, name: []const u8, vnode_id: u64, hydrate: bool) void {
    if (hydrate) {
        dom_cmd.claimElement(@backingInt(tag), name, vnode_id);
    } else if (tag == .custom) {
        dom_cmd.createElementNamed(@backingInt(tag), name, vnode_id);
    } else {
        dom_cmd.createElement(@backingInt(tag), vnode_id);
    }
}

fn createElement(allocator: zx.Allocator, client: anytype, vnode: *VNode, elem: zx.Element, options: RenderOptions) !void {
    const base = options.base_path;
    const tag: zx.ElementTag, const name: []const u8 = if (elem.tag != .custom)
        .{ elem.tag, "" }
    else if (elem.custom_tag) |custom| .{ .custom, custom } else .{ .div, "" };
    newElement(tag, name, vnode.id, options.hydrate);
    try setAttributes(allocator, vnode.id, elem, base);

    // @escaping={.none}: text children are raw HTML and get no DOM nodes of their own.
    if (elem.escaping == .none) {
        var aw = std.Io.Writer.Allocating.init(dom_cmd.stringAllocator() orelse allocator);
        for (vnode.children.items) |child| {
            if (child.component == .text) try aw.writer.writeAll(child.component.text);
        }
        dom_cmd.setInnerHtml(vnode.id, aw.written());
        for (vnode.children.items) |child| client.registerVElement(child);
        return;
    }

    if (options.hydrate) dom_cmd.hydrateEnter(vnode.id);
    defer if (options.hydrate) dom_cmd.hydrateExit();
    const child_options: RenderOptions = if (options.hydrate)
        .{ .base_path = base, .hydrate = true }
    else
        .{ .base_path = base, .dom_parent_id = vnode.id };
    for (vnode.children.items) |child| {
        _ = try createPlatformNodes(allocator, child, client, child_options);
    }
}

fn setAttributes(allocator: zx.Allocator, vnode_id: u64, element: zx.Element, base: ?[]const u8) !void {
    const attrs = element.attributes orelse return;
    const prefix = if (base) |bp| html_util.normalizeBasePathForPrefixing(bp) else null;
    var has_method = false;
    var has_server_action = false;
    for (attrs) |attr| {
        if (attr.handler) |handler| {
            has_server_action = has_server_action or handler.action_fn != null;
            continue;
        }
        if (std.mem.eql(u8, attr.name, "key")) continue;
        if (std.mem.eql(u8, attr.name, "method")) has_method = true;
        setAttrOrProp(vnode_id, attr.name, try withBasePath(allocator, prefix, attr.name, attr.value orelse ""));
    }
    // Like Next.js: server action forms post multipart.
    if (element.tag == .form and has_server_action and !has_method) {
        dom_cmd.setAttr(vnode_id, "method", "post");
        dom_cmd.setAttr(vnode_id, "enctype", "multipart/form-data");
    }
    listenHandlers(vnode_id, element);
}

/// `href`/`src`/`action` paths get the app's base path prepended.
fn withBasePath(allocator: zx.Allocator, prefix: ?[]const u8, name: []const u8, val: []const u8) ![]const u8 {
    const bp = prefix orelse return val;
    const prefixable = std.mem.eql(u8, name, "href") or std.mem.eql(u8, name, "src") or std.mem.eql(u8, name, "action");
    if (!prefixable or !html_util.shouldPrefixPathWithBasePath(bp, val)) return val;
    return std.mem.concat(dom_cmd.stringAllocator() orelse allocator, u8, &.{ bp, val });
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
        if (vdom.domNodeAfter(tree.vtree, fragment_id)) |after| return switch (after) {
            .before => |id| id,
            .append, .open => null,
        };
    }
    return null;
}
