// What `zx dev` measured of the client wasm; polled, as it measures after telling the page to reload.
const std = @import("std");
const zx = @import("zx");
const kit = @import("kit");
const api = @import("../api.zig");
const data = @import("../data.zig");
const connection = @import("../connection.zig");

pub const Bundle = zx.util.devtool.Bundle;
const js = zx.client.js;
const gpa = zx.allocator;

const Loaded = struct { arena: std.heap.ArenaAllocator, report: Bundle.Report };

pub const Show = enum { app, ziex, std, all };

pub var show: Show = .app;
// Module whose functions are listed; owned when not empty.
pub var open: []const u8 = "";
pub var unsupported = false;

var loaded: ?*Loaded = null;
var last_hash: u64 = 0;
var polling = false;
var in_flight: ?[]const u8 = null;

pub fn report() ?Bundle.Report {
    return if (loaded) |l| l.report else null;
}

pub fn ensureFetched() void {
    if (comptime zx.platform.isServer()) return;
    if (polling) return;
    polling = true;
    _ = zx.client.web.window().setInterval(js.Callback.fromFn(onTick, .{}), 2000, .{});
    poll();
}

pub fn invalidate() void {
    if (polling) poll();
}

fn onTick(_: []const js.Value) void {
    if (!kit.studio.dom.hidden()) poll();
}

fn poll() void {
    if (in_flight != null or !data.loadSettings()) return;
    const url = api.bundleUrl(gpa) orelse return;
    in_flight = url;
    var client: zx.http.Client = .{ .io = zx.io.default(), .allocator = gpa };
    client.fetchThen(.{ .url = url }, {}, onFetched);
}

fn onFetched(_: void, result: zx.http.Client.Error!zx.http.Client.Result) void {
    if (in_flight) |url| gpa.free(url);
    in_flight = null;
    const r = result catch {
        if (loaded != null) return;
        connection.markUnavailable(connection.unreachable_app);
        return zx.client.rerender();
    };
    connection.markConnected();
    const hash = std.hash.Wyhash.hash(0, r.body);
    if (hash == last_hash) return;
    last_hash = hash;

    const next = gpa.create(Loaded) catch return;
    next.arena = .init(gpa);
    next.report = std.json.parseFromSliceLeaky(Bundle.Report, next.arena.allocator(), r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
        next.arena.deinit();
        gpa.destroy(next);
        unsupported = true;
        return zx.client.rerender();
    };
    unsupported = false;
    const old = loaded;
    loaded = next;
    // The page points into the old one until this render.
    zx.client.rerender();
    if (old) |o| {
        o.arena.deinit();
        gpa.destroy(o);
    }
}

pub fn toggle(name: []const u8) void {
    const old = open;
    open = if (std.mem.eql(u8, old, name)) "" else gpa.dupe(u8, name) catch "";
    zx.client.rerender();
    if (old.len > 0) gpa.free(old);
}

pub fn listed(m: Bundle.Module) bool {
    return switch (show) {
        .all => true,
        .app => m.origin == .app,
        .ziex => m.origin == .ziex,
        .std => m.origin == .std or m.origin == .other,
    };
}

pub fn bytes(allocator: std.mem.Allocator, n: u64) []const u8 {
    if (n < 1000) return allocator.print("{d} B", .{n}) catch "";
    const kb = @as(f64, @floatFromInt(n)) / 1000;
    if (kb < 1000) return allocator.print("{d:.1} kB", .{kb}) catch "";
    return allocator.print("{d:.2} MB", .{kb / 1000}) catch "";
}

// `+1.2 kB`, or empty when nothing changed.
pub fn change(allocator: std.mem.Allocator, now: u64, previous: ?u64) []const u8 {
    const before = previous orelse return "";
    if (now == before) return "";
    if (now > before) return allocator.print("+{s}", .{bytes(allocator, now - before)}) catch "";
    return allocator.print("−{s}", .{bytes(allocator, before - now)}) catch "";
}

pub fn changeClass(now: u64, previous: ?u64) []const u8 {
    const before = previous orelse return "bundle-change";
    return if (now > before) "bundle-change status-error" else "bundle-change bundle-less";
}
