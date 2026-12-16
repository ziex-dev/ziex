// The dev overlay: build status, build errors and this page's request trace, in a shadow root on
// <html>. Follows the dev server's socket and morphs rebuilt pages in place. Compiled into the
// client wasm in dev builds only (`Client.main`).
const std = @import("std");
const js = @import("../../runtime/client/js.zig");
const trace = @import("trace.zig");
const morph = @import("morph.zig");
const view = @import("view.zig");

const gpa = @import("../../root.zig").allocator;
const host_id = "__$dev-overlay";
const socket_path = "/.well-known/_zx/devsocket";
const telemetry_path = "/.well-known/_zx/devtool?telemetry&trace=";
const hidden_key = "zx-dev-hidden";
const snapshot_key = "zx-dev-snapshot";
const retry_limit = 10;
const max_steps = 400;

pub const Status = enum { connecting, connected, reconnecting, building, failed };
pub const View = enum { closed, menu, build, errors, trace };

pub const Diagnostic = struct {
    file: []const u8 = "",
    line: u32 = 0,
    col: u32 = 0,
    kind: Kind = .@"error",
    message: []const u8 = "",
    source: ?[]const u8 = null,
    source_html: ?[]const u8 = null,

    pub const Kind = enum { @"error", warning, note };
};

pub const Step = struct {
    name: []const u8 = "",
    status: Result = .success,
    ms: u64 = 0,

    pub const Result = enum { success, failure, skipped };
};

const Notification = struct {
    type: enum { connected, reload, @"error", clear, building, progress, summary, asset_update },
    message: ?[]const u8 = null,
    diagnostics: ?[]const Diagnostic = null,
    files: ?[]const []const u8 = null,
    progress: ?Progress = null,
    steps: ?[]const Step = null,
    duration_ms: ?u64 = null,
    running: ?bool = null,

    const Progress = struct {
        step: ?[]const u8 = null,
        completed: u32 = 0,
        total: u32 = 0,
        finished: ?Step = null,
        phase: ?Phase = null,
    };

    const Phase = struct {
        name: []const u8 = "",
        completed: u32 = 0,
        total: u32 = 0,
    };
};

// What the next runtime's overlay starts from, so a rebuild doesn't redraw it from scratch.
const Snapshot = struct {
    view: View = .closed,
    last_build_ms: ?i64 = null,
    finished: ?Finished = null,
    steps: []const Step = &.{},
};

pub const Finished = struct { at: i64, ok: bool };

pub const Trace = union(enum) {
    none,
    loading,
    missing,
    loaded: trace.Trace,
};

pub const State = struct {
    started: bool = false,
    hidden: bool = false,
    doc: js.Object = undefined,
    host: js.Object = undefined,
    root: js.Object = undefined,
    ui: js.Object = undefined,
    ws: ?js.Object = null,
    on_open: js.Value = .undefined,
    on_message: js.Value = .undefined,
    on_close: js.Value = .undefined,
    on_click: js.Value = .undefined,
    on_key: js.Value = .undefined,
    on_visibility: js.Value = .undefined,
    reconnect_timer: ?f64 = null,
    // The build that just ended; the badge shows its result for a moment.
    finished: ?Finished = null,
    done_timer: ?f64 = null,
    ever_connected: bool = false,
    status: Status = .connecting,
    view: View = .closed,
    errors_arena: std.heap.ArenaAllocator = .init(gpa),
    errors: []const Diagnostic = &.{},
    errors_json: []const u8 = "",
    dismissed: bool = false,
    // A message that came while the tab was hidden.
    pending: ?[]u8 = null,
    trace_id: ?[32]u8 = null,
    build_started: i64 = 0,
    build_completed: u32 = 0,
    build_total: u32 = 0,
    build_step: [96]u8 = undefined,
    build_step_len: usize = 0,
    // What the step is doing, e.g. `Linking` 40/90; `build_phase_total` 0 when unknown.
    build_phase: [96]u8 = undefined,
    build_phase_len: usize = 0,
    build_phase_completed: u32 = 0,
    build_phase_total: u32 = 0,
    last_build_ms: ?i64 = null,
    steps_arena: std.heap.ArenaAllocator = .init(gpa),
    steps: std.ArrayList(Step) = .empty,
    shortcut: []const u8 = "Alt+Shift+D",
    trace_arena: std.heap.ArenaAllocator = .init(gpa),
    trace: Trace = .none,
    refresh_attempt: u8 = 0,
    last_html_hash: u64 = 0,

    pub fn buildStep(self: *const State) []const u8 {
        return self.build_step[0..self.build_step_len];
    }

    pub fn buildPhase(self: *const State) []const u8 {
        return self.build_phase[0..self.build_phase_len];
    }
};

var s: State = .{};

pub fn start() void {
    if (s.started) return;
    startOrFail() catch |err| std.log.warn("zx dev overlay: {t}", .{err});
}

fn startOrFail() !void {
    s.doc = try js.global.get(js.Object, "document");
    // Kept from the previous runtime so the overlay doesn't blink across a reinit.
    if (try s.doc.call(?js.Object, "getElementById", .{js.string(host_id)})) |host| {
        s.host = host;
        s.root = try host.get(js.Object, "shadowRoot");
        s.ui = try s.root.get(js.Object, "lastElementChild");
    } else try mount();

    s.on_open = js.Value.init(js.Callback.fromFn(onOpen, .{}));
    s.on_message = js.Value.init(js.Callback.fromFn(onMessage, .{}));
    s.on_close = js.Value.init(js.Callback.fromFn(onClose, .{}));
    s.on_click = js.Value.init(js.Callback.fromFn(onClick, .{}));
    s.on_key = js.Value.init(js.Callback.fromFn(onKey, .{}));
    s.on_visibility = js.Value.init(js.Callback.fromFn(onVisibility, .{}));
    try s.root.call(void, "addEventListener", .{ js.string("click"), s.on_click });
    try s.doc.call(void, "addEventListener", .{ js.string("keydown"), s.on_key });
    try s.doc.call(void, "addEventListener", .{ js.string("visibilitychange"), s.on_visibility });

    s.trace_id = navigationTraceId();
    s.hidden = storageHas(hidden_key);
    if (isApple()) s.shortcut = "\u{2325}\u{21E7}D";
    restore();
    s.started = true;
    scheduleDone();
    connect();
    render();
}

fn mount() !void {
    s.host = try s.doc.call(js.Object, "createElement", .{js.string("zx-dev")});
    try s.host.set("id", js.string(host_id));
    s.root = try s.host.call(js.Object, "attachShadow", .{.{ .mode = "open" }});
    const sheet = try s.doc.call(js.Object, "createElement", .{js.string("style")});
    defer sheet.deinit();
    try sheet.set("textContent", js.string(view.css));
    try s.root.call(void, "appendChild", .{sheet});
    s.ui = try s.doc.call(js.Object, "createElement", .{js.string("div")});
    try s.root.call(void, "appendChild", .{s.ui});
    const html = try s.doc.get(js.Object, "documentElement");
    defer html.deinit();
    try html.call(void, "appendChild", .{s.host});
}

// Detaches this runtime from JS; the overlay's DOM stays for the next one.
fn teardown() void {
    if (!s.started) return;
    s.started = false;
    if (s.ws) |ws| {
        inline for (.{ "onopen", "onmessage", "onclose" }) |name| ws.set(name, null) catch {};
        ws.call(void, "close", .{}) catch {};
        ws.deinit();
        s.ws = null;
    }
    inline for (.{ s.reconnect_timer, s.done_timer }) |timer| if (timer) |id| js.global.call(void, "clearTimeout", .{id}) catch {};
    s.root.call(void, "removeEventListener", .{ js.string("click"), s.on_click }) catch {};
    s.doc.call(void, "removeEventListener", .{ js.string("keydown"), s.on_key }) catch {};
    s.doc.call(void, "removeEventListener", .{ js.string("visibilitychange"), s.on_visibility }) catch {};
}

fn keep() void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const snapshot: Snapshot = .{
        .view = if (s.view == .errors) .closed else s.view,
        .last_build_ms = s.last_build_ms,
        .finished = s.finished,
        .steps = s.steps.items,
    };
    std.json.Stringify.value(snapshot, .{}, &aw.writer) catch return;
    storageSet(snapshot_key, aw.written());
}

fn restore() void {
    const json = storageGet(snapshot_key) orelse return;
    defer gpa.free(json);
    storageRemove(snapshot_key);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const snapshot = std.json.parseFromSliceLeaky(Snapshot, arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch return;
    s.view = snapshot.view;
    s.last_build_ms = snapshot.last_build_ms;
    s.finished = snapshot.finished;
    for (snapshot.steps) |step| addStep(step);
}

fn connect() void {
    s.reconnect_timer = null;
    const location = js.global.get(js.Object, "location") catch return;
    defer location.deinit();
    const protocol = location.getAlloc(js.String, gpa, "protocol") catch return;
    defer gpa.free(protocol);
    const host = location.getAlloc(js.String, gpa, "host") catch return;
    defer gpa.free(host);
    var buf: [256]u8 = undefined;
    const scheme = if (std.mem.eql(u8, protocol, "https:")) "wss:" else "ws:";
    const url = std.mem.print(&buf, "{s}//{s}{s}", .{ scheme, host, socket_path }) catch return;

    const ctor = js.global.get(js.Object, "WebSocket") catch return;
    defer ctor.deinit();
    const ws = ctor.new(.{js.string(url)}) catch return;
    ws.set("onopen", s.on_open) catch {};
    ws.set("onmessage", s.on_message) catch {};
    ws.set("onclose", s.on_close) catch {};
    s.ws = ws;
}

fn onOpen(_: []const js.Value) void {
    // Back after a dev server restart: the page may be stale.
    if (s.ever_connected) refresh();
    s.ever_connected = true;
    setStatus(.connected);
}

fn onClose(_: []const js.Value) void {
    if (s.ws) |ws| ws.deinit();
    s.ws = null;
    setStatus(.reconnecting);
    s.reconnect_timer = js.global.call(f64, "setTimeout", .{ js.Callback.fromFn(onReconnect, .{ .once = true }), 1000 }) catch null;
}

fn onReconnect(_: []const js.Value) void {
    connect();
}

fn onMessage(args: []const js.Value) void {
    if (args.len == 0) return;
    const event: js.Object = .{ .value = args[0] };
    const data = event.getAlloc(js.String, gpa, "data") catch return;
    if (tabHidden()) {
        if (s.pending) |p| gpa.free(p);
        s.pending = data;
        return;
    }
    defer gpa.free(data);
    handle(data);
}

fn onVisibility(_: []const js.Value) void {
    if (tabHidden()) return;
    const data = s.pending orelse return;
    s.pending = null;
    defer gpa.free(data);
    handle(data);
}

fn handle(data: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const msg = std.json.parseFromSliceLeaky(Notification, arena.allocator(), data, .{ .ignore_unknown_fields = true }) catch return;
    switch (msg.type) {
        .connected => setStatus(if (s.errors.len > 0) .failed else .connected),
        .reload => {
            buildDone(true);
            clearErrors();
            setStatus(.connected);
            refresh();
        },
        .@"error" => {
            buildDone(false);
            showErrors(data);
        },
        .clear => {
            buildDone(true);
            clearErrors();
            setStatus(.connected);
        },
        .building => {
            buildStarted();
            if (s.view == .errors) s.view = .closed;
            setStatus(.building);
        },
        .summary => {
            clearSteps();
            for (msg.steps orelse &.{}) |step| addStep(step);
            if (msg.running orelse false) {
                if (s.status != .building) {
                    s.build_started = now();
                    s.status = .building;
                }
            } else if (msg.duration_ms) |ms| {
                s.last_build_ms = @intCast(ms);
            }
            render();
        },
        .progress => {
            if (s.status != .building) buildStarted();
            const p = msg.progress orelse return;
            if (p.finished) |step| addStep(step);
            s.build_completed = p.completed;
            s.build_total = p.total;
            const step = p.step orelse "";
            s.build_step_len = @min(step.len, s.build_step.len);
            @memcpy(s.build_step[0..s.build_step_len], step[0..s.build_step_len]);
            const phase = p.phase orelse Notification.Phase{};
            s.build_phase_len = @min(phase.name.len, s.build_phase.len);
            @memcpy(s.build_phase[0..s.build_phase_len], phase.name[0..s.build_phase_len]);
            s.build_phase_completed = phase.completed;
            s.build_phase_total = phase.total;
            setStatus(.building);
        },
        .asset_update => {
            buildDone(true);
            clearErrors();
            setStatus(.connected);
            const files = msg.files orelse &.{};
            reloadAssets(files);
            // Stylesheets and images swap in place; anything else (a script) needs the page again.
            for (files) |f| if (!swappable(f)) return reload();
        },
    }
}

fn clearSteps() void {
    s.steps = .empty;
    _ = s.steps_arena.reset(.retain_capacity);
}

fn addStep(step: Step) void {
    if (s.steps.items.len >= max_steps) return;
    const a = s.steps_arena.allocator();
    const name = a.dupe(u8, step.name) catch return;
    s.steps.append(a, .{ .name = name, .status = step.status, .ms = step.ms }) catch {};
}

fn buildStarted() void {
    clearSteps();
    s.finished = null;
    s.build_started = now();
    s.build_completed = 0;
    s.build_total = 0;
    s.build_step_len = 0;
    s.build_phase_len = 0;
}

fn buildDone(ok: bool) void {
    if (s.build_started == 0) return;
    s.last_build_ms = now() - s.build_started;
    s.build_started = 0;
    s.finished = .{ .at = now(), .ok = ok };
    scheduleDone();
}

// Re-renders when the result should leave, and once it's gone; a failure then opens the errors.
fn scheduleDone() void {
    if (s.done_timer) |id| js.global.call(void, "clearTimeout", .{id}) catch {};
    s.done_timer = null;
    const f = s.finished orelse return;
    const since = now() - f.at;
    const show = view.showMs(f.ok);
    const total = show + view.leave_ms;
    if (since >= total) {
        s.finished = null;
        if (!f.ok and s.view == .closed and !s.dismissed) s.view = .errors;
        return;
    }
    const wait = if (since < show) show - since else total - since;
    s.done_timer = js.global.call(f64, "setTimeout", .{ js.Callback.fromFn(onDoneTimer, .{ .once = true }), wait }) catch null;
}

fn onDoneTimer(_: []const js.Value) void {
    s.done_timer = null;
    scheduleDone();
    render();
}

fn showErrors(data: []const u8) void {
    if (std.mem.eql(u8, data, s.errors_json)) return setStatus(.failed);
    clearErrors();
    const a = s.errors_arena.allocator();
    s.errors_json = a.dupe(u8, data) catch "";
    const msg = std.json.parseFromSliceLeaky(Notification, a, s.errors_json, .{ .ignore_unknown_fields = true }) catch return;
    s.errors = msg.diagnostics orelse if (msg.message) |m|
        a.dupe(Diagnostic, &.{.{ .message = m }}) catch &.{}
    else
        &.{};
    s.dismissed = false;
    // After a build, the badge shows the failure first; `scheduleDone` opens the panel.
    if (s.finished == null) s.view = .errors;
    setStatus(.failed);
}

fn clearErrors() void {
    _ = s.errors_arena.reset(.retain_capacity);
    s.errors = &.{};
    s.errors_json = "";
    if (s.view == .errors) s.view = .closed;
}

fn setStatus(status: Status) void {
    s.status = status;
    render();
}

// Fetches the page again and morphs it in, then hands over to a fresh runtime.
fn refresh() void {
    const href = locationHref() orelse return reload();
    defer gpa.free(href);
    const init = .{ .cache = "no-store", .headers = .{ .Accept = "text/html" } };
    const promise = js.global.call(js.Object, "fetch", .{ js.string(href), init }) catch return reload();
    then(promise, onRefreshResponse, onRefreshFailed);
}

fn onRefreshResponse(args: []const js.Value) void {
    const res: js.Object = .{ .value = args[0] };
    if (!(res.get(bool, "ok") catch false)) return onRefreshFailed(&.{});
    if (res.get(js.Object, "headers")) |headers| {
        defer headers.deinit();
        if (headers.callAlloc(?js.String, gpa, "get", .{js.string("server-timing")}) catch null) |timing| {
            defer gpa.free(timing);
            s.trace_id = traceIdFromServerTiming(timing);
            s.trace = .none;
        }
    } else |_| {}
    const text = res.call(js.Object, "text", .{}) catch return onRefreshFailed(&.{});
    then(text, onRefreshHtml, onRefreshFailed);
}

fn onRefreshHtml(args: []const js.Value) void {
    const html = args[0].string(gpa) catch return onRefreshFailed(&.{});
    defer gpa.free(html);
    s.refresh_attempt = 0;
    const hash = std.hash.Wyhash.hash(0, html);
    if (hash == s.last_html_hash) return;
    s.last_html_hash = hash;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    applyHtml(arena.allocator(), html) catch return reload();
    reinit();
}

fn applyHtml(a: std.mem.Allocator, html: []const u8) !void {
    const ctor = try js.global.get(js.Object, "DOMParser");
    defer ctor.deinit();
    const parser = try ctor.new(.{});
    defer parser.deinit();
    const next = try parser.call(js.Object, "parseFromString", .{ js.string(html), js.string("text/html") });
    defer next.deinit();
    try morph.document(a, s.doc, next, isOverlay);
}

fn onRefreshFailed(_: []const js.Value) void {
    if (s.refresh_attempt >= retry_limit) return reload();
    s.refresh_attempt += 1;
    _ = js.global.call(f64, "setTimeout", .{ js.Callback.fromFn(onRetry, .{ .once = true }), 200 }) catch reload();
}

fn onRetry(_: []const js.Value) void {
    refresh();
}

fn isOverlay(node: js.Object) bool {
    const id = (node.getAlloc(?js.String, gpa, "id") catch null) orelse return false;
    defer gpa.free(id);
    return std.mem.eql(u8, id, host_id);
}

// Cache-busts stylesheets, or else images, whose path ends with one of `files` (all when empty).
fn reloadAssets(files: []const []const u8) void {
    const stamp = now();
    _ = bust("link[rel=\"stylesheet\"]", "href", files, stamp);
    _ = bust("img,source", "src", files, stamp);
}

// A dir (`/assets/`) stands for the stylesheets and images under it.
fn swappable(file: []const u8) bool {
    const exts = [_][]const u8{ "/", ".css", ".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".avif", ".ico" };
    for (exts) |ext| if (std.mem.endsWith(u8, file, ext)) return true;
    return false;
}

fn bust(selector: []const u8, attr: []const u8, files: []const []const u8, stamp: i64) bool {
    const list = s.doc.call(js.Object, "querySelectorAll", .{js.string(selector)}) catch return false;
    defer list.deinit();
    const n = list.get(usize, "length") catch 0;
    var changed = false;
    for (0..n) |i| {
        const el: js.Object = .{ .value = list.value.at(i) };
        defer el.deinit();
        const value = (el.callAlloc(?js.String, gpa, "getAttribute", .{js.string(attr)}) catch null) orelse continue;
        defer gpa.free(value);
        const query = std.mem.findScalar(u8, value, '?');
        const path = value[0 .. query orelse value.len];
        // A file matches its own URL; a dir (`/assets/`) everything under it.
        const hit = files.len == 0 or for (files) |f| {
            const under = std.mem.endsWith(u8, f, "/") and std.mem.find(u8, path, f) != null;
            if (under or std.mem.endsWith(u8, path, f)) break true;
        } else false;
        if (!hit) continue;
        var buf: [1024]u8 = undefined;
        const next = withStamp(&buf, path, if (query) |q| value[q + 1 ..] else "", stamp) catch continue;
        el.call(void, "setAttribute", .{ js.string(attr), js.string(next) }) catch continue;
        changed = true;
    }
    return changed;
}

// `?t=<stamp>`, as Vite does; the URL's own params are kept.
fn withStamp(buf: []u8, path: []const u8, query: []const u8, stamp: i64) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll(path);
    var sep: u8 = '?';
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |param| {
        if (param.len == 0 or std.mem.eql(u8, param, "t") or std.mem.startsWith(u8, param, "t=")) continue;
        try w.print("{c}{s}", .{ sep, param });
        sep = '&';
    }
    try w.print("{c}t={d}", .{ sep, stamp });
    return w.buffered();
}

fn reinit() void {
    const dev = (js.global.get(?js.Object, "__zx$dev") catch null) orelse return reload();
    defer dev.deinit();
    keep();
    teardown();
    dev.call(void, "reinit", .{}) catch reload();
}

fn reload() void {
    keep();
    teardown();
    const location = js.global.get(js.Object, "location") catch return;
    defer location.deinit();
    location.call(void, "reload", .{}) catch {};
}

fn navigationTraceId() ?[32]u8 {
    const perf = js.global.get(js.Object, "performance") catch return null;
    defer perf.deinit();
    const entries = perf.call(js.Object, "getEntriesByType", .{js.string("navigation")}) catch return null;
    defer entries.deinit();
    const nav = entries.value.at(0);
    defer nav.deinit();
    if (nav == .undefined) return null;
    const timing = (js.Object{ .value = nav }).get(js.Object, "serverTiming") catch return null;
    defer timing.deinit();
    const n = timing.get(usize, "length") catch 0;
    for (0..n) |i| {
        const entry: js.Object = .{ .value = timing.value.at(i) };
        defer entry.deinit();
        const name = entry.getAlloc(js.String, gpa, "name") catch continue;
        defer gpa.free(name);
        if (!std.mem.eql(u8, name, "traceparent")) continue;
        const desc = entry.getAlloc(js.String, gpa, "description") catch return null;
        defer gpa.free(desc);
        return parseTraceparent(desc);
    }
    return null;
}

fn traceIdFromServerTiming(header: []const u8) ?[32]u8 {
    var entries = std.mem.tokenizeScalar(u8, header, ',');
    while (entries.next()) |entry| {
        const trimmed = std.mem.trim(u8, entry, " ");
        if (!std.mem.startsWith(u8, trimmed, "traceparent")) continue;
        const at = std.mem.find(u8, trimmed, "desc=") orelse return null;
        return parseTraceparent(std.mem.trim(u8, trimmed[at + 5 ..], "\" "));
    }
    return null;
}

// `00-<32 hex trace id>-<16 hex span id>-<flags>`
fn parseTraceparent(value: []const u8) ?[32]u8 {
    if (value.len < 35 or value[2] != '-') return null;
    return value[3..35].*;
}

fn loadTrace() void {
    const id = s.trace_id orelse return;
    s.trace = .loading;
    render();
    var buf: [128]u8 = undefined;
    const url = std.mem.print(&buf, "{s}{s}", .{ telemetry_path, &id }) catch return;
    const promise = js.global.call(js.Object, "fetch", .{ js.string(url), .{ .cache = "no-store" } }) catch return traceMissing(&.{});
    then(promise, onTraceResponse, traceMissing);
}

fn onTraceResponse(args: []const js.Value) void {
    const res: js.Object = .{ .value = args[0] };
    const text = res.call(js.Object, "text", .{}) catch return traceMissing(&.{});
    then(text, onTraceJson, traceMissing);
}

fn onTraceJson(args: []const js.Value) void {
    const id = s.trace_id orelse return traceMissing(&.{});
    _ = s.trace_arena.reset(.retain_capacity);
    const a = s.trace_arena.allocator();
    const json = args[0].string(a) catch return traceMissing(&.{});
    const traces = trace.parse(a, json, &id) catch return traceMissing(&.{});
    s.trace = if (traces.len > 0) .{ .loaded = traces[0] } else .missing;
    render();
}

fn traceMissing(_: []const js.Value) void {
    s.trace = .missing;
    render();
}

fn onClick(args: []const js.Value) void {
    if (args.len == 0) return;
    const event: js.Object = .{ .value = args[0] };
    const target = (event.get(?js.Object, "target") catch null) orelse return;
    defer target.deinit();
    const el = (target.call(?js.Object, "closest", .{js.string("[data-zx]")}) catch null) orelse return;
    defer el.deinit();
    const name = (el.callAlloc(?js.String, gpa, "getAttribute", .{js.string("data-zx")}) catch null) orelse return;
    defer gpa.free(name);
    const arg = el.callAlloc(?js.String, gpa, "getAttribute", .{js.string("data-arg")}) catch null;
    defer if (arg) |v| gpa.free(v);

    switch (std.meta.stringToEnum(view.Action, name) orelse return) {
        .toggle => s.view = switch (s.view) {
            .closed => if (s.status == .building) .build else if (s.errors.len > 0 and !s.dismissed) .errors else .menu,
            else => .closed,
        },
        .menu => s.view = .menu,
        .build => s.view = .build,
        .errors => s.view = .errors,
        .trace => {
            s.view = .trace;
            if (s.trace == .none) return loadTrace();
        },
        .retry => return loadTrace(),
        .close => close(),
        .open => if (arg) |where| openInEditor(where),
        .hide => setHidden(true),
    }
    render();
}

fn onKey(args: []const js.Value) void {
    if (args.len == 0) return;
    const event: js.Object = .{ .value = args[0] };
    const code = event.getAlloc(js.String, gpa, "code") catch return;
    defer gpa.free(code);
    switch (std.meta.stringToEnum(enum { KeyD, Escape }, code) orelse return) {
        .KeyD => {
            const alt = event.get(bool, "altKey") catch false;
            const shift = event.get(bool, "shiftKey") catch false;
            if (!alt or !shift) return;
            setHidden(!s.hidden);
        },
        .Escape => {
            if (s.view == .closed) return;
            close();
        },
    }
    render();
}

fn close() void {
    if (s.view == .errors) s.dismissed = true;
    s.view = .closed;
}

// Hidden until the tab closes; build errors still show.
fn setHidden(hide: bool) void {
    if (hide) storageSet(hidden_key, "1") else storageRemove(hidden_key);
    s.hidden = hide;
    if (hide) s.view = .closed;
}

fn openInEditor(where: []const u8) void {
    var parts = std.mem.splitBackwardsScalar(u8, where, ':');
    const col = parts.next() orelse return;
    const line = parts.next() orelse return;
    const file = parts.rest();
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.writeAll("/.well-known/_zx/open-in-editor?file=") catch return;
    std.Uri.Component.percentEncode(&w, file, isUnreserved) catch return;
    w.print("&line={s}&col={s}", .{ line, col }) catch return;
    const promise = js.global.call(js.Object, "fetch", .{js.string(w.buffered())}) catch return;
    promise.deinit();
}

fn isUnreserved(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~', '/' => true,
        else => false,
    };
}

fn render() void {
    if (!s.started) return;
    if (s.view == .errors and s.errors.len == 0) s.view = .closed;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    view.root(a, &s, now()).render(&aw.writer, .{}) catch return;
    morph.content(a, s.doc, s.ui, aw.written()) catch {
        s.ui.set("innerHTML", js.string(aw.written())) catch {};
    };
}

// Session storage; unavailable in some private modes, where nothing persists.
fn storageGet(key: []const u8) ?[]u8 {
    const store = (js.global.get(?js.Object, "sessionStorage") catch null) orelse return null;
    defer store.deinit();
    return store.callAlloc(?js.String, gpa, "getItem", .{js.string(key)}) catch null;
}

fn storageHas(key: []const u8) bool {
    const value = storageGet(key) orelse return false;
    gpa.free(value);
    return true;
}

fn storageSet(key: []const u8, value: []const u8) void {
    const store = (js.global.get(?js.Object, "sessionStorage") catch null) orelse return;
    defer store.deinit();
    store.call(void, "setItem", .{ js.string(key), js.string(value) }) catch {};
}

fn storageRemove(key: []const u8) void {
    const store = (js.global.get(?js.Object, "sessionStorage") catch null) orelse return;
    defer store.deinit();
    store.call(void, "removeItem", .{js.string(key)}) catch {};
}

fn isApple() bool {
    const navigator = (js.global.get(?js.Object, "navigator") catch null) orelse return false;
    defer navigator.deinit();
    const platform = navigator.getAlloc(js.String, gpa, "platform") catch return false;
    defer gpa.free(platform);
    return std.mem.startsWith(u8, platform, "Mac") or std.mem.startsWith(u8, platform, "iP");
}

fn now() i64 {
    const date = js.global.get(js.Object, "Date") catch return 0;
    defer date.deinit();
    return @intFromFloat(date.call(f64, "now", .{}) catch 0);
}

fn tabHidden() bool {
    return s.doc.get(bool, "hidden") catch false;
}

fn locationHref() ?[]u8 {
    const location = js.global.get(js.Object, "location") catch return null;
    defer location.deinit();
    return location.getAlloc(js.String, gpa, "href") catch null;
}

// Calls `ok` or `fail` once `promise` settles, and releases it.
fn then(promise: js.Object, comptime ok: fn ([]const js.Value) void, comptime fail: fn ([]const js.Value) void) void {
    defer promise.deinit();
    promise.call(void, "then", .{ js.Callback.fromFn(ok, .{ .once = true }), js.Callback.fromFn(fail, .{ .once = true }) }) catch fail(&.{});
}
