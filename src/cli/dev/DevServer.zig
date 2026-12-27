/// DevServer - a lightweight proxy that owns the user-facing port so it never, this is based on WebServer.zig reom Zig std
/// drops during app binary restarts, and provides a stable WebSocket endpoint
/// for hot-reload signals and error overlays.
///
/// Architecture:
///   Browser ──HTTP──► DevServer (outer_port, stays alive)
///                         ├─ /.well-known/_zx/devsocket|open-in-editor|app|bundle|mcp|otlp → served here
///                         ├─ /.well-known/_zx/devtool → rewrite + proxy with x-zx-devtool header
///                         └─ everything else    → proxy → app binary (inner_port)
///
/// WebSocket messages sent to browsers are JSON-serialized `Notification`
/// values. `dev.zig` decides which notification to send; DevServer just
/// serializes, queues, and broadcasts them.
const std = @import("std");
const builtin = @import("builtin");

const Manifest = @import("../../build/Manifest.zig");
const util = @import("../shared/util.zig");
const con = @import("../../util/conn.zig");
const Bundle = @import("../../util/devtool/Bundle.zig");
const Mcp = @import("../../util/devtool/Mcp.zig");
const origin = @import("../../util/devtool/origin.zig");
const trace = @import("../../util/devtool/trace.zig");
const otlp = @import("../../util/devtool/otlp.zig");
const AccessLog = @import("../../runtime/core/App/Server/AccessLog.zig");
const Spinner = @import("../../tui/Spinner.zig");

const http = std.http;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.devserver);

/// Served while the inner app is not running (first build, build errors)
const error_shell_html = @embedFile("errorshell.html");

const DevServer = @This();

pub const Notification = struct {
    type: Type,
    message: ?[]const u8 = null,
    diagnostics: ?[]const Diagnostic = null,
    files: ?[]const []const u8 = null,
    progress: ?Progress = null,
    steps: ?[]const Step = null,
    duration_ms: ?u64 = null,
    running: ?bool = null,

    pub const Type = enum {
        connected,
        reload,
        @"error",
        clear,
        building,
        progress,
        summary,
        asset_update,
    };

    pub const Progress = struct {
        step: ?[]const u8 = null,
        completed: u32,
        total: u32,
        finished: ?Step = null,
        phase: ?Phase = null,
    };

    /// What the step is doing, e.g. `Linking` 40/90; `total` 0 when unknown.
    pub const Phase = struct {
        name: []const u8,
        completed: u32 = 0,
        total: u32 = 0,
    };

    pub const Step = struct {
        name: []const u8,
        status: enum { success, failure, skipped },
        ms: u64,
    };

    pub const Kind = enum {
        @"error",
        warning,
        note,
    };

    pub const Diagnostic = struct {
        file: []const u8,
        line: u32,
        col: u32,
        kind: Kind,
        message: []const u8,
        source: ?[]const u8 = null,
        source_html: ?[]const u8 = null,
    };

    pub fn format(self: Notification, writer: *std.Io.Writer) !void {
        try std.json.Stringify.value(self, .{ .emit_null_optional_fields = false }, writer);
    }
};

const QueuedEvent = struct {
    json: []u8,
};

const event_queue_cap = 16;

io: std.Io,
gpa: Allocator,
env_map: *const std.process.Environ.Map,
address: std.Io.net.IpAddress,
inner_port: u16,
install_prefix: []const u8,
manifest_path: []const u8,
/// Overrides the manifest's `transpile_dir`.
transpile_dir: []const u8,
tcp_server: ?std.Io.net.Server,
serve_thread: ?std.Thread,

/// Incremented on each event. WebSocket threads block on this with Futex.
update_id: std.atomic.Value(u32),
shutting_down: std.atomic.Value(bool),
active_workers: std.atomic.Value(u32),
live_connections: con,

/// Bounded event queue so rapid transitions (building → reload) don't drop events.
event_mutex: std.Io.Mutex,
event_queue: [event_queue_cap]QueuedEvent = undefined,
event_head: u32 = 0, // next write position
event_tail: u32 = 0, // next read position
sticky_state_json: ?[]u8 = null,
build_steps: std.ArrayList(Notification.Step) = .empty,
build_started: ?std.Io.Timestamp = null,
build_ms: ?u64 = null,
bundle_mutex: std.Io.Mutex = .init,
bundle: Bundle,
receive_telemetry: bool,
spinner: ?*Spinner,
traces_mutex: std.Io.Mutex = .init,
// OTLP requests received, one per line.
traces: std.ArrayList(u8) = .empty,

pub const otlp_path = "/.well-known/_zx/otlp";
const max_traces = 32 * 1024 * 1024;

pub const Options = struct {
    io: std.Io,
    gpa: Allocator,
    env_map: *const std.process.Environ.Map,
    /// Address to bind the user-facing proxy to.
    address: std.Io.net.IpAddress,
    /// Port the app binary will listen on.
    inner_port: u16,
    install_prefix: []const u8 = "",
    manifest_path: []const u8 = "",
    transpile_dir: []const u8 = "",
    // Take OTLP traces at `otlp_path`, log their requests and answer the devtool with them.
    receive_telemetry: bool = false,
    spinner: ?*Spinner = null,
};

pub fn init(opts: Options) DevServer {
    log.debug("devserver init port: {d}", .{opts.address.getPort()});
    return .{
        .gpa = opts.gpa,
        .env_map = opts.env_map,
        .address = opts.address,
        .inner_port = opts.inner_port,
        .install_prefix = opts.install_prefix,
        .manifest_path = opts.manifest_path,
        .transpile_dir = opts.transpile_dir,
        .tcp_server = null,
        .serve_thread = null,
        .update_id = .init(0),
        .shutting_down = .init(false),
        .active_workers = .init(0),
        .live_connections = .{},
        .event_mutex = .init,
        .bundle = .{ .gpa = opts.gpa },
        .receive_telemetry = opts.receive_telemetry,
        .spinner = opts.spinner,
        .io = opts.io,
    };
}

pub fn deinit(ds: *DevServer) void {
    ds.shutting_down.store(true, .release);
    ds.update_id.store(std.math.maxInt(u32), .release);
    ds.io.futexWake(u32, &ds.update_id.raw, std.math.maxInt(u32));

    ds.live_connections.shutdownAll(ds.io);

    // shutdown() alone doesn't reliably unblock accept on Linux, so also connect-wake.
    if (ds.tcp_server) |*s| {
        const port = s.socket.address.getPort();
        if (comptime builtin.os.tag != .windows) {
            const listener: std.Io.net.Stream = .{ .socket = s.socket };
            listener.shutdown(ds.io, .both) catch {};
        }
        wakeLocalhostPort(ds.io, port);
        s.deinit(ds.io);
        ds.tcp_server = null;
    }
    if (ds.serve_thread) |t| {
        t.join();
        ds.serve_thread = null;
    }

    var spins: u32 = 0;
    while (ds.active_workers.load(.acquire) != 0 and spins < 2000) : (spins += 1) {
        ds.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    // Drain any remaining queued events
    while (ds.event_tail != ds.event_head) {
        const idx = ds.event_tail % event_queue_cap;
        ds.gpa.free(ds.event_queue[idx].json);
        ds.event_tail +%= 1;
    }
    if (ds.sticky_state_json) |json| {
        ds.gpa.free(json);
    }
    for (ds.build_steps.items) |step| ds.gpa.free(step.name);
    ds.build_steps.deinit(ds.gpa);
    ds.bundle.deinit();
    ds.traces.deinit(ds.gpa);
}

// Measures the client wasm files among `urls`, which a build just changed.
pub fn measureBundle(ds: *DevServer, urls: []const []const u8) void {
    for (urls) |url| {
        if (!Bundle.isMeasured(url)) continue;
        const rel = std.mem.trimStart(u8, url, "/");
        const path = std.Io.Dir.path.join(ds.gpa, &.{ ds.install_prefix, "static", rel }) catch return;
        defer ds.gpa.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(ds.io, path, ds.gpa, .unlimited) catch continue;
        defer ds.gpa.free(bytes);
        ds.bundle_mutex.lockUncancelable(ds.io);
        defer ds.bundle_mutex.unlock(ds.io);
        ds.bundle.add(rel, bytes) catch |err| {
            log.debug("measuring {s}: {t}", .{ path, err });
            continue;
        };
        ds.bundle.at = @intCast(@divTrunc(std.Io.Timestamp.now(ds.io, .real).nanoseconds, std.time.ns_per_ms));
    }
}

fn bundleJson(ds: *DevServer, arena: Allocator) ![]const u8 {
    ds.bundle_mutex.lockUncancelable(ds.io);
    defer ds.bundle_mutex.unlock(ds.io);
    return std.json.Stringify.valueAlloc(arena, try ds.bundle.toReport(arena), .{ .emit_null_optional_fields = false });
}

/// Max times to try the next port when the preferred one is busy.
pub const max_port_retries: u8 = 50;
/// Give a previous dev process a moment to release the preferred port.
const preferred_port_grace_ms: u16 = 500;
const preferred_port_retry_ms: u16 = 10;

fn isPortAccepting(io: std.Io, port: u16) bool {
    const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
    if (addr.connect(io, .{ .mode = .stream })) |s| {
        s.close(io);
        return true;
    } else |_| return false;
}

fn wakeLocalhostPort(io: std.Io, port: u16) void {
    const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return;
    if (addr.connect(io, .{ .mode = .stream })) |s| {
        s.close(io);
    } else |_| {}
}

fn retryPreferredPort(io: std.Io, port: u16, preferred: u16, waited_ms: *u16) bool {
    if (port != preferred or waited_ms.* >= preferred_port_grace_ms) return false;
    io.sleep(.fromMilliseconds(preferred_port_retry_ms), .awake) catch {};
    waited_ms.* += preferred_port_retry_ms;
    return true;
}

fn advancePort(port: u16, preferred: u16, attempts: *u8) error{AlreadyReported}!u16 {
    if (attempts.* >= max_port_retries) {
        log.err("failed to find an available port after {d} retries (started at {d})", .{ max_port_retries, preferred });
        std.debug.print("Port {d} is in use\n", .{preferred});
        if (comptime builtin.os.tag == .windows) {
            std.debug.print("To free it, run:\n  netstat -ano | findstr :{d}\n\n", .{preferred});
        } else {
            std.debug.print("To free it, run:\n  kill -9 $(lsof -t -i:{d})\n\n", .{preferred});
        }
        return error.AlreadyReported;
    }
    const next = port +% 1;
    if (next == 0) {
        log.err("port overflow while searching for a free port", .{});
        return error.AlreadyReported;
    }
    log.debug("port {d} in use, trying {d}", .{ port, next });
    attempts.* += 1;
    return next;
}

pub fn start(ds: *DevServer) error{AlreadyReported}!void {
    assert(ds.tcp_server == null);
    assert(ds.serve_thread == null);

    log.debug("devserver start", .{});

    const preferred = ds.address.getPort();
    var port = preferred;
    var attempts: u8 = 0;
    var preferred_waited_ms: u16 = 0;

    while (true) {
        ds.address.setPort(port);

        if (isPortAccepting(ds.io, port)) {
            if (retryPreferredPort(ds.io, port, preferred, &preferred_waited_ms)) continue;
            port = try advancePort(port, preferred, &attempts);
            continue;
        }

        ds.tcp_server = ds.address.listen(ds.io, .{ .reuse_address = true }) catch |err| {
            switch (err) {
                error.AddressInUse => {
                    if (retryPreferredPort(ds.io, port, preferred, &preferred_waited_ms)) continue;
                    port = try advancePort(port, preferred, &attempts);
                    continue;
                },
                else => {
                    log.err("failed to listen on {f}: {s}", .{ ds.address, @errorName(err) });
                    return error.AlreadyReported;
                },
            }
        };
        break;
    }

    if (port != preferred) {
        std.debug.print("Port {d} is in use, using {d}\n", .{ preferred, port });
    }

    ds.serve_thread = std.Thread.spawn(.{}, serve, .{ds}) catch |err| {
        log.err("unable to spawn dev server thread: {s}", .{@errorName(err)});
        ds.tcp_server.?.deinit(ds.io);
        ds.tcp_server = null;
        return error.AlreadyReported;
    };
}

/// Resolve the preferred user-facing port: CLI `--port`/`-p`, else `PORT` env, else `default`.
pub fn resolvePreferredPort(cli_port: u32, env_map: *const std.process.Environ.Map, default: u16) u16 {
    if (cli_port != 0) return @intCast(cli_port);
    if (env_map.get("PORT")) |s| {
        return std.fmt.parseInt(u16, s, 10) catch default;
    }
    return default;
}

/// Push a serialized notification onto the queue and wake WS threads.
/// Takes its own owned copy of `json`; the caller keeps ownership of the
/// passed-in slice. Thread-safe.
fn pushEvent(ds: *DevServer, json: []const u8) void {
    const owned = ds.gpa.dupe(u8, json) catch return;
    const io = ds.io;
    ds.event_mutex.lockUncancelable(io);
    const idx = ds.event_head % event_queue_cap;
    // If queue is full, drop oldest event
    if (ds.event_head -% ds.event_tail >= event_queue_cap) {
        const old_idx = ds.event_tail % event_queue_cap;
        ds.gpa.free(ds.event_queue[old_idx].json);
        ds.event_tail +%= 1;
    }
    ds.event_queue[idx] = .{ .json = owned };
    ds.event_head +%= 1;
    ds.event_mutex.unlock(io);
    _ = ds.update_id.rmw(.Add, 1, .release);
    io.futexWake(u32, &ds.update_id.raw, std.math.maxInt(u32));
}

pub fn notify(ds: *DevServer, notification: Notification) void {
    const json = ds.gpa.print("{f}", .{notification}) catch return;
    defer ds.gpa.free(json);

    ds.updateStickyState(notification, json);
    const finished = ds.updateBuildSteps(notification);
    ds.pushEvent(json);
    if (finished) if (ds.summaryJson()) |summary| {
        defer ds.gpa.free(summary);
        ds.pushEvent(summary);
    };
}

// Tracks the build's steps; true when this notification ended a build.
fn updateBuildSteps(ds: *DevServer, notification: Notification) bool {
    const io = ds.io;
    ds.event_mutex.lockUncancelable(io);
    defer ds.event_mutex.unlock(io);
    switch (notification.type) {
        .building => ds.startBuild(),
        .progress => {
            if (ds.build_started == null) ds.startBuild();
            const step = (notification.progress orelse return false).finished orelse return false;
            const name = ds.gpa.dupe(u8, step.name) catch return false;
            ds.build_steps.append(ds.gpa, .{ .name = name, .status = step.status, .ms = step.ms }) catch ds.gpa.free(name);
        },
        .@"error", .clear, .reload, .asset_update => {
            const started = ds.build_started orelse return false;
            ds.build_ms = @intCast(@max(started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds(), 0));
            ds.build_started = null;
            return true;
        },
        .connected, .summary => {},
    }
    return false;
}

fn startBuild(ds: *DevServer) void {
    for (ds.build_steps.items) |step| ds.gpa.free(step.name);
    ds.build_steps.clearRetainingCapacity();
    ds.build_started = std.Io.Timestamp.now(ds.io, .awake);
    ds.build_ms = null;
}

// `summary` for the current or last build; null before the first.
fn summaryJson(ds: *DevServer) ?[]u8 {
    const io = ds.io;
    ds.event_mutex.lockUncancelable(io);
    defer ds.event_mutex.unlock(io);
    if (ds.build_started == null and ds.build_ms == null) return null;
    return ds.gpa.print("{f}", .{Notification{
        .type = .summary,
        .steps = ds.build_steps.items,
        .duration_ms = ds.build_ms,
        .running = ds.build_started != null,
    }}) catch null;
}

fn updateStickyState(ds: *DevServer, notification: Notification, json: []const u8) void {
    const io = ds.io;
    ds.event_mutex.lockUncancelable(io);
    defer ds.event_mutex.unlock(io);

    switch (notification.type) {
        .summary => {},
        .building, .progress, .@"error" => {
            const duplicated = ds.gpa.dupe(u8, json) catch return;
            if (ds.sticky_state_json) |prev| ds.gpa.free(prev);
            ds.sticky_state_json = duplicated;
        },
        .clear, .reload, .connected, .asset_update => {
            if (ds.sticky_state_json) |prev| {
                ds.gpa.free(prev);
                ds.sticky_state_json = null;
            }
        },
    }
}

/// `error_shell_html` with the current build state: its errors, or a spinner.
fn errorShell(ds: *DevServer) ![]u8 {
    const io = ds.io;
    var arena: std.heap.ArenaAllocator = .init(ds.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var steps: []Notification.Step = &.{};
    var elapsed_ms: ?u64 = null;
    const sticky = blk: {
        ds.event_mutex.lockUncancelable(io);
        defer ds.event_mutex.unlock(io);
        // Newest last; names are copied as the build may free them.
        const recent = ds.build_steps.items[ds.build_steps.items.len -| shell_steps..];
        steps = try a.alloc(Notification.Step, recent.len);
        for (steps, recent) |*dst, src| dst.* = .{ .name = try a.dupe(u8, src.name), .status = src.status, .ms = src.ms };
        if (ds.build_started) |started| elapsed_ms = @intCast(@max(started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds(), 0));
        break :blk if (ds.sticky_state_json) |json| try a.dupe(u8, json) else null;
    };
    const state: ?Notification = if (sticky) |json|
        std.json.parseFromSliceLeaky(Notification, a, json, .{ .ignore_unknown_fields = true }) catch null
    else
        null;

    var body: std.Io.Writer.Allocating = .init(a);
    const w = &body.writer;
    const diagnostics = if (state) |n| (if (n.type == .@"error") n.diagnostics orelse &.{} else &.{}) else &.{};
    if (diagnostics.len == 0) {
        const progress: ?Notification.Progress = if (state) |n| n.progress else null;
        try w.writeAll("<div class=\"c\"><div class=\"b\"><div class=\"h\">" ++ shell_spinner ++ "<strong>Building</strong><span class=\"x\">");
        if (elapsed_ms) |ms| try writeDuration(w, ms);
        try w.writeAll("</span></div>");
        if (progress) |p| {
            const pct = if (p.total > 0) @as(f64, @floatFromInt(p.completed)) * 100 / @as(f64, @floatFromInt(p.total)) else 0;
            try w.print("<div class=\"r\"><span class=\"n\">{f}</span><span class=\"x\">{d}/{d}</span></div><div class=\"p\"><div style=\"width:{d:.1}%\"></div></div>", .{
                escapeHtml(p.step orelse "Starting"),
                p.completed,
                p.total,
                pct,
            });
            if (p.phase) |phase| {
                try w.print("<div class=\"r\"><span class=\"n x\">{f}</span><span class=\"x\">", .{escapeHtml(phase.name)});
                if (phase.total > 0) {
                    try w.print("{d}/{d}", .{ phase.completed, phase.total });
                } else if (phase.completed > 0) {
                    try w.print("{d}", .{phase.completed});
                }
                try w.writeAll("</span></div>");
            }
        } else {
            try w.writeAll("<div class=\"r\"><span class=\"n\">Waiting for the first build step</span></div><div class=\"p\"><div></div></div>");
        }
        if (steps.len > 0) {
            try w.writeAll("<div class=\"l\">");
            var i = steps.len;
            while (i > 0) {
                i -= 1;
                const step = steps[i];
                const class = switch (step.status) {
                    .failure => " red",
                    .skipped => " x",
                    .success => "",
                };
                try w.print("<div class=\"r\"><span class=\"n{s}\">{f}</span><span class=\"x\">", .{ class, escapeHtml(step.name) });
                if (step.status == .skipped) try w.writeAll("skipped") else try writeDuration(w, step.ms);
                try w.writeAll("</span></div>");
            }
            try w.writeAll("</div>");
        }
        try w.writeAll("</div></div>");
    } else for (diagnostics) |d| {
        try w.writeAll("<div class=\"e\">");
        if (d.file.len > 0) try w.print("<div class=\"f\">{f}:{d}:{d}</div>", .{ escapeHtml(d.file), d.line, d.col });
        try w.print("<div class=\"m\">{f}</div>", .{escapeHtml(d.message)});
        if (d.source_html) |html| try w.print("<pre>{s}</pre>", .{html}) else if (d.source) |src| try w.print("<pre>{f}</pre>", .{escapeHtml(src)});
        try w.writeAll("</div>");
    }

    const marker = "<!--zx-body-->";
    const at = std.mem.find(u8, error_shell_html, marker) orelse return error.NoMarker;
    return std.mem.concat(ds.gpa, u8, &.{ error_shell_html[0..at], body.written(), error_shell_html[at + marker.len ..] });
}

// Finished steps the build shell lists.
const shell_steps = 10;

const shell_spinner = "<svg class=\"s\" width=\"14\" height=\"14\" viewBox=\"0 0 16 16\"><circle cx=\"8\" cy=\"8\" r=\"6\" fill=\"none\" stroke=\"#333\" stroke-width=\"2\"/><path d=\"M8 2a6 6 0 0 1 6 6\" fill=\"none\" stroke=\"#3b82f6\" stroke-width=\"2\" stroke-linecap=\"round\"/></svg>";

fn writeDuration(w: *std.Io.Writer, ms: u64) !void {
    if (ms < 1000) return w.print("{d}ms", .{ms});
    return w.print("{d:.1}s", .{@as(f64, @floatFromInt(ms)) / 1000});
}

const EscapedHtml = struct {
    text: []const u8,

    pub fn format(self: EscapedHtml, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.text) |c| switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            else => try w.writeByte(c),
        };
    }
};

fn escapeHtml(text: []const u8) EscapedHtml {
    return .{ .text = text };
}

/// Find a free OS-assigned port by briefly binding to port 0.
pub fn findFreePort(io: std.Io) !u16 {
    var server = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer server.deinit(io);
    return server.socket.address.getPort();
}

pub fn waitUntilInnerReady(ds: *DevServer, timeout_ms: u64) bool {
    const stream = ds.connectInner(timeout_ms) catch return false;
    stream.close(ds.io);
    return true;
}

// Retries while the inner app is (re)starting, spaced out so a restart isn't a connect storm.
fn connectInner(ds: *DevServer, timeout_ms: u64) !std.Io.net.Stream {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", ds.inner_port);
    const begin = std.Io.Timestamp.now(ds.io, .awake);
    while (true) {
        if (addr.connect(ds.io, .{ .mode = .stream })) |stream| return stream else |_| {}
        const elapsed: u64 = @intCast(begin.durationTo(std.Io.Timestamp.now(ds.io, .awake)).toMilliseconds());
        if (elapsed >= timeout_ms) return error.ConnectionRefused;
        ds.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

fn serve(ds: *DevServer) void {
    var retry_count: u8 = 0;

    while (true) {
        if (ds.shutting_down.load(.acquire)) return;
        const server = if (ds.tcp_server) |*s| s else return;
        const connection = server.accept(ds.io) catch |err| {
            if (ds.shutting_down.load(.acquire)) return;
            switch (err) {
                error.Canceled, error.Unexpected => {
                    retry_count += 1;
                    if (retry_count > 5) {
                        log.err("accept() failed {d} times, giving up: {s}", .{ retry_count - 1, @errorName(err) });
                        return;
                    }
                    log.warn("accept() failed (transient): {s}", .{@errorName(err)});
                    ds.io.sleep(.fromMilliseconds(50), .awake) catch {};
                    continue;
                },
                else => {
                    log.err("failed to accept connection: {s}", .{@errorName(err)});
                    return;
                },
            }
        };
        retry_count = 0;
        if (ds.shutting_down.load(.acquire)) {
            connection.close(ds.io);
            return;
        }
        const thread = std.Thread.spawn(.{}, handleConnection, .{ ds, connection }) catch |err| {
            log.err("unable to spawn connection thread: {s}", .{@errorName(err)});
            connection.close(ds.io);
            continue;
        };
        thread.detach();
    }
}

fn handleConnection(ds: *DevServer, stream: std.Io.net.Stream) void {
    _ = ds.active_workers.rmw(.Add, 1, .acq_rel);
    defer _ = ds.active_workers.rmw(.Sub, 1, .acq_rel);
    const live_token = ds.live_connections.track(stream) orelse {
        stream.close(ds.io);
        return;
    };
    defer {
        ds.live_connections.untrack(live_token);
        stream.close(ds.io);
    }
    if (ds.shutting_down.load(.acquire)) return;

    // Connection accepted
    log.debug("connection accepted", .{});

    var send_buffer: [4096]u8 = undefined;
    var recv_buffer: [4096]u8 = undefined;
    var connection_reader = stream.reader(ds.io, &recv_buffer);
    var connection_writer = stream.writer(ds.io, &send_buffer);
    var server: http.Server = .init(&connection_reader.interface, &connection_writer.interface);

    while (true) {
        var request = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            else => return log.debug("failed to receive http request: {s}", .{@errorName(err)}),
        };

        switch (request.upgradeRequested()) {
            .websocket => |opt_key| {
                var ws_target_split = std.mem.splitScalar(u8, request.head.target, '?');
                const ws_target_path = ws_target_split.first();
                if (!std.mem.eql(u8, ws_target_path, "/.well-known/_zx/devsocket")) {
                    log.debug("proxying websocket upgrade to inner: {s}", .{request.head.target});
                    const buffered_extra = request.server.reader.in.buffer[request.server.reader.in.seek..request.server.reader.in.end];
                    proxyWebSocket(ds, stream, request.head_buffer, buffered_extra) catch |err| {
                        log.debug("websocket proxy failed: {s}", .{@errorName(err)});
                    };
                    return;
                }

                const key = opt_key orelse return log.err("missing websocket key", .{});
                var web_socket = request.respondWebSocket(.{ .key = key }) catch {
                    return log.err("failed to respond web socket", .{});
                };
                serveWebSocket(ds, &web_socket, stream) catch |err| {
                    // Windows reports client disconnects as error.Unexpected.
                    log.debug("websocket closed: {s}", .{@errorName(err)});
                    return;
                };
                return;
            },
            .other => |name| return log.err("unknown upgrade request: {s}", .{name}),
            .none => {
                ds.serveRequest(&request, stream) catch |err| switch (err) {
                    error.AlreadyReported => return,
                    else => {
                        log.err("failed to serve '{s}': {s}", .{ request.head.target, @errorName(err) });
                        return;
                    },
                };
            },
        }
    }
}

const cors_headers = [_]http.Header{
    .{ .name = "Access-Control-Allow-Origin", .value = "*" },
    .{ .name = "Access-Control-Allow-Methods", .value = "GET, POST, OPTIONS" },
    .{ .name = "Access-Control-Allow-Headers", .value = "Content-Type, x-zx-devtool, x-zx-devtool-include-native, x-zx-devtool-include-props, x-zx-devtool-include-attributes, x-zx-devtool-trace, x-zx-devtool-since" },
    .{ .name = "Access-Control-Allow-Private-Network", .value = "true" },
};

fn serveRequest(ds: *DevServer, req: *http.Server.Request, client_stream: std.Io.net.Stream) !void {
    const target = req.head.target;
    var target_split = std.mem.splitScalar(u8, target, '?');
    const target_path = target_split.first();
    const target_query = target_split.rest();

    // 1. Intercept system requests (dev server only)
    if (std.mem.startsWith(u8, target_path, "/.well-known/_zx/")) {
        if (std.mem.eql(u8, target_path, "/.well-known/_zx/open-in-editor")) {
            log.debug("open-in-editor matched: {s}", .{target});
            if (req.head.method == .OPTIONS) {
                try req.respond("", .{
                    .status = .ok,
                    .extra_headers = &(cors_headers ++ [_]http.Header{
                        .{ .name = "Connection", .value = "close" },
                    }),
                });
                return;
            }
            handleOpenInEditor(ds, target) catch |err| {
                log.debug("handleOpenInEditor failed: {s}", .{@errorName(err)});
            };
            // 204 keeps the browser on the current page when opened via a plain link.
            try req.respond("", .{
                .status = .no_content,
                .extra_headers = &(cors_headers ++ [_]http.Header{
                    .{ .name = "Connection", .value = "close" },
                }),
            });
            return;
        }

        if (std.mem.eql(u8, target_path, "/.well-known/_zx/app")) {
            if (req.head.method == .OPTIONS) {
                try req.respond("", .{
                    .status = .ok,
                    .extra_headers = &(cors_headers ++ [_]http.Header{
                        .{ .name = "Connection", .value = "close" },
                    }),
                });
                return;
            }
            const body = try buildAppInfoJson(ds);
            defer ds.gpa.free(body);
            try req.respond(body, .{
                .extra_headers = &(cors_headers ++ [_]http.Header{
                    .{ .name = "Content-Type", .value = "application/json" },
                    .{ .name = "Cache-Control", .value = "no-cache, no-store" },
                    .{ .name = "Connection", .value = "close" },
                }),
            });
            return;
        }

        if (std.mem.eql(u8, target_path, "/.well-known/_zx/bundle")) {
            var arena: std.heap.ArenaAllocator = .init(ds.gpa);
            defer arena.deinit();
            const body = if (req.head.method == .OPTIONS) "" else try ds.bundleJson(arena.allocator());
            try req.respond(body, .{
                .extra_headers = &(cors_headers ++ [_]http.Header{
                    .{ .name = "Content-Type", .value = "application/json" },
                    .{ .name = "Cache-Control", .value = "no-cache, no-store" },
                    .{ .name = "Connection", .value = "close" },
                }),
            });
            return;
        }

        if (std.mem.eql(u8, target_path, "/.well-known/_zx/mcp")) {
            try ds.serveMcp(req);
            return error.AlreadyReported;
        }

        if (ds.receive_telemetry) {
            if (std.mem.eql(u8, target_path, otlp_path ++ "/v1/traces")) return ds.receiveOtlp(req, .traces);
            if (std.mem.eql(u8, target_path, otlp_path ++ "/v1/logs")) return ds.receiveOtlp(req, .logs);
        }

        // Devtool: rewrite to the inspected app path and ask the app for JSON via header.
        if (std.mem.eql(u8, target_path, "/.well-known/_zx/devtool")) {
            if (req.head.method == .OPTIONS) {
                try req.respond("", .{
                    .status = .ok,
                    .extra_headers = &(cors_headers ++ [_]http.Header{
                        .{ .name = "Connection", .value = "close" },
                    }),
                });
                return;
            }

            if (ds.receive_telemetry and queryParam(target_query, "telemetry") != null) {
                var arena: std.heap.ArenaAllocator = .init(ds.gpa);
                defer arena.deinit();
                const after = std.fmt.parseInt(u64, queryParam(target_query, "since") orelse "", 10) catch 0;
                const lines = try ds.selectTraces(arena.allocator(), queryParam(target_query, "trace"), after);
                return req.respond(lines.body, .{
                    .keep_alive = false,
                    .extra_headers = &(cors_headers ++ [_]http.Header{
                        .{ .name = "Access-Control-Expose-Headers", .value = "x-zx-telemetry-offset" },
                        .{ .name = "x-zx-telemetry-offset", .value = try arena.allocator().print("{d}", .{lines.offset}) },
                        .{ .name = "Content-Type", .value = "application/json" },
                        .{ .name = "Cache-Control", .value = "no-cache, no-store" },
                    }),
                });
            }

            const buffered_extra = req.server.reader.in.buffer[req.server.reader.in.seek..req.server.reader.in.end];
            var rewrite = try buildDevtoolProxyRewrite(ds.gpa, target_query);
            defer ds.gpa.free(rewrite.rewrite_target);
            if (ds.receive_telemetry) {
                const target_marked = try otlp.marked(ds.gpa, rewrite.rewrite_target);
                ds.gpa.free(rewrite.rewrite_target);
                rewrite.rewrite_target = target_marked;
            }
            defer ds.gpa.free(rewrite.extra_headers);

            log.debug("devtool proxy → {s} ({s})", .{ rewrite.rewrite_target, rewrite.mode });
            proxyToInner(ds, client_stream, req.head_buffer, buffered_extra, .{
                .rewrite_target = rewrite.rewrite_target,
                .extra_headers = rewrite.extra_headers,
            }) catch |err| {
                log.debug("devtool proxy failed ({s})", .{@errorName(err)});
                try req.respond("{\"error\":\"app unavailable\"}", .{
                    .status = .bad_gateway,
                    .extra_headers = &(cors_headers ++ [_]http.Header{
                        .{ .name = "Content-Type", .value = "application/json" },
                        .{ .name = "Connection", .value = "close" },
                    }),
                });
                return error.AlreadyReported;
            };
            return error.AlreadyReported;
        }
    }

    // 2. Everything else goes to the inner app
    log.debug("proxyToInner: {s}", .{target});
    const buffered_extra = req.server.reader.in.buffer[req.server.reader.in.seek..req.server.reader.in.end];

    // For app proxying, we currently only proxy ONE request per connection.
    // This is because proxyToInner pipes raw streams.
    proxyToInner(ds, client_stream, req.head_buffer, buffered_extra, .{}) catch |err| {
        // If the inner app isn't running (build errors, first startup, etc.),
        // serve the error shell: build state as HTML, refreshing until it is.
        log.debug("proxyToInner failed ({s}), serving error shell", .{@errorName(err)});
        const shell = ds.errorShell() catch try ds.gpa.dupe(u8, error_shell_html);
        defer ds.gpa.free(shell);
        try req.respond(shell, .{
            .status = .service_unavailable,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                .{ .name = "Cache-Control", .value = "no-cache, no-store" },
                .{ .name = "Connection", .value = "close" },
            },
        });
        return error.AlreadyReported;
    };

    // After proxyToInner returns, the connection is typically exhausted.
    return error.AlreadyReported;
}

const max_otlp_body = 16 * 1024 * 1024;

fn receiveOtlp(ds: *DevServer, req: *http.Server.Request, signal: enum { traces, logs }) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ds.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var headers = req.iterateHeaders();
    while (headers.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "origin") and !origin.trusted(h.value)) return req.respond("Forbidden", .{ .status = .forbidden, .keep_alive = false });
    }
    if (req.head.method != .POST) return req.respond("", .{ .status = .method_not_allowed, .keep_alive = false });

    const reader = try req.readerExpectContinue(try arena.alloc(u8, 4096));
    const body = reader.allocRemaining(arena, .limited(max_otlp_body)) catch |err| switch (err) {
        error.StreamTooLong => return req.respond("", .{ .status = .content_too_large, .keep_alive = false }),
        else => |e| return e,
    };
    switch (signal) {
        .traces => ds.addTraces(arena, body) catch |err| {
            log.debug("bad OTLP traces: {t}", .{err});
            return req.respond("", .{ .status = .bad_request, .keep_alive = false });
        },
        // The host prints these itself.
        .logs => {},
    }
    try req.respond("{}", .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
    });
}

fn addTraces(ds: *DevServer, arena: Allocator, body: []const u8) !void {
    const batch = try otlp.read(arena, body);
    if (batch.json) |json| {
        ds.traces_mutex.lockUncancelable(ds.io);
        defer ds.traces_mutex.unlock(ds.io);
        if (ds.traces.items.len + json.len > max_traces) ds.traces.clearRetainingCapacity();
        try ds.traces.ensureUnusedCapacity(ds.gpa, json.len + 1);
        ds.traces.appendSliceAssumeCapacity(json);
        ds.traces.appendAssumeCapacity('\n');
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    for (batch.requests) |r| {
        if (AccessLog.isNoisyPath(r.path)) continue;
        try out.writer.print("info: {f}\n", .{AccessLog.Line{ .method = r.method, .path = r.path, .status = r.status, .duration = r.duration }});
    }
    if (out.written().len > 0) {
        const stderr = std.Io.File.stderr();
        if (ds.spinner) |s| s.writeAbove(ds.io, stderr, out.written()) else stderr.writeStreamingAll(ds.io, out.written()) catch {};
    }
}

fn selectTraces(ds: *DevServer, arena: Allocator, id: ?[]const u8, after: u64) !trace.Lines {
    ds.traces_mutex.lockUncancelable(ds.io);
    defer ds.traces_mutex.unlock(ds.io);
    return trace.select(arena, ds.traces.items, id, after);
}

const max_mcp_body = 1024 * 1024;

// One JSON-RPC message per POST. No CORS: agents aren't web pages, and those that are get turned away.
fn serveMcp(ds: *DevServer, req: *http.Server.Request) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ds.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var headers: Mcp.Headers = .{};
    var from: ?[]const u8 = null;
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        // Reading the body reuses the head's memory.
        if (std.ascii.eqlIgnoreCase(h.name, "origin")) from = try arena.dupe(u8, h.value);
        if (std.ascii.eqlIgnoreCase(h.name, "mcp-protocol-version")) headers.protocol_version = try arena.dupe(u8, h.value);
        if (std.ascii.eqlIgnoreCase(h.name, "mcp-method")) headers.method = try arena.dupe(u8, h.value);
        if (std.ascii.eqlIgnoreCase(h.name, "mcp-name")) headers.name = try arena.dupe(u8, h.value);
    }
    if (!origin.trusted(from)) return req.respond("Forbidden", .{ .status = .forbidden, .keep_alive = false });
    if (req.head.method != .POST) return req.respond("", .{
        .status = .method_not_allowed,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Allow", .value = "POST" }},
    });

    const reader = try req.readerExpectContinue(try arena.alloc(u8, 4096));
    const body = reader.allocRemaining(arena, .limited(max_mcp_body)) catch |err| switch (err) {
        error.StreamTooLong => return req.respond("", .{ .status = .content_too_large, .keep_alive = false }),
        else => |e| return e,
    };
    const reply = try Mcp.reply(arena, .{ .ptr = ds, .askFn = &askApp, .localFn = &askSelf }, body, headers);
    try req.respond(reply.body, .{
        .status = if (reply.body.len == 0) .accepted else reply.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Cache-Control", .value = "no-store" },
        },
    });
}

fn askApp(ptr: *anyopaque, arena: Allocator, ask: Mcp.Ask) anyerror![]const u8 {
    const ds: *DevServer = @ptrCast(@alignCast(ptr));
    if (ds.receive_telemetry) for (ask.headers) |h| {
        if (std.mem.eql(u8, h.name, "x-zx-devtool") and std.mem.eql(u8, h.value, "telemetry"))
            return (try ds.selectTraces(arena, null, 0)).body;
    };
    const path = if (ds.receive_telemetry) try otlp.marked(arena, ask.path) else ask.path;
    var client: http.Client = .{ .allocator = arena, .io = ds.io };
    var out: std.Io.Writer.Allocating = .init(arena);
    const result = client.fetch(.{
        .location = .{ .url = try arena.print("http://127.0.0.1:{d}{s}", .{ ds.inner_port, path }) },
        .method = if (ask.body == null) .GET else .POST,
        .payload = ask.body,
        .keep_alive = false,
        .headers = if (ask.body == null) .{} else .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = ask.headers,
        .response_writer = &out.writer,
    }) catch return error.AppUnavailable;
    if (@backingInt(result.status) >= 400) return error.AppRefused;
    return out.written();
}

fn askSelf(ptr: *anyopaque, arena: Allocator, what: Mcp.Local) anyerror![]const u8 {
    const ds: *DevServer = @ptrCast(@alignCast(ptr));
    switch (what) {
        .bundle => return ds.bundleJson(arena),
        .build => {
            ds.event_mutex.lockUncancelable(ds.io);
            defer ds.event_mutex.unlock(ds.io);
            return arena.dupe(u8, ds.sticky_state_json orelse "{\"type\":\"clear\"}");
        },
    }
}

const DevtoolProxyRewrite = struct {
    mode: []const u8,
    rewrite_target: []u8,
    extra_headers: []http.Header,
};

fn buildDevtoolProxyRewrite(allocator: Allocator, query: []const u8) !DevtoolProxyRewrite {
    if (queryParam(query, "info") != null) {
        const headers = try allocator.dupe(http.Header, &.{
            .{ .name = "x-zx-devtool", .value = "info" },
        });
        return .{
            .mode = "info",
            .rewrite_target = try allocator.dupe(u8, "/"),
            .extra_headers = headers,
        };
    }

    if (queryParam(query, "telemetry") != null) {
        var list: std.ArrayList(http.Header) = .empty;
        errdefer list.deinit(allocator);
        try list.append(allocator, .{ .name = "x-zx-devtool", .value = "telemetry" });
        if (queryParam(query, "trace")) |v| try list.append(allocator, .{ .name = "x-zx-devtool-trace", .value = v });
        if (queryParam(query, "since")) |v| try list.append(allocator, .{ .name = "x-zx-devtool-since", .value = v });
        const headers = try list.toOwnedSlice(allocator);
        return .{
            .mode = "telemetry",
            .rewrite_target = try allocator.dupe(u8, "/"),
            .extra_headers = headers,
        };
    }

    for ([_][]const u8{ "storage", "services" }) |mode| if (queryParam(query, mode) != null) {
        const headers = try allocator.dupe(http.Header, &.{
            .{ .name = "x-zx-devtool", .value = mode },
        });
        return .{
            .mode = mode,
            .rewrite_target = try allocator.dupe(u8, "/"),
            .extra_headers = headers,
        };
    };

    const is_meta = queryParam(query, "meta") != null;
    if (is_meta) {
        const headers = try allocator.dupe(http.Header, &.{
            .{ .name = "x-zx-devtool", .value = "meta" },
        });
        return .{
            .mode = "meta",
            .rewrite_target = try allocator.dupe(u8, "/"),
            .extra_headers = headers,
        };
    }

    const path = queryParam(query, "path") orelse "/";
    const include_native = queryParam(query, "include_native") orelse "1";
    const include_props = queryParam(query, "include_props") orelse "1";
    const include_attributes = queryParam(query, "include_attributes") orelse "1";
    const headers = try allocator.alloc(http.Header, 4);
    headers[0] = .{ .name = "x-zx-devtool", .value = "components" };
    headers[1] = .{ .name = "x-zx-devtool-include-native", .value = include_native };
    headers[2] = .{ .name = "x-zx-devtool-include-props", .value = include_props };
    headers[3] = .{ .name = "x-zx-devtool-include-attributes", .value = include_attributes };
    return .{
        .mode = "components",
        .rewrite_target = try allocator.dupe(u8, path),
        .extra_headers = headers,
    };
}

fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var iter = std.mem.splitScalar(u8, query, '&');
    while (iter.next()) |pair| {
        var kv = std.mem.splitScalar(u8, pair, '=');
        const k = kv.first();
        if (std.mem.eql(u8, k, key)) {
            const v = kv.rest();
            return if (v.len == 0) "" else v;
        }
    }
    return null;
}

fn buildAppInfoJson(ds: *DevServer) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(ds.gpa);
    errdefer aw.deinit();

    var exe_path_owned: ?[]const u8 = null;
    defer if (exe_path_owned) |p| ds.gpa.free(p);
    var route_count: usize = 0;
    var injection_ids: std.ArrayList([]const u8) = .empty;
    defer {
        for (injection_ids.items) |id| ds.gpa.free(id);
        injection_ids.deinit(ds.gpa);
    }

    if (ds.install_prefix.len > 0) {
        const manifest_path = try std.Io.Dir.path.join(ds.gpa, &.{ ds.install_prefix, "manifest", "app.zon" });
        defer ds.gpa.free(manifest_path);
        if (std.Io.Dir.cwd().readFileAlloc(ds.io, manifest_path, ds.gpa, .unlimited)) |source| {
            defer ds.gpa.free(source);
            if (source.len > 0) {
                const source_z = try ds.gpa.dupeSentinel(u8, source, 0);
                defer ds.gpa.free(source_z);
                var arena = std.heap.ArenaAllocator.init(ds.gpa);
                defer arena.deinit();
                var diagnostics: std.zon.parse.Diagnostics = undefined;
                if (std.zon.parse.fromSlice(Manifest.App, .{
                    .gpa = ds.gpa,
                    .arena = arena.allocator(),
                    .source = source_z,
                    .diagnostics = &diagnostics,
                    .ignore_unknown_fields = true,
                })) |manifest| {
                    if (manifest.exe_path) |p| {
                        exe_path_owned = try ds.gpa.dupe(u8, p);
                    }
                    for (manifest.routes) |route| route_count += @intFromBool(!route.isFolder());
                    for (manifest.injections) |inj| {
                        if (inj.id) |id| try injection_ids.append(ds.gpa, try ds.gpa.dupe(u8, id));
                    }
                } else |_| {}
            }
        } else |_| {}
    }

    const Payload = struct {
        outer_port: u16,
        inner_port: u16,
        install_prefix: []const u8,
        exe_path: ?[]const u8,
        route_count: usize,
        injection_count: usize,
        injections: []const []const u8,
    };

    try std.json.Stringify.value(Payload{
        .outer_port = ds.address.getPort(),
        .inner_port = ds.inner_port,
        .install_prefix = ds.install_prefix,
        .exe_path = exe_path_owned,
        .route_count = route_count,
        .injection_count = injection_ids.items.len,
        .injections = injection_ids.items,
    }, .{ .emit_null_optional_fields = true }, &aw.writer);

    return try aw.toOwnedSlice();
}

const ProxyOptions = struct {
    rewrite_target: ?[]const u8 = null,
    extra_headers: []const http.Header = &.{},
};

fn serveWebSocket(ds: *DevServer, sock: *http.Server.WebSocket, stream: std.Io.net.Stream) !noreturn {
    // Send initial connected message (also flushes the 101 handshake response).
    log.debug("ws: sending connected message", .{});
    const connected = try ds.gpa.print("{f}", .{Notification{ .type = .connected }});
    defer ds.gpa.free(connected);

    sock.writeMessage(connected, .text) catch |err| {
        log.err("ws: failed to send connected message: {s}", .{@errorName(err)});
        return err;
    };
    log.debug("ws: connected message sent", .{});

    // Drain incoming frames on a dedicated thread - mirrors WebServer.zig's
    // recvWebSocketMessages pattern. Without this, the connection stalls because
    // unread frames (pings, close frames, etc.) block the underlying TCP stream.
    // Set by the recv thread when the client goes away, so this loop exits
    // right away instead of holding its thread until the next 30 s ping.
    var closed: std.atomic.Value(bool) = .init(false);
    const recv_thread = std.Thread.spawn(.{}, recvWebSocketFrames, .{ ds, sock, &closed }) catch |err| {
        log.err("ws: failed to spawn recv thread: {s}", .{@errorName(err)});
        return err;
    };
    defer recv_thread.join();
    defer stream.shutdown(ds.io, .recv) catch {};
    log.debug("ws: recv thread spawned, entering event loop", .{});

    const io = ds.io;
    var sticky_snapshot: ?[]u8 = null;
    var last_id: u32 = 0;
    ds.event_mutex.lockUncancelable(io);
    last_id = ds.event_head;
    if (ds.sticky_state_json) |json| {
        sticky_snapshot = ds.gpa.dupe(u8, json) catch null;
    }
    ds.event_mutex.unlock(io);

    if (sticky_snapshot) |json| {
        defer ds.gpa.free(json);
        try sock.writeMessage(json, .text);
    }
    if (ds.summaryJson()) |json| {
        defer ds.gpa.free(json);
        try sock.writeMessage(json, .text);
    }

    while (true) {
        if (ds.shutting_down.load(.acquire)) return error.ShuttingDown;
        if (closed.load(.acquire)) return error.ConnectionClosed;
        const cur = ds.update_id.load(.acquire);
        if (cur == last_id) {
            // No pending event - wait up to 30 s then ping to keep the connection alive.
            io.futexWaitTimeout(u32, &ds.update_id.raw, last_id, .{ .duration = .{ .raw = .{ .nanoseconds = 30 * std.time.ns_per_s }, .clock = .awake } }) catch {
                try sock.writeMessage("", .ping);
                continue;
            };
            continue;
        }

        // Read the current event under the lock, then release before I/O.
        ds.event_mutex.lockUncancelable(io);
        const head = ds.event_head;
        if (head == last_id) {
            ds.event_mutex.unlock(io);
            continue;
        }
        if (head -% last_id > event_queue_cap) {
            last_id = head - event_queue_cap;
        }
        const event_index = last_id % event_queue_cap;
        const json_copy = ds.gpa.dupe(u8, ds.event_queue[event_index].json) catch {
            ds.event_mutex.unlock(io);
            last_id +%= 1;
            continue;
        };
        ds.event_mutex.unlock(io);

        last_id +%= 1;

        defer ds.gpa.free(json_copy);
        try sock.writeMessage(json_copy, .text);
    }
}

/// Continuously reads and discards incoming WebSocket frames so the TCP receive
/// buffer never fills up and control frames (pings, close) are consumed.
fn recvWebSocketFrames(ds: *DevServer, sock: *http.Server.WebSocket, closed: *std.atomic.Value(bool)) void {
    log.debug("ws: recv thread started", .{});
    while (true) {
        const msg = sock.readSmallMessage() catch |err| {
            log.debug("ws: recv thread exiting: {s}", .{@errorName(err)});
            closed.store(true, .release);
            // Waiters re-check their own state, so waking all of them is harmless.
            ds.io.futexWake(u32, &ds.update_id.raw, std.math.maxInt(u32));
            return;
        };
        log.debug("ws: received frame opcode={s} len={d}", .{ @tagName(msg.opcode), msg.data.len });
    }
}

/// Proxy a request to the inner app binary.
/// `head_buffer`     - raw HTTP request head (including terminating \r\n\r\n).
/// `buffered_extra`  - body bytes already consumed by the http.Server reader.
fn proxyToInner(
    ds: *DevServer,
    client: std.Io.net.Stream,
    head_buffer: []const u8,
    buffered_extra: []const u8,
    opts: ProxyOptions,
) !void {
    const inner = try ds.connectInner(2000);
    defer inner.close(ds.io);
    // We MUST force the inner server to close the connection, otherwise the browser
    // will try to reuse this connection (which we are currently piping raw)
    // for subsequent requests that might need to be intercepted by the DevServer.

    // Find the end of headers
    const end_idx = std.mem.find(u8, head_buffer, "\r\n\r\n") orelse head_buffer.len;
    var header_part = head_buffer[0..end_idx];

    var rewritten_owned: ?[]u8 = null;
    defer if (rewritten_owned) |buf| ds.gpa.free(buf);
    if (opts.rewrite_target) |new_target| {
        rewritten_owned = try rewriteRequestTarget(ds.gpa, header_part, new_target);
        header_part = rewritten_owned.?;
    }

    var transformed = std.ArrayList(u8).empty;
    defer transformed.deinit(ds.gpa);

    const keep_alive = "keep-alive";
    const close = "close";

    if (std.mem.find(u8, header_part, keep_alive) != null) {
        const count = std.mem.count(u8, header_part, keep_alive);
        const new_len = header_part.len - (count * (keep_alive.len - close.len));
        try transformed.resize(ds.gpa, new_len);
        _ = std.mem.replace(u8, header_part, keep_alive, close, transformed.items);
    } else if (std.mem.find(u8, header_part, "Connection:") == null) {
        try transformed.appendSlice(ds.gpa, header_part);
        try transformed.appendSlice(ds.gpa, "\r\nConnection: close");
    } else {
        try transformed.appendSlice(ds.gpa, header_part);
    }

    for (opts.extra_headers) |h| {
        const line = try ds.gpa.print("\r\n{s}: {s}", .{ h.name, h.value });
        defer ds.gpa.free(line);
        try transformed.appendSlice(ds.gpa, line);
    }
    try transformed.appendSlice(ds.gpa, "\r\n\r\n");

    var inner_writer_buf: [4096]u8 = undefined;
    var inner_writer = inner.writer(ds.io, &inner_writer_buf);
    try inner_writer.interface.writeAll(transformed.items);

    // Forward any body bytes already buffered by the http.Server reader.
    if (buffered_extra.len > 0) try inner_writer.interface.writeAll(buffered_extra);
    try inner_writer.interface.flush();

    // Windows can report ERROR_INVALID_PARAMETER from ReadFile when combining
    // this shutdown-based bidirectional copy pattern with sockets. Use a
    // simpler one-way response copy there.
    if (builtin.os.tag == .windows) {
        copyStream(ds.io, inner, client);
        return;
    }

    // Bidirectional pipe: remaining request body client→inner, response inner→client.
    // The inner→client thread shuts down the client write side when inner closes,
    // which unblocks the client→inner copy loop below.
    const fwd = std.Thread.spawn(.{}, copyStreamThenShutdown, .{ ds.io, inner, client }) catch return;
    defer fwd.join();

    copyStream(ds.io, client, inner);

    // Unblock the inner→client thread if client closed first.
    inner.shutdown(ds.io, .recv) catch {};
}

fn rewriteRequestTarget(allocator: Allocator, header_part: []const u8, new_target: []const u8) ![]u8 {
    const line_end = std.mem.find(u8, header_part, "\r\n") orelse return error.InvalidRequest;
    const first_line = header_part[0..line_end];
    const rest = header_part[line_end..];

    const method_end = std.mem.findScalar(u8, first_line, ' ') orelse return error.InvalidRequest;
    const after_method = first_line[method_end + 1 ..];
    const target_end = std.mem.findScalar(u8, after_method, ' ') orelse return error.InvalidRequest;
    const version = after_method[target_end + 1 ..];

    return allocator.print("{s} {s} {s}{s}", .{
        first_line[0..method_end],
        new_target,
        version,
        rest,
    });
}

fn proxyWebSocket(
    ds: *DevServer,
    client: std.Io.net.Stream,
    head_buffer: []const u8,
    buffered_extra: []const u8,
) !void {
    const inner = try ds.connectInner(2000);
    defer inner.close(ds.io);

    var inner_writer_buf: [4096]u8 = undefined;
    var inner_writer = inner.writer(ds.io, &inner_writer_buf);
    try inner_writer.interface.writeAll(head_buffer);
    if (buffered_extra.len > 0) try inner_writer.interface.writeAll(buffered_extra);
    try inner_writer.interface.flush();

    const fwd = std.Thread.spawn(.{}, copyStreamThenShutdown, .{ ds.io, inner, client }) catch return;
    defer fwd.join();

    copyStream(ds.io, client, inner);
    inner.shutdown(ds.io, .recv) catch {};
}

/// Copy src→dst, then shut down the dst send side so the peer's read unblocks.
fn copyStreamThenShutdown(io: std.Io, src: std.Io.net.Stream, dst: std.Io.net.Stream) void {
    copyStream(io, src, dst);
    dst.shutdown(io, .send) catch {};
}

fn copyStream(io: std.Io, src: std.Io.net.Stream, dst: std.Io.net.Stream) void {
    var read_buf: [65536]u8 = undefined;
    var reader_state: [1024]u8 = undefined;
    var writer_state: [1024]u8 = undefined;
    var reader = src.reader(io, &reader_state);
    var writer = dst.writer(io, &writer_state);

    while (true) {
        var data: [1][]u8 = .{&read_buf};
        const n = reader.interface.readVec(&data) catch return;
        if (n == 0) return;
        writer.interface.writeAll(read_buf[0..n]) catch return;
        writer.interface.flush() catch return;
    }
}

// Diagnostics integration
fn handleOpenInEditor(ds: *DevServer, target: []const u8) !void {
    const query_pos = std.mem.find(u8, target, "?") orelse return;
    const query = target[query_pos + 1 ..];

    var it = std.mem.splitScalar(u8, query, '&');
    var file: ?[]const u8 = null;
    var line: ?[]const u8 = null;
    var col: ?[]const u8 = null;

    while (it.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "file=")) {
            file = pair[5..];
        } else if (std.mem.startsWith(u8, pair, "line=")) {
            line = pair[5..];
        } else if (std.mem.startsWith(u8, pair, "col=")) {
            col = pair[4..];
        }
    }

    if (file) |f_enc| {
        const decoded_file = try urlDecode(ds.gpa, f_enc);
        defer ds.gpa.free(decoded_file);

        const l_str = line orelse "1";
        const c_str = col orelse "1";
        const l_num = std.fmt.parseInt(u32, l_str, 10) catch 1;
        const c_num = std.fmt.parseInt(u32, c_str, 10) catch 1;

        // Remap generated .zig (+ line/col) back to original .zx when possible.
        var open_file: []const u8 = decoded_file;
        var open_line_buf: [16]u8 = undefined;
        var open_col_buf: [16]u8 = undefined;
        var open_line: []const u8 = l_str;
        var open_col: []const u8 = c_str;
        var remapped_owned: ?[]u8 = null;
        defer if (remapped_owned) |p| ds.gpa.free(p);

        const manifest_dir: ?[]const u8 = if (ds.transpile_dir.len == 0)
            util.resolveTranspileDir(ds.io, ds.gpa, ds.manifest_path) catch null
        else
            null;
        defer if (manifest_dir) |dir| ds.gpa.free(dir);

        if (Diagnostics.remapLocation(ds.gpa, decoded_file, l_num, c_num, .{
            .io = ds.io,
            .require_mapping = false,
            .transpile_dir = manifest_dir orelse ds.transpile_dir,
        })) |maybe| {
            if (maybe) |remapped| {
                remapped_owned = remapped.file;
                open_file = remapped.file;
                open_line = std.mem.print(&open_line_buf, "{d}", .{remapped.line}) catch l_str;
                open_col = std.mem.print(&open_col_buf, "{d}", .{remapped.col}) catch c_str;
                log.debug("open-in-editor remapped {s}:{d} → {s}:{d}", .{ decoded_file, l_num, open_file, remapped.line });
            }
        } else |_| {}

        const args = try IdeScheme.detect(ds.gpa, ds.env_map, open_file, open_line, open_col);
        defer {
            for (args) |arg| ds.gpa.free(arg);
            ds.gpa.free(args);
        }

        if (args.len == 0) return;
        log.debug("opening in editor: {s}", .{args[0]});

        var child_proc = std.process.spawn(ds.io, .{
            .argv = args,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            log.debug("editor failed to spawn: {s}", .{@errorName(err)});
            return;
        };
        _ = child_proc.wait(ds.io) catch {};
    }
}

fn urlDecode(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
    const buf = try allocator.dupe(u8, encoded);
    errdefer allocator.free(buf);
    const decoded = std.Uri.percentDecodeInPlace(buf);
    if (decoded.ptr != buf.ptr) {
        @memmove(buf[0..decoded.len], decoded);
    }
    return try allocator.realloc(buf, decoded.len);
}

const IdeScheme = @import("IdeScheme.zig");
const Diagnostics = @import("Diagnostics.zig");
