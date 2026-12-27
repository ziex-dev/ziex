//! Panel side of the inspected page: highlight, focus, element picker, navigation
//! sync and live reload. Inside the extension, evals go through the devtools page
//! (extension/devtools.ts), since Safari kills a panel that calls devtools APIs itself.
const std = @import("std");
const zx = @import("zx");
const data = @import("data.zig");
const api = @import("api.zig");
const tree = @import("tree.zig");
const components = @import("components_data.zig");
const routes = @import("routes/store.zig");
const stats = @import("app/stats.zig");
const network = @import("network/store.zig");
const storage_store = @import("storage/store.zig");
const services = @import("services/store.zig");
const bundle = @import("bundle/store.zig");

const js = zx.client.js;
const web = zx.client.web;
const gpa = zx.allocator;
const is_client = zx.platform.role == .client;

const helper = @embedFile("inspected.js");

var initialized = false;
/// Set only inside the extension.
var inspected_tab: ?i64 = null;

pub fn init() void {
    if (!is_client or initialized) return;
    initialized = true;

    const win = web.window();
    win.addEventListener("blur", js.Callback.fromFn(onBlur, .{}), null);
    win.addEventListener("keydown", js.Callback.fromFn(onKeydown, .{}), null);

    if (chrome(&.{ "devtools", "inspectedWindow" })) |iw| {
        defer iw.deinit();
        if (iw.get(?f64, "tabId") catch null) |id| inspected_tab = @intFromFloat(id);
    }
    if (inspected_tab != null) {
        if (chrome(&.{ "runtime", "onMessage" })) |on_message| {
            defer on_message.deinit();
            on_message.call(void, "addListener", .{js.Callback.fromFn(onRuntimeMessage, .{})}) catch {};
        }
        // `?host=`/`?port=` wins over the inspected page.
        if (!data.host_from_url) _ = eval(call("location", .{}), onLocation);
    }
    connectDevSocket();
}

/// `chrome.<path...>`, or null outside the extension.
fn chrome(path: []const []const u8) ?js.Object {
    var obj = (js.global.get(?js.Object, "chrome") catch null) orelse return null;
    for (path) |name| {
        const next = (obj.get(?js.Object, name) catch null) orelse {
            obj.deinit();
            return null;
        };
        obj.deinit();
        obj = next;
    }
    return obj;
}

// --- Evaluating in the inspected page ---

const EvalRequest = struct { type: []const u8 = "zx-eval", tabId: i64, expression: []const u8 };

/// `helper.method(args...)` with JSON-encoded args; caller frees.
fn call(comptime method: []const u8, args: anytype) ?[]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.print("{s}.{s}(", .{ helper, method }) catch return null;
    inline for (args, 0..) |arg, i| {
        if (i > 0) w.writeAll(", ") catch return null;
        std.json.Stringify.value(arg, .{}, w) catch return null;
    }
    w.writeAll(")") catch return null;
    return out.toOwnedSlice() catch null;
}

/// Evaluates `expression` (owned, freed here) and passes what it returned, as a
/// string, to `on_result`. False when there's no inspected page to eval in.
fn eval(expression: ?[]u8, comptime on_result: ?fn (?[]const u8) void) bool {
    const expr = expression orelse return false;
    defer gpa.free(expr);
    const tab = inspected_tab orelse return false;
    const runtime = chrome(&.{"runtime"}) orelse return false;
    defer runtime.deinit();

    const S = struct {
        fn done(args: []const js.Value) void {
            const f = on_result orelse return;
            // `{ result } | { error }`, or the rejection when the devtools page is gone.
            if (args.len == 0 or args[0].typeOf() != .object) return f(null);
            const response: js.Object = .{ .value = args[0] };
            const result = response.getAlloc(?js.String, gpa, "result") catch null;
            defer if (result) |r| gpa.free(r);
            f(result);
        }
    };
    const request: EvalRequest = .{ .tabId = tab, .expression = expr };
    const promise: web.Promise = .{ .h = runtime.call(js.Value, "sendMessage", .{request}) catch return false };
    defer promise.deinit();
    // Only one of the two runs, and `once` releases it.
    const done = js.Callback.fromFn(S.done, .{ .once = true });
    promise.then(done, done);
    return true;
}

// --- Highlight and focus ---

// Hover fires faster than evals round-trip, so only the latest highlight is sent.
var pending_highlight: ?[]u8 = null;
var highlight_in_flight = false;

fn highlight(selector: ?[]const u8, occurrence: usize) void {
    if (pending_highlight) |old| gpa.free(old);
    pending_highlight = call("highlight", .{ selector, occurrence });
    sendHighlight();
}

fn sendHighlight() void {
    if (highlight_in_flight) return;
    const next = pending_highlight orelse return;
    pending_highlight = null;
    highlight_in_flight = eval(next, onHighlighted);
}

fn onHighlighted(_: ?[]const u8) void {
    highlight_in_flight = false;
    sendHighlight();
}

var hovered: ?[]u8 = null;

/// Highlights the tree node `id` in the inspected page.
pub fn hover(id: []const u8) void {
    if (picking) return;
    if (hovered) |h| if (std.mem.eql(u8, h, id)) return;
    const comp = tree.findComponentById(components.components, id) orelse return;
    if (comp.selector.len == 0) return;
    const owned = gpa.dupe(u8, id) catch return;
    if (hovered) |h| gpa.free(h);
    hovered = owned;
    highlight(comp.selector, comp.occurrence);
}

pub fn unhover() void {
    gpa.free(hovered orelse return);
    hovered = null;
    highlight(null, 0);
}

/// Scrolls the tree node `id` into view in the inspected page.
pub fn focus(id: []const u8) void {
    const comp = tree.findComponentById(components.components, id) orelse return;
    if (comp.selector.len == 0) return;
    _ = eval(call("focus", .{ comp.selector, comp.occurrence }), null);
}

fn onBlur(_: []const js.Value) void {
    unhover();
}

// --- Element picker ---

pub var picking = false;
var poll_timer: ?struct { id: i32, callback: js.Callback } = null;
var poll_in_flight = false;

pub fn togglePick() void {
    if (picking) stopPicking() else startPicking();
}

fn startPicking() void {
    if (picking or inspected_tab == null) return;
    unhover();
    if (!eval(call("pick", .{true}), null)) return;
    picking = true;
    const callback = js.Callback.fromFn(poll, .{});
    poll_timer = .{ .id = web.window().setInterval(callback, 120, .{}), .callback = callback };
    zx.client.rerender();
}

fn stopPicking() void {
    if (!picking) return;
    picking = false;
    if (poll_timer) |t| {
        web.window().clearInterval(t.id);
        t.callback.release();
        poll_timer = null;
    }
    _ = eval(call("pick", .{false}), null);
    zx.client.rerender();
}

fn poll(_: []const js.Value) void {
    if (poll_in_flight) return;
    poll_in_flight = eval(call("poll", .{}), onPoll);
}

const Picked = struct {
    cancelled: bool = false,
    chain: []const struct { selector: []const u8, occurrence: usize } = &.{},
};

fn onPoll(result: ?[]const u8) void {
    poll_in_flight = false;
    const json = result orelse return;
    const parsed = std.json.parseFromSlice(Picked, gpa, json, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    if (!parsed.value.cancelled) {
        // The deepest picked element that's in the tree as shown.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const shown = tree.filterNativeElements(arena.allocator(), components.components);
        for (parsed.value.chain) |item| {
            const comp = findBySelector(shown, item.selector, item.occurrence) orelse continue;
            select(comp.id);
            break;
        }
    }
    stopPicking();
}

fn findBySelector(comps: []const data.Component, selector: []const u8, occurrence: usize) ?data.Component {
    for (comps) |comp| {
        if (comp.occurrence == occurrence and std.mem.eql(u8, comp.selector, selector)) return comp;
        if (findBySelector(comp.children, selector, occurrence)) |found| return found;
    }
    return null;
}

fn select(id: []const u8) void {
    components.setSelected(gpa.dupe(u8, id) catch return);
    focus(id);
    zx.client.rerender();

    var buf: [128]u8 = undefined;
    const dom_id = std.mem.print(&buf, "node-{s}", .{id}) catch return;
    const doc = web.document();
    defer doc.deinit();
    const el = doc.getElementById(dom_id) orelse return;
    defer el.deinit();
    el.scrollIntoView(.{ .block = "nearest", .@"inline" = "nearest" }).deinit();
}

fn onKeydown(args: []const js.Value) void {
    if (!picking or args.len == 0) return;
    const event: js.Object = .{ .value = args[0] };
    const key = event.getAlloc(?js.String, gpa, "key") catch return;
    defer if (key) |k| gpa.free(k);
    if (key) |k| if (std.mem.eql(u8, k, "Escape")) stopPicking();
}

// --- Browser storage ---

// Whether there is an inspected page to eval in.
pub fn inspecting() bool {
    return inspected_tab != null;
}

const StorageCall = struct { id: u32, polls_left: u32 = 200 };

var storage_calls: std.ArrayList(StorageCall) = .empty;
var storage_timer: ?struct { id: i32, callback: js.Callback } = null;
var storage_poll_in_flight = false;

// Runs a storage request in the inspected page; the answer goes to the explorer's
// `client.receive`. Evals can't return promises, so finished ones are polled for.
pub fn storage(id: u32, json: []const u8) bool {
    if (inspected_tab == null) return false;
    storage_calls.append(gpa, .{ .id = id }) catch return false;
    if (!eval(call("storage", .{ id, json }), null)) {
        _ = storage_calls.pop();
        return false;
    }
    if (storage_timer == null) {
        const callback = js.Callback.fromFn(pollStorage, .{});
        storage_timer = .{ .id = web.window().setInterval(callback, 50, .{}), .callback = callback };
    }
    return true;
}

fn pollStorage(_: []const js.Value) void {
    if (storage_poll_in_flight) return;
    storage_poll_in_flight = eval(call("storageResults", .{}), onStorageResults);
}

fn onStorageResults(result: ?[]const u8) void {
    storage_poll_in_flight = false;
    if (result) |json| receiveStorage(json);

    // A navigation drops the page's answers, so none waits forever.
    var i: usize = 0;
    while (i < storage_calls.items.len) {
        const c = &storage_calls.items[i];
        c.polls_left -= 1;
        if (c.polls_left > 0) {
            i += 1;
            continue;
        }
        const id = storage_calls.swapRemove(i).id;
        storage_store.explorer.client.receive(id, null);
    }
    if (storage_calls.items.len > 0) return;
    const timer = storage_timer orelse return;
    storage_timer = null;
    web.window().clearInterval(timer.id);
    timer.callback.release();
}

fn receiveStorage(json: []const u8) void {
    const Done = struct { id: u32, body: []const u8 };
    const parsed = std.json.parseFromSlice([]const Done, gpa, json, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    for (parsed.value) |done| {
        for (storage_calls.items, 0..) |c, i| if (c.id == done.id) {
            _ = storage_calls.swapRemove(i);
            break;
        };
        storage_store.explorer.client.receive(done.id, done.body);
    }
}

// --- Navigation ---

/// Sends the inspected page to `path`; false outside the extension.
pub fn navigate(path: []const u8) bool {
    init();
    if (inspected_tab == null) return false;
    const encoded = std.json.Stringify.valueAlloc(gpa, path, .{}) catch return false;
    defer gpa.free(encoded);
    return eval(gpa.print("location.pathname = {s}", .{encoded}) catch null, null);
}

/// `{ type: "zx-panel-navigation", tabId, href }`, forwarded by extension/devtools.ts.
fn onRuntimeMessage(args: []const js.Value) void {
    if (args.len == 0 or args[0].typeOf() != .object) return;
    const msg: js.Object = .{ .value = args[0] };
    const kind = msg.getAlloc(?js.String, gpa, "type") catch return;
    defer if (kind) |k| gpa.free(k);
    if (!std.mem.eql(u8, kind orelse return, "zx-panel-navigation")) return;
    const tab = msg.get(?f64, "tabId") catch return;
    if (tab == null or @as(i64, @intFromFloat(tab.?)) != inspected_tab) return;

    // A navigation drops the page's picker listeners and overlay.
    stopPicking();
    unhover();
    const href = msg.getAlloc(?js.String, gpa, "href") catch null;
    defer if (href) |h| gpa.free(h);
    const load = msg.get(?bool, "load") catch null;
    if (href) |h| if (splitUrl(h)) |url| {
        if (load orelse false) network.navigated(url.path);
        return setLocation(url.origin, url.path);
    };
    _ = eval(call("location", .{}), onLocation);
}

fn onLocation(result: ?[]const u8) void {
    const json = result orelse return;
    const Location = struct { origin: []const u8 = "", pathname: []const u8 = "/" };
    const parsed = std.json.parseFromSlice(Location, gpa, json, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    setLocation(parsed.value.origin, parsed.value.pathname);
}

fn setLocation(origin: []const u8, path: []const u8) void {
    if (origin.len == 0) return;
    const p = if (path.len == 0) "/" else path;
    if (std.mem.eql(u8, origin, data.host) and std.mem.eql(u8, p, data.current_path)) return;
    if (!std.mem.eql(u8, origin, data.host)) data.setHost(gpa.dupe(u8, origin) catch return);
    data.setPath(gpa.dupe(u8, p) catch return);
    refresh();
}

/// Origin and path of an absolute URL.
fn splitUrl(href: []const u8) ?struct { origin: []const u8, path: []const u8 } {
    const scheme_end = std.mem.find(u8, href, "://") orelse return null;
    const rest = href[scheme_end + 3 ..];
    const host_len = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    const origin = href[0 .. scheme_end + 3 + host_len];
    const tail = href[origin.len..];
    const path = tail[0 .. std.mem.findAny(u8, tail, "?#") orelse tail.len];
    return .{ .origin = origin, .path = if (path.len == 0) "/" else path };
}

/// Refetches everything for the current host and path.
pub fn refresh() void {
    components.invalidate();
    routes.invalidate();
    stats.invalidate();
    network.invalidate();
    storage_store.invalidate();
    services.invalidate();
    bundle.invalidate();
    zx.client.rerender();
}

// --- Dev server ---

/// Dev server endpoints only exist on local `zx dev` hosts (also all the extension CSP allows).
pub fn isLocalHost() bool {
    var host = data.host;
    if (std.mem.find(u8, host, "://")) |i| host = host[i + 3 ..];
    const name = host[0 .. std.mem.findAny(u8, host, ":/") orelse host.len];
    return std.mem.eql(u8, name, "localhost") or std.mem.eql(u8, name, "127.0.0.1");
}

pub fn openInEditor(file: []const u8, line: u32) void {
    if (!isLocalHost()) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const url = api.openInEditorUrl(arena.allocator(), file, line) orelse return;
    var client: zx.http.Client = .{ .io = zx.io.default(), .allocator = gpa };
    client.fetchThen(.{ .url = url }, {}, ignoreResponse);
}

fn ignoreResponse(_: void, _: zx.http.Client.Error!zx.http.Client.Result) void {}

// Refreshes the panel when the inspected app rebuilds.
var socket: ?zx.websocket.Client = null;
var socket_url: ?[]u8 = null;
var retry: ?struct { id: i32, callback: js.Callback } = null;

/// Reconnects for a new host.
pub fn hostChanged() void {
    if (initialized) connectDevSocket();
}

fn connectDevSocket() void {
    disconnectDevSocket();
    if (!isLocalHost()) return;
    const host = data.host;
    const url = if (std.mem.startsWith(u8, host, "https://"))
        gpa.print("wss://{s}/.well-known/_zx/devsocket", .{host[8..]})
    else if (std.mem.startsWith(u8, host, "http://"))
        gpa.print("ws://{s}/.well-known/_zx/devsocket", .{host[7..]})
    else
        gpa.print("ws://{s}/.well-known/_zx/devsocket", .{host});
    socket_url = url catch return;
    socket = .{ .io = zx.io.default(), .allocator = gpa };
    const s = &socket.?;
    s.onmessage = &onDevMessage;
    s.onclose = &onDevClose;
    s.connect(.{ .url = socket_url.? }) catch scheduleRetry();
}

fn disconnectDevSocket() void {
    if (retry) |r| {
        web.window().clearTimeout(r.id);
        r.callback.release();
        retry = null;
    }
    if (socket) |*s| {
        s.onclose = null;
        s.deinit();
        socket = null;
    }
    if (socket_url) |u| gpa.free(u);
    socket_url = null;
}

fn onDevMessage(_: *zx.websocket.Client, event: zx.websocket.MessageEvent) void {
    const text = event.text() orelse return;
    const Msg = struct { type: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Msg, gpa, text, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const kind = parsed.value.type;
    if (std.mem.eql(u8, kind, "reload") or std.mem.eql(u8, kind, "clear") or std.mem.eql(u8, kind, "asset_update")) refresh();
}

fn onDevClose(_: *zx.websocket.Client, _: zx.websocket.CloseEvent) void {
    scheduleRetry();
}

fn scheduleRetry() void {
    if (retry != null) return;
    const callback = js.Callback.fromFn(onRetry, .{ .once = true });
    retry = .{ .id = web.window().setTimeout(callback, 2000, .{}), .callback = callback };
}

fn onRetry(_: []const js.Value) void {
    // `once` already released it.
    retry = null;
    connectDevSocket();
}
