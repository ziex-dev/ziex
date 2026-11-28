pub const Client = @This();

const std = @import("std");
const builtin = @import("builtin");

const zx = @import("../../root.zig");
const zx_info = @import("zx_info");
const app = @import("app");
const app_opts = @import("app_opts");
const App = @import("../core/App.zig");

const window = @import("window.zig");
const vtree_mod = @import("render.zig");
const dom_cmd = @import("dom_cmd.zig");
const core_vdom = @import("../core/vdom.zig");
const reactivity = @import("reactivity.zig");

const is_wasm = window.is_wasm;
const is_dev = App.mode == .dev;

const VDOMTree = vtree_mod.VDOMTree;
const Document = window.Document;
const Console = window.Console;
const areComponentsSameType = vtree_mod.areComponentsSameType;
const js = window.js;

pub const EventType = @import("event_type.zig").EventType;
const EventSet = std.EnumSet(EventType);

pub const ComponentMeta = struct {
    pub const Type = enum { client };

    type: Type = .client,
    id: []const u8,
    name: []const u8,
    path: []const u8,
    route: ?[]const u8,
    import: *const fn (allocator: std.mem.Allocator, cmp_name: []const u8, data_zon: ?[]const u8) zx.Component,

    pub fn init(comptime func: anytype) *const fn (std.mem.Allocator, []const u8, ?[]const u8) zx.Component {
        // TODO: Reuse from root.zig
        const FuncInfo = @typeInfo(@TypeOf(func));

        if (FuncInfo != .@"fn") {
            @compileError("Client.ComponentMeta.init requires a function");
        }

        const param_count = FuncInfo.@"fn".param_types.len;
        if (param_count < 1 or param_count > 2) {
            @compileError("Component function must have 1 or 2 parameters");
        }

        const FirstParamType = FuncInfo.@"fn".param_types[0].?;
        const first_is_allocator = FirstParamType == std.mem.Allocator;
        const first_is_ctx_ptr = @typeInfo(FirstParamType) == .pointer and
            @hasField(@typeInfo(FirstParamType).pointer.child, "allocator") and
            @hasField(@typeInfo(FirstParamType).pointer.child, "children");

        return &struct {
            fn normalizeResult(result: anytype) zx.Component {
                const T = @TypeOf(result);
                if (T == zx.Component) {
                    return result;
                }
                if (@typeInfo(T) == .optional) {
                    return result orelse .none;
                }
                if (@typeInfo(T) == .error_union) {
                    const payload = result catch |err| {
                        std.log.err("Component error: {}", .{err});
                        return .none;
                    };
                    if (@typeInfo(@TypeOf(payload)) == .optional) {
                        return payload orelse .none;
                    }
                    return payload;
                }
                return result;
            }

            fn wrapper(allocator: std.mem.Allocator, cmp_name: []const u8, props_json: ?[]const u8) zx.Component {
                _ = cmp_name;
                if (first_is_allocator and param_count == 1) {
                    return normalizeResult(func(allocator));
                }

                if (first_is_allocator and param_count == 2) {
                    const PropsType = FuncInfo.@"fn".param_types[1].?;
                    const props = if (props_json) |pj| zx.util.zxon.parse(PropsType, allocator, pj, .{}) catch std.mem.zeroes(PropsType) else std.mem.zeroes(PropsType);
                    return normalizeResult(func(allocator, props));
                }

                if (first_is_ctx_ptr) {
                    const CtxType = @typeInfo(FirstParamType).pointer.child;
                    const ctx = allocator.create(CtxType) catch @panic("OOM");
                    ctx.allocator = allocator;
                    ctx.children = null;

                    // Reset hook slots for stable order across renders.
                    if (@hasField(CtxType, "_internal")) {
                        ctx._internal = .{
                            .component_id = current_render_id,
                            .state_idx = 0,
                        };
                    }

                    if (@hasField(CtxType, "props")) {
                        const PropsFieldType = @FieldType(CtxType, "props");
                        if (PropsFieldType != void) {
                            ctx.props = if (props_json) |pj| zx.util.zxon.parse(PropsFieldType, allocator, pj, .{}) catch std.mem.zeroes(PropsFieldType) else std.mem.zeroes(PropsFieldType);
                        }
                    }

                    return normalizeResult(func(ctx));
                }

                @compileError("Unsupported component signature");
            }
        }.wrapper;
    }
};

const HandlerKey = struct {
    velement_id: u64,
    event_type: EventType,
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

const HandlerKeyContext = struct {
    pub fn hash(_: HandlerKeyContext, k: HandlerKey) u64 {
        return mixId((k.velement_id << 8) | @backingInt(k.event_type));
    }
    pub fn eql(_: HandlerKeyContext, a: HandlerKey, b: HandlerKey) bool {
        return a.velement_id == b.velement_id and a.event_type == b.event_type;
    }
};

fn IdMap(comptime K: type, comptime V: type, comptime Ctx: type) type {
    return std.HashMap(K, V, Ctx, std.hash_map.default_max_load_percentage);
}

const InitOptions = struct {};

allocator: std.mem.Allocator,
components: []const ComponentMeta,
vtrees: std.StringHashMap(VDOMTree),
id_to_velement: IdMap(u64, *vtree_mod.VElement, IdContext),
handler_registry: IdMap(HandlerKey, zx.EventHandler, HandlerKeyContext),
handler_bits: IdMap(u64, EventSet, IdContext),
/// Reused across renders to retain DomCmd capacity.
dom_cmds: dom_cmd.DomCmdBuffer,
// Mounted islands, keyed like `vtrees`.
instances: std.StringHashMap(*Instance),
// Removals leave tombstones that std.HashMap never clears; see `compactMaps`.
removed_since_rehash: usize = 0,

// Component trees live in one arena per render. The vtree keeps pointing into the
// previous render's output until the next diff, so two arenas alternate.
const RenderArenas = struct {
    arenas: [2]std.heap.ArenaAllocator,
    cur: u1 = 0,

    fn next(self: *RenderArenas) std.mem.Allocator {
        self.cur +%= 1;
        const arena = &self.arenas[self.cur];
        _ = arena.reset(.retain_capacity);
        return arena.allocator();
    }

    // State created this render may point into the current arena (e.g. an initial
    // list built with ctx.allocator), so keep it alive and start a fresh one.
    fn pinCurrent(self: *RenderArenas) void {
        self.arenas[self.cur] = std.heap.ArenaAllocator.init(self.arenas[self.cur].child_allocator);
    }

    fn deinit(self: *RenderArenas) void {
        for (&self.arenas) |*a| a.deinit();
    }
};

// A mounted island. The marker is found once at mount: re-renders patch by vnode
// id and must not rescan the document.
const Instance = struct {
    cmp: ComponentMeta,
    marker: Document.CommentMarker,
    arenas: RenderArenas,
};

/// Active component during `render` (for ComponentCtx / ifpl subscriptions).
var current_render_id: []const u8 = "";

/// Set in `renderAll` for WASM event/callback exports.
pub var global_client: ?*Client = null;

var kv_wasm: if (app_opts.feat_kv_client) zx.Kv.Wasm else void = if (app_opts.feat_kv_client) .{} else {};
var clnt = init(zx.allocator, .{});

pub fn init(allocator: std.mem.Allocator, _: InitOptions) Client {
    return .{
        .allocator = allocator,
        .components = &app.components,
        .vtrees = std.StringHashMap(VDOMTree).init(allocator),
        .id_to_velement = .init(allocator),
        .handler_registry = .init(allocator),
        .handler_bits = .init(allocator),
        .dom_cmds = dom_cmd.DomCmdBuffer.init(allocator),
        .instances = std.StringHashMap(*Instance).init(allocator),
    };
}

pub fn deinit(self: *Client) void {
    var iter = self.vtrees.iterator();
    while (iter.next()) |entry| {
        entry.value_ptr.deinit(self.allocator);
    }
    self.vtrees.deinit();
    self.id_to_velement.deinit();
    self.handler_registry.deinit();
    self.handler_bits.deinit();
    self.dom_cmds.deinit();
    var inst_iter = self.instances.valueIterator();
    while (inst_iter.next()) |inst| {
        inst.*.arenas.deinit();
        self.allocator.destroy(inst.*);
    }
    self.instances.deinit();
}

pub fn run() !void {
    @export(&mainClient, .{ .name = "mainClient" });
}

fn mainClient() callconv(.c) void {
    if (zx.platform.role != .client) return;

    if (comptime app_opts.feat_kv_client) {
        zx.kv = kv_wasm.kv();
    }
    if (comptime app_opts.feat_sqlite_client) {
        zx.db = zx.Db.Sqlite.open(zx.allocator, zx.Io.Web.io(), "db/default.db", .{}) catch |err| blk: {
            std.log.err("zx.db: {t}", .{err});
            break :blk zx.db;
        };
    }
    if (is_dev) clnt.info();
    clnt.renderAll();
}

pub fn info(self: *Client) void {
    const console = Console.init();
    defer console.deinit();

    const title_css = "background-color: #00a8cc; color: white; font-weight: bold; padding: 3px 5px;";
    const version_css = "background-color: #141414; color: white; font-weight: normal; padding: 3px 5px;";

    const format_str = self.allocator.print("%cZX%c{s}", .{zx_info.version}) catch unreachable;
    defer self.allocator.free(format_str);

    console.log(.{ js.string(format_str), js.string(title_css), js.string(version_css) });
}

pub fn renderAll(self: *Client) void {
    global_client = self;
    for (self.components) |component| {
        // An island rendered in a loop repeats its call-site id; hydrate every copy.
        var occurrence: usize = 0;
        while (true) : (occurrence += 1) {
            self.renderInstance(component, occurrence) catch |err| switch (err) {
                error.ContainerNotFound => break,
                else => {},
            };
        }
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
    const entry = try self.mountInstance(cmp, occurrence);
    try self.renderMounted(entry.key_ptr.*, entry.value_ptr.*);
}

/// Instance for the `occurrence`-th island with `cmp.id`, keyed by the bare id for
/// the first so single-instance islands keep their keys, then `id#1`, `id#2`, ...
/// The key scopes state, pending flags and the vtree to one instance.
fn mountInstance(self: *Client, cmp: ComponentMeta, occurrence: usize) !std.StringHashMap(*Instance).Entry {
    var buf: [128]u8 = undefined;
    const lookup = if (occurrence == 0) cmp.id else try std.mem.print(&buf, "{s}#{d}", .{ cmp.id, occurrence });
    if (self.instances.getEntry(lookup)) |e| return e;

    // Boundary: <!--$id--> or <!--$id {props}-->
    const marker = Document.init(self.allocator).findCommentMarker(cmp.id, occurrence) catch return error.ContainerNotFound;
    const key = if (occurrence == 0) cmp.id else try self.allocator.dupe(u8, lookup);
    const inst = try self.allocator.create(Instance);
    inst.* = .{ .cmp = cmp, .marker = marker, .arenas = .{ .arenas = .{
        .init(self.allocator),
        .init(self.allocator),
    } } };
    const gop = try self.instances.getOrPut(key);
    gop.value_ptr.* = inst;
    return .{ .key_ptr = gop.key_ptr, .value_ptr = gop.value_ptr };
}

fn renderMounted(self: *Client, key: []const u8, inst: *Instance) !void {
    const allocator = self.allocator;

    current_render_id = key;
    reactivity.active_component_id = key;
    core_vdom.current_component_owner = key;
    reactivity.state_created = false;
    const component = inst.cmp.import(inst.arenas.next(), inst.cmp.name, inst.marker.props_zon);
    reactivity.active_component_id = null;

    // Batch all DOM mutations for this render into one `__zx._flush`.
    const prev_cmds = dom_cmd.activate(&self.dom_cmds);
    defer {
        self.dom_cmds.flush();
        dom_cmd.deactivate(prev_cmds);
        self.compactMaps();
        if (reactivity.state_created) inst.arenas.pinCurrent();
    }

    const gop = try self.vtrees.getOrPut(key);
    if (gop.found_existing and areComponentsSameType(gop.value_ptr.vtree.component, component)) {
        var patches = try gop.value_ptr.diffWithComponent(allocator, component);
        defer {
            for (patches.items) |*patch| if (patch.type == .UPDATE) {
                patch.data.UPDATE.attributes.deinit();
                patch.data.UPDATE.removed_attributes.deinit(allocator);
            };
            patches.deinit(allocator);
        }
        return vtree_mod.applyPatches(allocator, self, patches, .{});
    }

    // First render, or the root changed type: rebuild and swap the marker's content.
    if (gop.found_existing) {
        self.unregisterVElement(gop.value_ptr.vtree, true);
        gop.value_ptr.deinit(allocator);
    }
    gop.value_ptr.* = VDOMTree.init(allocator, component);
    _ = try vtree_mod.createPlatformNodes(allocator, gop.value_ptr.vtree, self, .{});
    inst.marker.clearContent();
    vtree_mod.eachDomRoot(gop.value_ptr.vtree, inst.marker, Document.CommentMarker.insertVNode);
}

pub fn registerVElement(self: *Client, velement: *vtree_mod.VElement) void {
    self.registerVElementOnly(velement);
    for (velement.children.items) |child| {
        self.registerVElement(child);
    }
}

// Registers one vnode and its handlers, not its children.
pub fn registerVElementOnly(self: *Client, velement: *vtree_mod.VElement) void {
    self.id_to_velement.put(velement.id, velement) catch {};

    switch (velement.component) {
        .element => |element| {
            if (element.attributes) |attributes| {
                for (attributes) |attr| {
                    if (attr.handler) |handler| {
                        if (EventType.fromAttributeName(attr.name)) |event_type| {
                            self.registerHandler(velement.id, event_type, handler);
                        }
                    }
                }
            }
        },
        else => {},
    }
}

// Rehash the id maps once tombstones outnumber live entries, else probes grow unbounded.
fn compactMaps(self: *Client) void {
    if (self.removed_since_rehash <= self.id_to_velement.count()) return;
    self.id_to_velement.rehash();
    self.handler_registry.rehash();
    self.handler_bits.rehash();
    self.removed_since_rehash = 0;
}

pub fn registerHandler(self: *Client, velement_id: u64, event_type: EventType, handler: zx.EventHandler) void {
    const key = HandlerKey{ .velement_id = velement_id, .event_type = event_type };
    self.handler_registry.put(key, handler) catch {};
    var set = self.handler_bits.get(velement_id) orelse EventSet.empty;
    set.insert(event_type);
    self.handler_bits.put(velement_id, set) catch {};
    if (zx.platform.role == .client) {
        window.ext._registerEventHandler(velement_id, @backingInt(event_type));
    }
}

pub fn getHandler(self: *Client, velement_id: u64, event_type: EventType) ?zx.EventHandler {
    const key = HandlerKey{ .velement_id = velement_id, .event_type = event_type };
    return self.handler_registry.get(key);
}

/// `clear_js == false` when JS already dropped the handlers via `_rc`/`_rpc`.
pub fn unregisterVElement(self: *Client, velement: *vtree_mod.VElement, clear_js: bool) void {
    if (self.id_to_velement.remove(velement.id)) self.removed_since_rehash += 1;

    if (self.handler_bits.fetchRemove(velement.id)) |entry| {
        var it = entry.value.iterator();
        while (it.next()) |event_type| {
            _ = self.handler_registry.remove(.{ .velement_id = velement.id, .event_type = event_type });
        }
    }

    if (clear_js and zx.platform.role == .client) {
        window.ext._clearEventHandlers(velement.id);
    }

    for (velement.children.items) |child| {
        self.unregisterVElement(child, clear_js);
    }
}

pub fn getVElementById(self: *Client, id: u64) ?*vtree_mod.VElement {
    return self.id_to_velement.get(id);
}

/// `event_ref` is a JS handle to the event object. Returns true if a handler ran.
pub fn dispatchEvent(self: *Client, velement_id: u64, event_type: EventType, event_ref: u32) bool {
    if (self.getHandler(velement_id, event_type)) |handler| {
        const event_context = zx.client.Event.init(event_ref);
        handler.callback(handler.context, event_context);
        return true;
    }
    return false;
}

pub fn dispatchEventByName(self: *Client, velement_id: u64, event_type_name: []const u8, event_ref: u32) bool {
    const event_type = std.meta.stringToEnum(EventType, event_type_name) orelse return false;
    return self.dispatchEvent(velement_id, event_type, event_ref);
}

export fn __zx_eventbridge(velement_id: u64, event_type_id: u8, event_ref: u32) void {
    if (zx.platform.role != .client) return;
    if (global_client) |client| {
        const event_type: EventType = @fromBackingInt(@intCast(event_type_id));
        _ = client.dispatchEvent(velement_id, event_type, event_ref);
    }
}

/// Browser `std.log` sink via `__zx._log`.
pub fn logFn(
    comptime message_level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    const level: u8 = switch (message_level) {
        .err => 0,
        .warn => 1,
        .info => 2,
        .debug => 3,
    };
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    const msg = zx.allocator.print(prefix ++ format, args) catch return;
    defer zx.allocator.free(msg);
    @import("window/extern.zig")._log(level, msg.ptr, msg.len);
}
