pub const Client = @This();

const std = @import("std");
const builtin = @import("builtin");

const zx = @import("../../root.zig");
const zx_info = @import("zx_info");
const app = @import("app");
const app_opts = @import("app_opts");
const App = @import("../core/App.zig");

const vtree_mod = @import("render.zig");
const dom_cmd = @import("dom_cmd.zig");
const core_vdom = @import("../core/vdom.zig");
const reactivity = @import("reactivity.zig");
const Marker = @import("Marker.zig");
const js = @import("js.zig");
const host = @import("../wasm/imports.zig");
const handlers = @import("../server/handlers.zig");
const BlockArena = zx.heap.BlockArena;
const SlabAllocator = zx.heap.SlabAllocator;

const is_dev = App.mode == .dev;
const is_debug = builtin.optimize == .debug;

const VTree = vtree_mod.VTree;

pub const delegation = @import("delegation.zig");

pub const ComponentMeta = struct {
    pub const Type = enum { client };

    type: Type = .client,
    id: []const u8,
    name: []const u8,
    path: []const u8,
    route: ?[]const u8,
    import: *const fn (allocator: std.mem.Allocator, cmp_name: []const u8, data_zon: ?[]const u8) anyerror!zx.Component,

    pub fn init(comptime func: anytype) *const fn (std.mem.Allocator, []const u8, ?[]const u8) anyerror!zx.Component {
        if (@TypeOf(func) == type) return ComponentMeta.init(func.render);
        const sig = comptime zx.Component.Fn.Signature.of(func);
        return &struct {
            fn wrapper(allocator: std.mem.Allocator, cmp_name: []const u8, props_zon: ?[]const u8) anyerror!zx.Component {
                const props = if (sig.Props) |P|
                    (if (props_zon) |pz| zx.util.zxon.parse(P, allocator, pz, .{}) catch std.mem.zeroes(P) else std.mem.zeroes(P))
                else
                    .{};
                const f = zx.Component.Fn.init(func, cmp_name, allocator, props);
                return f.callOwned(current_render_id);
            }
        }.wrapper;
    }
};

// Cheaper than wyhash for sequential vnode ids; the fold keeps high bits in the slot index.
fn mixId(k: u64) u64 {
    const h = k *% 0x9E3779B97F4A7C15;
    return h ^ (h >> 32);
}

const IdContext = struct {
    pub fn hash(_: IdContext, k: u64) u64 {
        return mixId(k);
    }
    pub fn eql(_: IdContext, a: u64, b: u64) bool {
        return a == b;
    }
};

const InitOptions = struct {};

allocator: std.mem.Allocator,
components: []const ComponentMeta,
vtrees: std.StringHashMapUnmanaged(VTree),
id_to_velement: std.HashMapUnmanaged(u64, *vtree_mod.VElement, IdContext, std.hash_map.default_max_load_percentage),
/// Reused across renders to retain DomCmd capacity.
dom_cmds: dom_cmd.Buffer,
/// Diff patches and their payloads; reset after each render, capacity kept.
scratch: BlockArena,
/// Backs every vtree: vnodes, child lists, instance ids.
vnodes: SlabAllocator,
// Mounted islands, keyed like `vtrees`.
instances: std.StringHashMapUnmanaged(*Instance),
// Removals leave tombstones that std.HashMap never clears; see `compactMaps`.
removed_since_rehash: usize = 0,

// One 1MiB `wasm_allocator` class, less its per-block word.
const render_block_len = (1 << 20) - 16;

// Component trees live in one arena per render. The vtree keeps pointing into the
// previous render's output until the next diff, so two arenas alternate.
const RenderArenas = struct {
    arenas: [2]BlockArena,
    cur: u1 = 0,

    fn init(backing: std.mem.Allocator) RenderArenas {
        return .{ .arenas = .{ .init(backing, render_block_len), .init(backing, render_block_len) } };
    }

    fn next(self: *RenderArenas) std.mem.Allocator {
        self.cur +%= 1;
        self.arenas[self.cur].reset();
        return self.arenas[self.cur].allocator();
    }

    // State created this render may point into the current arena (e.g. an initial
    // list built with ctx.allocator), so keep it alive and start a fresh one.
    fn pinCurrent(self: *RenderArenas) void {
        self.arenas[self.cur] = .init(self.arenas[self.cur].child, render_block_len);
    }

    fn deinit(self: *RenderArenas) void {
        for (&self.arenas) |*a| a.deinit();
    }
};

// A mounted island. The marker is found once at mount: re-renders patch by vnode
// id and must not rescan the document.
const Instance = struct {
    cmp: ComponentMeta,
    marker: Marker,
    arenas: RenderArenas,
    // State changed while a render was running; re-rendered once it finishes.
    dirty: bool = false,
};

/// Active component during `render` (for `zx.Hooks` / ifpl subscriptions).
var current_render_id: []const u8 = "";
// Renders must not nest: a nested one flips the outer's arena and render globals.
var rendering = false;
// Open `beginBatch` calls; renders wait for the last `endBatch`.
var batch_depth: u32 = 0;
// Bounds follow-up renders, so a component that sets state every render can't spin.
const max_dirty_passes = 16;
/// Nested event dispatches; retired component state waits until none run.
var dispatch_depth: u32 = 0;

/// Set in `renderAll`; host callbacks reach the client through it.
pub var instance: ?*Client = null;

var kv_wasm: if (app_opts.feat_kv_client) zx.Kv.Wasm else void = if (app_opts.feat_kv_client) .{} else {};
var clnt = init(zx.allocator, .{});

pub fn init(allocator: std.mem.Allocator, _: InitOptions) Client {
    return .{
        .allocator = allocator,
        .components = &app.components,
        .vtrees = .empty,
        .id_to_velement = .empty,
        .dom_cmds = dom_cmd.Buffer.init(allocator),
        .scratch = .init(allocator, render_block_len),
        .vnodes = .init(allocator),
        .instances = .empty,
    };
}

pub fn deinit(self: *Client) void {
    var iter = self.vtrees.iterator();
    while (iter.next()) |entry| {
        entry.value_ptr.deinit(self.vnodes.allocator());
    }
    self.vtrees.deinit(self.allocator);
    self.id_to_velement.deinit(self.allocator);
    self.dom_cmds.deinit();
    self.scratch.deinit();
    self.vnodes.deinit();
    var inst_iter = self.instances.valueIterator();
    while (inst_iter.next()) |inst| {
        inst.*.arenas.deinit();
        self.allocator.destroy(inst.*);
    }
    self.instances.deinit(self.allocator);
}

/// Host entry point (`__zx_main`): opens client storage and hydrates every island.
pub fn main() callconv(.c) void {
    if (comptime app_opts.feat_kv_client) {
        zx.kv = kv_wasm.kv();
    }
    if (comptime app_opts.feat_sqlite_client) {
        zx.db = zx.Db.Sqlite.open(zx.allocator, zx.io.Web.io(), comptime std.Uri.parse("sqlite:db/default.db") catch unreachable, .{}) catch |err| blk: {
            report(&.{"zx.db"}, err);
            break :blk zx.db;
        };
    }
    if (is_dev) info();
    clnt.renderAll();
    if (comptime is_dev) zx.util.devtool.Overlay.start();
}

/// Dev banner in the browser console.
fn info() void {
    const console = js.global.get(js.Object, "console") catch return;
    defer console.deinit();
    const title_css = "background-color: #00a8cc; color: white; font-weight: bold; padding: 3px 5px;";
    const version_css = "background-color: #141414; color: white; font-weight: normal; padding: 3px 5px;";
    console.call(void, "log", .{ js.string("%cZX%c" ++ zx_info.version), js.string(title_css), js.string(version_css) }) catch {};
}

pub fn renderAll(self: *Client) void {
    instance = self;
    const found = Marker.scan(self.allocator, self.components, false);
    defer self.allocator.free(found);
    // By component, then document order: an island rendered in a loop repeats its
    // call-site id, and each copy is keyed by its occurrence.
    for (self.components, 0..) |component, ci| {
        var occurrence: usize = 0;
        for (found) |f| {
            if (f.component != ci) continue;
            defer occurrence += 1;
            const entry = self.mountInstance(component, occurrence, f.marker) catch continue;
            self.renderMounted(entry.key_ptr.*, entry.value_ptr.*) catch {};
        }
    }
}

/// Host entry point (`__zx_sync`), run after each client navigation: unmounts islands
/// whose markers left the document and mounts the ones that arrived.
pub fn sync() callconv(.c) void {
    const self = instance orelse return;
    const prev_cmds = dom_cmd.activate(&self.dom_cmds);
    self.unmountDetached();
    self.dom_cmds.flush();
    dom_cmd.deactivate(prev_cmds);
    self.compactMaps();
    self.mountNew();
}

fn unmountDetached(self: *Client) void {
    var gone: std.ArrayList([]const u8) = .empty;
    defer gone.deinit(self.allocator);
    var it = self.instances.iterator();
    while (it.next()) |e| {
        const connected = e.value_ptr.*.marker.start.get(bool, "isConnected") catch true;
        if (!connected) gone.append(self.allocator, e.key_ptr.*) catch {};
    }
    for (gone.items) |key| self.unmount(key);
}

fn unmount(self: *Client, key: []const u8) void {
    const inst = (self.instances.fetchRemove(key) orelse return).value;
    if (self.vtrees.fetchRemove(key)) |kv| {
        var tree = kv.value;
        self.unregisterVElement(tree.vtree, true);
        tree.deinit(self.vnodes.allocator());
    }
    reactivity.dropComponentState(key);
    const owned_key = key.ptr != inst.cmp.id.ptr;
    inst.marker.deinit(self.allocator);
    inst.arenas.deinit();
    self.allocator.destroy(inst);
    if (owned_key) self.allocator.free(key);
}

// Keys of islands mounted by `sync`; distinct from `id#n` of the first hydration.
var sync_mounts: usize = 0;

fn mountNew(self: *Client) void {
    // Collected first: mounting renders, and the walk must not see half-done islands.
    const found = Marker.scan(self.allocator, self.components, true);
    defer self.allocator.free(found);

    for (found) |f| {
        const marker = f.marker;
        const cmp = self.components[f.component];
        marker.claim();
        sync_mounts += 1;
        const key = self.allocator.print("{s}~{d}", .{ cmp.id, sync_mounts }) catch {
            marker.deinit(self.allocator);
            continue;
        };
        const inst = self.allocator.create(Instance) catch {
            marker.deinit(self.allocator);
            self.allocator.free(key);
            continue;
        };
        inst.* = .{ .cmp = cmp, .marker = marker, .arenas = .init(self.allocator) };
        self.instances.put(self.allocator, key, inst) catch {
            inst.arenas.deinit();
            self.allocator.destroy(inst);
            marker.deinit(self.allocator);
            self.allocator.free(key);
            continue;
        };
        self.renderMounted(key, inst) catch {};
    }
}

/// Re-render every mounted island without rescanning the document.
pub fn rerenderAll(self: *Client) void {
    var it = self.instances.iterator();
    while (it.next()) |e| self.renderMounted(e.key_ptr.*, e.value_ptr.*) catch {};
}

/// Re-render the island mounted under `key`; false if there is none.
pub fn rerenderKey(self: *Client, key: []const u8) bool {
    const e = self.instances.getEntry(key) orelse return false;
    self.renderMounted(e.key_ptr.*, e.value_ptr.*) catch {};
    return true;
}

pub fn render(self: *Client, cmp: ComponentMeta) !void {
    return self.renderInstance(cmp, 0);
}

pub fn renderInstance(self: *Client, cmp: ComponentMeta, occurrence: usize) !void {
    const found = Marker.scan(self.allocator, &[_]ComponentMeta{cmp}, false);
    defer self.allocator.free(found);
    var picked: ?Marker = null;
    for (found, 0..) |f, i| {
        if (i == occurrence) picked = f.marker else f.marker.deinit(self.allocator);
    }
    const entry = try self.mountInstance(cmp, occurrence, picked orelse return error.ContainerNotFound);
    try self.renderMounted(entry.key_ptr.*, entry.value_ptr.*);
}

/// Instance for the `occurrence`-th island with `cmp.id`, keyed by the bare id for
/// the first so single-instance islands keep their keys, then `id#1`, `id#2`, ...
/// The key scopes state, pending flags and the vtree to one instance. Takes `marker`.
fn mountInstance(self: *Client, cmp: ComponentMeta, occurrence: usize, marker: Marker) !std.StringHashMapUnmanaged(*Instance).Entry {
    errdefer marker.deinit(self.allocator);
    var buf: [128]u8 = undefined;
    const lookup = if (occurrence == 0) cmp.id else try std.mem.print(&buf, "{s}#{d}", .{ cmp.id, occurrence });
    if (self.instances.getEntry(lookup)) |e| {
        marker.deinit(self.allocator);
        return e;
    }

    marker.claim();
    const key = if (occurrence == 0) cmp.id else try self.allocator.dupe(u8, lookup);
    errdefer if (occurrence != 0) self.allocator.free(key);
    const inst = try self.allocator.create(Instance);
    errdefer self.allocator.destroy(inst);
    inst.* = .{ .cmp = cmp, .marker = marker, .arenas = .init(self.allocator) };
    const gop = try self.instances.getOrPut(self.allocator, key);
    gop.value_ptr.* = inst;
    return .{ .key_ptr = gop.key_ptr, .value_ptr = gop.value_ptr };
}

fn renderMounted(self: *Client, key: []const u8, inst: *Instance) !void {
    // e.g. `state.set` from a component function while its island renders.
    if (rendering or batch_depth > 0) {
        inst.dirty = true;
        return;
    }
    // Last, so a `once` call may render or wait.
    defer {
        dispatch_depth += 1;
        defer dispatch_depth -= 1;
        reactivity.runOnce();
    }
    rendering = true;
    defer rendering = false;
    defer if (builtin.optimize == .debug) watchLeaks();

    inst.dirty = false;
    try self.renderMountedOnce(key, inst);

    var pass: usize = 0;
    while (pass < max_dirty_passes) : (pass += 1) {
        var any = false;
        var it = self.instances.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.*.dirty) continue;
            any = true;
            e.value_ptr.*.dirty = false;
            self.renderMountedOnce(e.key_ptr.*, e.value_ptr.*) catch {};
        }
        if (!any) return;
    }
    if (is_debug) std.log.warn("zx: state still changing after {d} re-renders; stopped", .{max_dirty_passes});
}

pub fn beginBatch() void {
    batch_depth += 1;
}

/// Closes a `beginBatch`; the last one renders every island marked meanwhile.
pub fn endBatch() void {
    batch_depth -= 1;
    if (batch_depth > 0) return;
    const self = instance orelse return;
    var it = self.instances.iterator();
    // `renderMounted` picks up the other dirty islands itself.
    while (it.next()) |e| if (e.value_ptr.*.dirty) return self.renderMounted(e.key_ptr.*, e.value_ptr.*) catch {};
}

// Debug: steady renders keep live memory flat, so growth on this many renders in a
// row is likely a leak.
const leak_streak = 20;
var leak_watch: struct { bytes: usize = 0, streak: u32 = 0 } = .{};

fn watchLeaks() void {
    const bytes = App.liveBytes();
    leak_watch.streak = if (bytes > leak_watch.bytes) leak_watch.streak + 1 else 0;
    leak_watch.bytes = bytes;
    if (leak_watch.streak == leak_streak) std.log.warn(
        "zx: live memory grew on {d} renders in a row (now {d} bytes), possibly a leak; `__zx$dev.leaks()` lists live allocations",
        .{ leak_streak, bytes },
    );
}

fn renderMountedOnce(self: *Client, key: []const u8, inst: *Instance) !void {
    const allocator = self.vnodes.allocator();

    if (dispatch_depth == 0) reactivity.freeRetired();
    current_render_id = key;
    core_vdom.current_component_owner = key;
    reactivity.state_created = false;
    // A failing island renders empty; the others carry on.
    const component = inst.cmp.import(inst.arenas.next(), inst.cmp.name, inst.marker.props_zon) catch |err| blk: {
        report(&.{ "zx: island ", inst.cmp.name }, err);
        break :blk .none;
    };

    // Batch all DOM mutations for this render into one `__zx.flushDom`.
    const prev_cmds = dom_cmd.activate(&self.dom_cmds);
    defer {
        self.dom_cmds.flush();
        dom_cmd.deactivate(prev_cmds);
        self.compactMaps();
        if (reactivity.state_created) inst.arenas.pinCurrent();
    }

    const gop = try self.vtrees.getOrPut(self.allocator, key);
    if (gop.found_existing) {
        defer self.scratch.reset();
        if (try gop.value_ptr.update(allocator, self.scratch.allocator(), component)) |patches| {
            return vtree_mod.applyPatches(allocator, self, patches, .{});
        }
    }

    // First render adopts the server HTML.
    if (!gop.found_existing) {
        gop.value_ptr.* = VTree.init(allocator, component) catch |err| {
            self.vtrees.removeByPtr(gop.key_ptr);
            return err;
        };
        return inst.marker.hydrate(allocator, gop.value_ptr.vtree, self);
    }

    // The root changed type: rebuild and swap the marker's content.
    self.unregisterVElement(gop.value_ptr.vtree, true);
    gop.value_ptr.deinit(allocator);
    gop.value_ptr.* = VTree.init(allocator, component) catch |err| {
        self.vtrees.removeByPtr(gop.key_ptr);
        return err;
    };
    _ = try vtree_mod.createPlatformNodes(allocator, gop.value_ptr.vtree, self, .{});
    inst.marker.clear();
    vtree_mod.eachDomRoot(gop.value_ptr.vtree, inst.marker, Marker.insert);
}

pub fn registerVElement(self: *Client, velement: *vtree_mod.VElement) void {
    self.registerVElementOnly(velement);
    for (velement.children.items) |child| self.registerVElement(child);
}

/// Registers one vnode for id lookups (patches, event dispatch), not its children.
pub fn registerVElementOnly(self: *Client, velement: *vtree_mod.VElement) void {
    self.id_to_velement.put(self.allocator, velement.id, velement) catch {};
}

// Rehash once tombstones outnumber live entries, else probes grow unbounded.
fn compactMaps(self: *Client) void {
    if (self.removed_since_rehash <= self.id_to_velement.count()) return;
    self.id_to_velement.rehash(IdContext{});
    self.removed_since_rehash = 0;
}

/// `clear_js` when the DOM goes away without JS seeing it (marker content swaps);
/// removals through DomCmds drop the JS listeners themselves.
pub fn unregisterVElement(self: *Client, velement: *vtree_mod.VElement, clear_js: bool) void {
    if (self.id_to_velement.remove(velement.id)) self.removed_since_rehash += 1;
    // A component's host vnode owns its instance id: the component unmounts with it.
    if (velement.owns_owner_component_id) reactivity.dropComponentState(velement.owner_component_id);
    if (clear_js) dom_cmd.unlisten(velement.id);
    for (velement.children.items) |child| self.unregisterVElement(child, clear_js);
}

pub fn getVElementById(self: *Client, id: u64) ?*vtree_mod.VElement {
    return self.id_to_velement.get(id);
}

/// Runs the handler `velement_id`'s current render gave it for `event_type`, if any.
/// `event_ref` is a JS handle to the event object.
pub fn dispatchEvent(velement_id: u64, event_type: delegation.Event, event_ref: u32) void {
    const self = instance orelse return;
    const vnode = self.getVElementById(velement_id) orelse return;
    if (vnode.component != .element) return;
    const found = vtree_mod.handlerFor(vnode.component.element, event_type) orelse return;
    if (dispatch_depth == 0) {
        reactivity.freeRetired();
        zx.client.Event.resetScratch();
    }
    dispatch_depth += 1;
    defer dispatch_depth -= 1;
    const event = zx.client.Event.init(event_ref);
    switch (found) {
        // Copied out: a re-render inside the handler may free the attributes.
        .handler => |handler| handler.callback(handler.context, event),
        .form_action => |handler| vtree_mod.submitFormAction(velement_id, handler, event),
    }
}

/// The server runs another build: reload to load it. A second stale reply right
/// after reloading (e.g. a CDN still serving old assets) is logged, not looped on.
pub fn reloadStale() void {
    const key = "__zx$stale_build";
    const storage = js.global.get(js.Object, "sessionStorage") catch return;
    defer storage.deinit();
    const reloaded_from = storage.callAlloc(?js.String, zx.allocator, "getItem", .{js.string(key)}) catch return;
    defer if (reloaded_from) |b| zx.allocator.free(b);
    if (reloaded_from != null and std.mem.eql(u8, reloaded_from.?, handlers.build_hex)) {
        return report(&.{"zx: the server runs another build, and reloading didn't load it"}, null);
    }
    storage.call(void, "setItem", .{ js.string(key), js.string(handlers.build_hex) }) catch return;
    const location = js.global.get(js.Object, "location") catch return;
    defer location.deinit();
    location.call(void, "reload", .{}) catch {};
}

/// Logs a runtime failure as `<parts>: <error>`, without `std.fmt`: one copy serves every caller.
pub fn report(parts: []const []const u8, err: ?anyerror) void {
    const name: []const u8 = if (err) |e| @errorName(e) else "";
    var len: usize = if (name.len > 0) name.len + 2 else 0;
    for (parts) |p| len += p.len;
    const msg = zx.allocator.alloc(u8, len) catch return;
    defer zx.allocator.free(msg);
    var i: usize = 0;
    for (parts) |p| {
        @memcpy(msg[i..][0..p.len], p);
        i += p.len;
    }
    if (name.len > 0) {
        @memcpy(msg[i..][0..2], ": ");
        @memcpy(msg[i + 2 ..], name);
    }
    host.log(.err, msg);
}

/// Browser `std.log` sink via `__zx.log`.
pub fn logFn(
    comptime message_level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    const msg = zx.allocator.print(prefix ++ format, args) catch return;
    defer zx.allocator.free(msg);
    host.log(message_level, msg);
}
