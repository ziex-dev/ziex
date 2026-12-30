// Requests to the app's services, and the last answer; polled while the page is open.
const std = @import("std");
const zx = @import("zx");
const kit = @import("kit");
const api = @import("../api.zig");
const data = @import("../data.zig");
const connection = @import("../connection.zig");

const protocol = zx.util.devtool.services;
const js = zx.client.js;
const gpa = zx.allocator;
const is_client = zx.platform.isClient();

pub const Tab = enum { email, flags, cache, live };
pub const EmailView = enum { html, text, details };
pub const Target = union(enum) { none, connection: u64, topic: []const u8 };

const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    response: protocol.Response,

    fn parse(body: []const u8) ?*Loaded {
        const self = gpa.create(Loaded) catch return null;
        self.arena = .init(gpa);
        self.response = std.json.parseFromSliceLeaky(protocol.Response, self.arena.allocator(), body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
            self.destroy();
            return null;
        };
        return self;
    }

    fn destroy(self: *Loaded) void {
        self.arena.deinit();
        gpa.destroy(self);
    }
};

pub var tab: Tab = .email;
pub var email_view: EmailView = .html;
pub var target: Target = .none;
// Owned when not empty.
pub var draft: []const u8 = "";
pub var new_flag: []const u8 = "";
pub var new_value: []const u8 = "";
// Of the last change that failed.
pub var problem: []const u8 = "";
pub var unsupported = false;

var loaded: ?*Loaded = null;
var opened: ?*Loaded = null;
var last_hash: u64 = 0;
var polling = false;
var poll_in_flight = false;
var down = false;

pub fn state() ?protocol.State {
    return if (loaded) |l| l.response.state else null;
}

pub fn openedEmail() ?protocol.Email {
    return if (opened) |o| o.response.email else null;
}

pub fn ensureFetched() void {
    if (comptime !is_client) return;
    if (polling) return;
    polling = true;
    _ = zx.client.web.window().setInterval(js.Callback.fromFn(onTick, .{}), 1000, .{});
    poll();
}

pub fn invalidate() void {
    if (polling) poll();
}

fn onTick(_: []const js.Value) void {
    if (!kit.studio.dom.hidden()) poll();
}

fn poll() void {
    if (poll_in_flight) return;
    poll_in_flight = true;
    post(.{}, .poll) catch {
        poll_in_flight = false;
    };
}

// Frees `old` once nothing on the page points into it.
fn rerenderThenDestroy(old: ?*Loaded) void {
    zx.client.rerender();
    if (old) |o| o.destroy();
}

pub fn replace(slot: *[]const u8, text: []const u8) void {
    const old = slot.*;
    slot.* = if (text.len == 0) "" else gpa.dupe(u8, text) catch "";
    zx.client.rerender();
    if (old.len > 0) gpa.free(old);
}

pub fn choose(next: Target) void {
    const old = target;
    target = switch (next) {
        .topic => |t| .{ .topic = gpa.dupe(u8, t) catch return },
        else => next,
    };
    zx.client.rerender();
    if (old == .topic) gpa.free(old.topic);
}

pub fn openEmail(id: u64) void {
    post(.{ .op = .email, .id = id }, .email) catch {};
}

pub fn act(request: protocol.Request) void {
    post(request, .act) catch {};
}

const Purpose = enum { poll, act, email };
const Post = struct { purpose: Purpose, url: []const u8, payload: []const u8 };

fn post(request: protocol.Request, purpose: Purpose) !void {
    if (comptime !is_client) return;
    if (!data.loadSettings()) return error.NotReady;
    const url = api.servicesUrl(gpa) orelse return error.OutOfMemory;
    errdefer gpa.free(url);
    const payload = try std.json.Stringify.valueAlloc(gpa, request, .{});
    errdefer gpa.free(payload);
    const ctx = try gpa.create(Post);
    ctx.* = .{ .purpose = purpose, .url = url, .payload = payload };
    var client: zx.http.Client = .{ .io = zx.io.default(), .allocator = gpa };
    client.fetchThen(.{
        .url = url,
        .method = .POST,
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .payload = payload,
    }, ctx, onPosted);
}

fn onPosted(ctx: *Post, result: zx.http.Client.Error!zx.http.Client.Result) void {
    const purpose = ctx.purpose;
    gpa.free(ctx.url);
    gpa.free(ctx.payload);
    gpa.destroy(ctx);
    if (purpose == .poll) poll_in_flight = false;

    const r = result catch return failed(connection.unreachable_app);
    // The dev server answers 502 while the app restarts; keep showing what there was.
    if (@backingInt(r.status) == 502 and loaded != null) return;
    if (@backingInt(r.status) >= 400) return failed("The app isn't running, or refused the request.");
    connection.markConnected();
    if (down) {
        down = false;
        problem = "";
        last_hash = 0;
    }

    const hash = std.hash.Wyhash.hash(0, r.body);
    if (purpose == .poll and hash == last_hash) return;
    const next = Loaded.parse(r.body) orelse {
        // An older Ziex answers with the page itself.
        unsupported = true;
        return zx.client.rerender();
    };
    unsupported = false;
    if (purpose == .email) {
        if (next.response.email == null) return next.destroy();
        const old = opened;
        opened = next;
        return rerenderThenDestroy(old);
    }
    if (next.response.err) |err| {
        // A static copy: `next` goes away.
        problem = known(err);
        next.destroy();
        return zx.client.rerender();
    }
    if (purpose == .act) problem = "";
    last_hash = if (purpose == .poll) hash else 0;
    const old = loaded;
    loaded = next;
    const old_email = if (stillThere()) null else opened;
    if (old_email != null) opened = null;
    rerenderThenDestroy(old);
    if (old_email) |o| o.destroy();
}

fn stillThere() bool {
    const e = openedEmail() orelse return true;
    const s = state() orelse return true;
    for (s.emails) |x| if (x.id == e.id) return true;
    return false;
}

var problem_buf: [200]u8 = undefined;

fn known(err: []const u8) []const u8 {
    const len = @min(err.len, problem_buf.len);
    @memcpy(problem_buf[0..len], err[0..len]);
    return problem_buf[0..len];
}

fn failed(reason: []const u8) void {
    down = true;
    if (loaded == null) connection.markUnavailable(reason) else problem = reason;
    zx.client.rerender();
}

// `3s ago`, against the browser's clock; both are on this machine.
pub fn ago(allocator: std.mem.Allocator, at: i64) []const u8 {
    const s = @divTrunc(@max(0, kit.studio.dom.nowMs() - at), 1000);
    if (s < 5) return "now";
    if (s < 60) return allocator.print("{d}s ago", .{s}) catch "";
    if (s < 3600) return allocator.print("{d}m ago", .{@divTrunc(s, 60)}) catch "";
    if (s < 86400) return allocator.print("{d}h ago", .{@divTrunc(s, 3600)}) catch "";
    return allocator.print("{d}d ago", .{@divTrunc(s, 86400)}) catch "";
}
