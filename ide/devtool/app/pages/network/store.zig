const std = @import("std");
const zx = @import("zx");
const api = @import("../api.zig");
const data = @import("../data.zig");
const string = @import("../string.zig");
const connection = @import("../connection.zig");

pub const trace = zx.util.devtool.trace;

// Newest first; `visible` applies the filters.
pub var traces: []const trace.Trace = &.{};
pub var selected_id: []const u8 = "";
pub var selected_id_owned: ?[]const u8 = null;
pub var selected_span: []const u8 = "";
pub var selected_span_owned: ?[]const u8 = null;
pub var query: []const u8 = "";
pub var query_owned: ?[]const u8 = null;
// What the filter menu lists: page and API requests, static files, and traces that aren't
// requests (e.g. queries run outside one).
pub var show_requests = true;
pub var show_assets = false;
pub var show_other = false;
pub var filter_open = false;
pub var loading = true;

// Every OTLP request received, comma-separated; kept across app restarts until `clear`.
var batches: std.ArrayList(u8) = .empty;
// Where the next poll continues in the app's telemetry file.
var offset: u64 = 0;
var started = false;
var in_flight = false;
var poll_timer: ?struct { id: i32, callback: zx.client.js.Callback } = null;
// `traces` and its strings; rebuilt from `batches` when they grow.
var arena: std.heap.ArenaAllocator = .init(zx.allocator);
var request_arena: std.heap.ArenaAllocator = .init(zx.allocator);
// The last full page load, like the browser's network panel: traces before it are hidden.
var navigation: ?struct { path: []u8, at_ns: i128 } = null;

const poll_ms = 1000;

// Starts polling the app for new spans while the page is open.
pub fn ensureFetched() void {
    if (comptime zx.platform.isServer()) return;
    if (started) return;
    started = true;
    const callback = zx.client.js.Callback.fromFn(onTick, .{});
    poll_timer = .{ .id = zx.client.web.window().setInterval(callback, poll_ms, .{}), .callback = callback };
    poll();
}

// After a navigation or rebuild: look for new spans now.
pub fn invalidate() void {
    if (comptime zx.platform.isServer()) return;
    if (started) poll();
}

fn onTick(_: []const zx.client.js.Value) void {
    poll();
}

fn poll() void {
    if (in_flight or !data.loadSettings()) return;
    _ = request_arena.reset(.retain_capacity);
    const allocator = request_arena.allocator();
    const url = api.telemetryUrl(allocator, offset) orelse return;
    in_flight = true;
    var client: zx.http.Client = .{ .io = zx.io.default(), .allocator = allocator };
    client.fetchThen(.{ .url = url }, {}, onFetch);
}

fn onFetch(_: void, result: zx.http.Client.Error!zx.http.Client.Result) void {
    in_flight = false;
    const was_loading = loading;
    loading = false;
    const r = result catch {
        connection.markUnavailable(connection.defaultUnavailableReason(request_arena.allocator()));
        return zx.client.rerender();
    };
    if (@backingInt(r.status) >= 400) {
        connection.markUnavailable("App returned an error while loading telemetry.");
        return zx.client.rerender();
    }
    if (r.header("x-zx-telemetry-offset")) |v| offset = std.fmt.parseInt(u64, v, 10) catch offset;
    connection.markConnected();

    // `[a,b]`: append `a,b`.
    const body = std.mem.trim(u8, r.body, " \n");
    const items = if (body.len >= 2 and body[0] == '[') body[1 .. body.len - 1] else "";
    if (items.len == 0) {
        if (was_loading) zx.client.rerender();
        return;
    }
    if (batches.items.len > 0) batches.append(zx.allocator, ',') catch return;
    batches.appendSlice(zx.allocator, items) catch return;
    reparse();
    zx.client.rerender();
}

fn reparse() void {
    _ = arena.reset(.retain_capacity);
    const allocator = arena.allocator();
    const json = std.mem.concat(allocator, u8, &.{ "[", batches.items, "]" }) catch return;
    traces = sinceNavigation(trace.parse(allocator, json, null) catch &.{});
    if (findSelected() == null) {
        const first = for (traces) |t| {
            if (isVisible(t)) break t.id;
        } else "";
        setSelected(if (first.len > 0) zx.allocator.dupe(u8, first) catch null else null);
    }
}

// Drops what came before the page's own request; `all` is newest first.
fn sinceNavigation(all: []trace.Trace) []trace.Trace {
    const nav = navigation orelse return all;
    // The document request started before the browser reported the load (allow a slow one).
    const window = 60 * std.time.ns_per_s;
    var cutoff = nav.at_ns;
    for (all) |t| {
        if (t.start > nav.at_ns or t.start < nav.at_ns - window) continue;
        if (isRequest(t) and std.mem.eql(u8, label(t), nav.path)) {
            cutoff = t.start;
            break;
        }
    }
    var n: usize = 0;
    while (n < all.len and all[n].start >= cutoff) n += 1;
    return all[0..n];
}

// A full load or reload of the inspected page at `path`.
pub fn navigated(path: []const u8) void {
    if (comptime zx.platform.isServer()) return;
    const owned = zx.allocator.dupe(u8, path) catch return;
    if (navigation) |nav| zx.allocator.free(nav.path);
    navigation = .{ .path = owned, .at_ns = nowNs() };
    // Older batches can't hold anything newer than the page's own request; keep only those
    // that might hold it.
    if (traces.len == 0 or traces[0].start < navigation.?.at_ns - 60 * std.time.ns_per_s) batches.clearRetainingCapacity();
    setSelected(null);
    reparse();
    invalidate();
}

fn nowNs() i128 {
    const date = zx.client.js.global.get(zx.client.js.Object, "Date") catch return 0;
    defer date.deinit();
    const now_ms = date.call(f64, "now", .{}) catch return 0;
    return @as(i128, @intFromFloat(now_ms)) * std.time.ns_per_ms;
}

// Drops everything recorded so far.
pub fn clear() void {
    batches.clearAndFree(zx.allocator);
    _ = arena.reset(.free_all);
    traces = &.{};
    setSelected(null);
}

pub fn isRequest(t: trace.Trace) bool {
    return t.spans.len > 0 and t.spans[0].kind == .server;
}

pub const Category = enum { requests, assets, other };

pub fn category(t: trace.Trace) Category {
    if (!isRequest(t)) return .other;
    return if (isAsset(t)) .assets else .requests;
}

pub fn shown(c: Category) bool {
    return switch (c) {
        .requests => show_requests,
        .assets => show_assets,
        .other => show_other,
    };
}

pub fn toggle(c: Category) void {
    switch (c) {
        .requests => show_requests = !show_requests,
        .assets => show_assets = !show_assets,
        .other => show_other = !show_other,
    }
}

pub fn count(c: Category) usize {
    var n: usize = 0;
    for (traces) |t| {
        if (category(t) == c) n += 1;
    }
    return n;
}

// Something besides the default (requests only) is picked.
pub fn filtered() bool {
    return !show_requests or show_assets or show_other;
}

pub fn isVisible(t: trace.Trace) bool {
    if (!shown(category(t))) return false;
    if (query.len > 0 and !string.containsIgnoreCase(t.name(), query)) return false;
    return true;
}

// Static files and the dev server's own paths.
pub fn isAsset(t: trace.Trace) bool {
    if (!isRequest(t)) return false;
    const path = label(t);
    if (std.mem.startsWith(u8, path, "/assets/") or std.mem.startsWith(u8, path, "/.well-known/")) return true;
    const name = path[(std.mem.findScalarLast(u8, path, '/') orelse 0)..];
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
    const ext = name[dot + 1 ..];
    const static = [_][]const u8{ "css", "js", "mjs", "map", "wasm", "png", "jpg", "jpeg", "gif", "svg", "ico", "webp", "avif", "woff", "woff2", "ttf", "otf", "txt", "xml", "webmanifest" };
    for (static) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

pub fn visible(allocator: std.mem.Allocator) []const trace.Trace {
    var out: std.ArrayList(trace.Trace) = .empty;
    for (traces) |t| {
        if (isVisible(t)) out.append(allocator, t) catch break;
    }
    return out.items;
}

pub fn visibleCount() usize {
    var n: usize = 0;
    for (traces) |t| {
        if (isVisible(t)) n += 1;
    }
    return n;
}

pub fn setSelected(value: ?[]const u8) void {
    data.adopt(&selected_id_owned, &selected_id, value, "");
    setSelectedSpan(null);
}

pub fn setSelectedSpan(value: ?[]const u8) void {
    data.adopt(&selected_span_owned, &selected_span, value, "");
}

pub fn setQuery(value: ?[]const u8) void {
    data.adopt(&query_owned, &query, value, "");
}

pub fn findSelected() ?trace.Trace {
    for (traces) |t| {
        if (std.mem.eql(u8, t.id, selected_id) and isVisible(t)) return t;
    }
    return null;
}

pub fn findSelectedSpan(t: trace.Trace) ?trace.Span {
    for (t.spans) |s| {
        if (std.mem.eql(u8, s.id, selected_span)) return s;
    }
    return null;
}

pub fn itemClass(t: trace.Trace) []const u8 {
    const selected = std.mem.eql(u8, t.id, selected_id);
    if (failed(t)) return if (selected) "route-item route-item-selected network-failed" else "route-item network-failed";
    return if (selected) "route-item route-item-selected" else "route-item";
}

pub fn spanClass(span: trace.Span) []const u8 {
    return if (std.mem.eql(u8, span.id, selected_span)) "waterfall-row waterfall-row-selected" else "waterfall-row";
}

pub fn method(t: trace.Trace) []const u8 {
    if (t.spans.len == 0) return "";
    return t.spans[0].attribute("http.request.method") orelse "";
}

// The path for a request; the name otherwise.
pub fn label(t: trace.Trace) []const u8 {
    if (t.spans.len == 0) return "";
    return t.spans[0].attribute("url.path") orelse t.name();
}

pub fn status(t: trace.Trace) []const u8 {
    if (t.spans.len == 0) return "";
    return t.spans[0].attribute("http.response.status_code") orelse "";
}

pub fn statusClass(t: trace.Trace) []const u8 {
    const code = std.fmt.parseInt(u16, status(t), 10) catch return "network-status";
    if (code >= 500) return "network-status status-error";
    if (code >= 400) return "network-status status-warn";
    return "network-status";
}

fn failed(t: trace.Trace) bool {
    for (t.spans) |s| {
        if (s.err != null) return true;
    }
    const code = std.fmt.parseInt(u16, status(t), 10) catch return false;
    return code >= 500;
}

pub fn ms(allocator: std.mem.Allocator, ns: i128) []const u8 {
    const v = @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
    return (if (v < 1)
        allocator.print("{d:.2}ms", .{v})
    else if (v < 100)
        allocator.print("{d:.1}ms", .{v})
    else
        allocator.print("{d:.0}ms", .{v})) catch "";
}

// Ruler labels at 0, 25, 50, 75 and 100% of the trace.
pub fn ticks(allocator: std.mem.Allocator, t: trace.Trace) [5][]const u8 {
    var out: [5][]const u8 = undefined;
    for (&out, 0..) |*tick, i| tick.* = ms(allocator, @divTrunc(t.duration * @as(i128, @intCast(i)), 4));
    return out;
}

pub fn barStyle(allocator: std.mem.Allocator, t: trace.Trace, span: trace.Span) []const u8 {
    const bar = t.bar(span);
    return allocator.print("left:{d:.3}%;width:{d:.3}%", .{ bar.left * 100, @max(bar.width * 100, 0.3) }) catch "";
}

pub fn barClass(span: trace.Span) []const u8 {
    if (span.err != null) return "waterfall-bar bar-error";
    if (span.kind == .server) return "waterfall-bar bar-server";
    if (std.mem.startsWith(u8, span.name, "db")) return "waterfall-bar bar-db";
    if (span.kind == .client) return "waterfall-bar bar-client";
    return "waterfall-bar";
}

pub fn labelStyle(allocator: std.mem.Allocator, span: trace.Span) []const u8 {
    return allocator.print("padding-left:{d}px", .{@as(u32, span.depth) * 12 + 8}) catch "";
}

pub fn detail(span: trace.Span) []const u8 {
    return span.attribute("db.query.text") orelse span.attribute("url.path") orelse span.attribute("peer.service") orelse "";
}
