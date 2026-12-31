const Wasm = @This();

const std = @import("std");
const builtin = @import("builtin");
const app_opts = @import("app_opts");

const zx = @import("../../../../root.zig");
const App = @import("../../App.zig");
const Server = @import("../Server.zig");
const ext = @import("../../../server/wasm/extern.zig");
const imports = @import("../../../wasm/imports.zig");
const core_handler = @import("../Router/Handler.zig");
const render = @import("../../../server/render.zig");
const PageCache = @import("../../../server/PageCache.zig");

const Router = zx.Router;
const Conn = zx.http.Conn;
const Live = @import("../../http/Live.zig");
const Capture = @import("Capture.zig");
pub const Host = @import("Host.zig");
const HeaderEntry = zx.http.Conn.HeaderEntry;
const Method = zx.server.Request.Method;

const base_path = app_opts.app_base_path;
const feat_cache = app_opts.feat_cache_server;
const is_dev = App.mode == .dev;

var g_inita: zx.Init = undefined;
var g_request_arena: std.heap.ArenaAllocator = .init(zx.allocator);

pub fn server(inita: zx.Init) Server {
    g_inita = inita;
    return .{ .userdata = null, .vtable = &vtable };
}

const vtable = Server.VTable{
    .start = &start,
    .stop = Server.failing_vtable.stop,
    .deinit = Server.failing_vtable.deinit,
    .info = Server.failing_vtable.info,
};

fn start(_: ?*anyopaque) anyerror!void {
    if (!Host.stdio and ext.sys.reuse()) {
        // The host serves each request through `__zx_serve` on this initialized instance.
        ext.sys.park();
        return;
    }
    return run(g_inita);
}

pub fn serveCurrent() callconv(.c) void {
    defer _ = g_request_arena.reset(.retain_capacity);
    serve(g_inita, g_request_arena.allocator()) catch |err| {
        std.log.err("request failed: {s}", .{@errorName(err)});
    };
}

const SocketEvent = enum(u32) { open, text, binary, close };

/// `ptr` is a `__zx_alloc` buffer holding the path the socket was upgraded at, its upgrade
/// data and the message. Events of different sockets interleave wherever a handler suspends.
pub fn socketEvent(
    event: SocketEvent,
    id: u32,
    ptr: [*]u8,
    path_len: usize,
    data_len: usize,
    message_len: usize,
) callconv(.c) void {
    const bytes = ptr[0 .. path_len + data_len + message_len];
    defer imports.free(bytes);
    const path = bytes[0..path_len];
    const data: ?[]const u8 = if (data_len > 0) bytes[path_len..][0..data_len] else null;
    const message = bytes[path_len + data_len ..];

    const match = Router.matchRoute(path, .{ .match = .exact }) orelse return;
    const handlers = match.route.route orelse return;
    const socket: zx.websocket.Conn = .{
        .transport = .{ .userdata = @ptrFromInt(id), .vtable = &HostSocket.vtable },
        .attached = true,
    };
    const io = zx.io.of(g_inita);
    const gpa = zx.allocator;
    switch (event) {
        .open => if (handlers.socket_open) |onOpen| onOpen(socket, data, gpa, gpa, io),
        .text, .binary => {
            const received: zx.websocket.Message = if (event == .text) .{ .text = message } else .{ .binary = message };
            if (handlers.socket) |onMessage| onMessage(socket, received, data, gpa, gpa, io);
        },
        .close => if (handlers.socket_close) |onClose| onClose(socket, data, gpa, io),
    }
}

// `ptr` is a `__zx_alloc` buffer holding the job's id and body. Returns -1 once it is done, else
// the seconds to wait before trying again. Jobs interleave wherever one suspends.
pub fn runJob(ptr: [*]u8, id_len: usize, body_len: usize, attempt: u32) callconv(.c) i32 {
    const bytes = ptr[0 .. id_len + body_len];
    defer imports.free(bytes);
    if (comptime !app_opts.feat_queue_server) {
        std.log.err("zx.queue needs `.features.queue` in build.zig", .{});
        return 0;
    }
    return switch (zx.Queue.jobs.executeRegistered(zx.allocator, zx.io.of(g_inita), bytes[0..id_len], attempt, bytes[id_len..])) {
        .done => -1,
        .canceled => 0,
        .failed => |failed| std.math.lossyCast(i32, failed.retry_after.toSeconds()),
    };
}

const HostSocket = struct {
    const vtable: zx.http.Transport.VTable = table: {
        var table = zx.http.Transport.failing_vtable;
        table.wsSend = &send;
        table.wsClose = &close;
        table.wsSubscribe = &subscribe;
        table.wsUnsubscribe = &unsubscribe;
        table.wsPublish = &publish;
        table.wsIsSubscribed = &isSubscribed;
        table.wsSetPublishToSelf = &setPublishToSelf;
        break :table table;
    };

    fn idOf(userdata: ?*anyopaque) u32 {
        return @intCast(@intFromPtr(userdata));
    }

    fn send(userdata: ?*anyopaque, message: zx.websocket.Message) anyerror!void {
        ext.ws.write(idOf(userdata), message.bytes(), message == .binary);
    }

    fn close(userdata: ?*anyopaque, code: u16) void {
        ext.ws.close(idOf(userdata), code, "");
    }

    fn subscribe(userdata: ?*anyopaque, topic: []const u8) void {
        ext.ws.subscribe(idOf(userdata), topic);
    }

    fn unsubscribe(userdata: ?*anyopaque, topic: []const u8) void {
        ext.ws.unsubscribe(idOf(userdata), topic);
    }

    fn publish(userdata: ?*anyopaque, topic: []const u8, message: []const u8) usize {
        return ext.ws.publish(idOf(userdata), topic, message);
    }

    fn isSubscribed(userdata: ?*anyopaque, topic: []const u8) bool {
        return ext.ws.isSubscribed(idOf(userdata), topic);
    }

    fn setPublishToSelf(userdata: ?*anyopaque, value: bool) void {
        ext.ws.setPublishToSelf(idOf(userdata), value);
    }
};

pub fn run(process_init: zx.Init) !void {
    return serve(process_init, zx.allocator);
}

// Plain WASI (`.stdio`) only; the edge host passes the request through `ext.req`.
fn readArgs(allocator: std.mem.Allocator) ![]const [:0]const u8 {
    var count: usize = 0;
    var buf_size: usize = 0;
    if (std.os.wasi.args_sizes_get(&count, &buf_size) != .SUCCESS) return error.ArgsUnavailable;
    const argv = try allocator.alloc([*:0]u8, count);
    defer allocator.free(argv);
    const buf = try allocator.alloc(u8, buf_size);
    if (std.os.wasi.args_get(argv.ptr, buf.ptr) != .SUCCESS) return error.ArgsUnavailable;
    const args = try allocator.alloc([:0]const u8, count);
    for (argv, args) |arg, *out| out.* = std.mem.span(arg);
    return args;
}

const RequestArgs = struct {
    pathname: []const u8 = "/",
    search: []const u8 = "",
    url: []const u8 = "",
    method: Method = .GET,
    headers: std.ArrayList(HeaderEntry) = .empty,

    // Slices of `head`, laid out as `ext.req.head` describes.
    fn parseHead(allocator: std.mem.Allocator, head: []const u8) !RequestArgs {
        var parts = std.mem.splitScalar(u8, head, 0);
        const method = parts.next() orelse return error.MissingMethod;
        var self: RequestArgs = .{
            .method = std.meta.stringToEnum(Method, method) orelse return error.InvalidMethod,
            .pathname = parts.next() orelse return error.MissingPathname,
            .search = parts.next() orelse return error.MissingSearch,
            .url = parts.next() orelse return error.MissingUrl,
        };
        errdefer self.headers.deinit(allocator);
        while (parts.next()) |name| {
            // The final terminator leaves an empty part.
            const value = parts.next() orelse break;
            try self.headers.append(allocator, .{ .name = name, .value = value });
        }
        return self;
    }

    fn parse(allocator: std.mem.Allocator, argv: []const [:0]const u8) !RequestArgs {
        var self: RequestArgs = .{};
        errdefer self.headers.deinit(allocator);

        var args = argv[@min(1, argv.len)..];
        while (nextArg(&args)) |flag| {
            if (std.mem.eql(u8, flag, "--pathname")) {
                self.pathname = nextArg(&args) orelse return error.MissingPathname;
            } else if (std.mem.eql(u8, flag, "--search")) {
                self.search = nextArg(&args) orelse return error.MissingSearch;
            } else if (std.mem.eql(u8, flag, "--url")) {
                self.url = nextArg(&args) orelse return error.MissingUrl;
            } else if (std.mem.eql(u8, flag, "--method")) {
                const name = nextArg(&args) orelse return error.MissingMethod;
                self.method = std.meta.stringToEnum(Method, name) orelse return error.InvalidMethod;
            } else if (std.mem.eql(u8, flag, "--header")) {
                const header = nextArg(&args) orelse return error.MissingHeader;
                const sep = std.mem.findScalar(u8, header, ':') orelse continue;
                try self.headers.append(allocator, .{
                    .name = header[0..sep],
                    .value = std.mem.trimStart(u8, header[sep + 1 ..], " "),
                });
            }
        }
        return self;
    }

    fn nextArg(args: *[]const [:0]const u8) ?[]const u8 {
        if (args.len == 0) return null;
        defer args.* = args.*[1..];
        return args.*[0];
    }

    fn deinit(self: *RequestArgs, allocator: std.mem.Allocator) void {
        self.headers.deinit(allocator);
    }
};

const Ctx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    conn: *Conn,
    http: zx.http.Transport,
    request: zx.server.Request,
    response: zx.server.Response,
    pathname: []const u8,
    matched_route: ?*const core_handler.Route,
    out: *std.Io.Writer,
    cache_status: PageCache.Status,

    fn shouldCapture(self: *const Ctx) bool {
        return feat_cache and self.cache_status == .miss;
    }

    fn storePageCache(self: *const Ctx, body: []const u8) void {
        if (comptime !feat_cache) return;
        _ = PageCache.store(self.request, self.response, .{
            .status = self.conn.status,
            .body = body,
            .content_type = headerGet(self.conn.resp_headers.items, "Content-Type") orelse "text/html",
            .personal = self.conn.personal,
        });
    }
};

fn serve(process_init: zx.Init, allocator: std.mem.Allocator) !void {
    const io = zx.io.of(process_init);
    const head: []u8 = if (Host.stdio) &.{} else try ext.req.head();
    defer imports.free(head);
    var args = if (Host.stdio)
        try RequestArgs.parse(allocator, try readArgs(allocator))
    else
        try RequestArgs.parseHead(allocator, head);
    defer args.deinit(allocator);

    const body = if (Host.stdio) try readStdin(allocator, io) else try ext.req.body();
    defer if (Host.stdio) allocator.free(body) else imports.free(body);

    var conn = Conn.init(allocator);
    defer conn.deinit();
    conn.headers = args.headers.items;
    conn.search = args.search;
    conn.body = body;
    conn.content_type = headerGet(args.headers.items, "content-type") orelse "";
    conn.cookie_header = headerGet(args.headers.items, "cookie") orelse "";
    conn.route_match = Router.matchRoute(args.pathname, .{ .match = .exact });
    conn.http().resHeaderSet("Server", "ziex/wasm");

    var host: Host = .{};
    host.init();
    // A HEAD response has no body.
    var discard: std.Io.Writer.Discarding = .init(&.{});

    const matched = if (conn.route_match) |m| m.route else null;
    var ctx: Ctx = .{
        .allocator = allocator,
        .io = io,
        .conn = &conn,
        .http = conn.http(),
        .request = conn.request(args.method, args.pathname, args.url),
        .response = conn.response(),
        .pathname = args.pathname,
        .matched_route = matched,
        .out = if (args.method == .HEAD) &discard.writer else &host.writer,
        .cache_status = .disabled,
    };

    if (feat_cache) {
        ctx.cache_status = PageCache.tryServe(ctx.request, ctx.response);
        if (ctx.cache_status == .hit) return sendBody(&ctx);
    }

    const handlers = if (matched) |r| r.route else null;
    const socket: zx.websocket.Conn = if (handlers != null and handlers.?.socket != null)
        .{ .transport = ctx.http, .attached = true }
    else
        .{};

    var live: Live = undefined;
    var live_buffer: [1024]u8 = undefined;
    const streams = args.method != .HEAD and core_handler.streamsBody(matched);
    if (streams) {
        live = .init(&conn, .{ .ptr = &ctx, .start = &liveStart, .send = &liveSend, .end = &liveEnd }, &live_buffer);
        conn.live = &live;
    }
    defer conn.live = null;

    const result = Router.handle(.{ .is_dev = is_dev }, .{
        .http = ctx.http,
        .request = ctx.request,
        .response = ctx.response,
        .pathname = args.pathname,
        .method = args.method,
        .allocator = allocator,
        .arena = allocator,
        .io = ctx.io,
        .base_path = base_path,
        .app_ctx = null,
        .socket = socket,
        .started = if (streams) &live.started else null,
    }) catch |err| {
        if (streams and live.started) Host.end();
        return err;
    };
    if (streams and result.outcome != .aborted and try live.finish()) return;

    switch (result.outcome) {
        .response_ready => {
            if (ctx.shouldCapture()) ctx.storePageCache(conn.bodySlice());
            try sendBody(&ctx);
        },
        .component => |c| {
            if (headerGet(conn.resp_headers.items, "Content-Type") == null) {
                conn.setContentTypeStr("text/html");
            }
            if (c.streaming) {
                try conn.resp_headers.append(allocator, .{ .name = "content-encoding", .value = "identify" });
                try streamComponent(&ctx, c.component);
            } else {
                var component = c.component;
                try emitComponent(&ctx, &component);
            }
        },
        .ws_upgraded => if (Host.stdio) {
            // A one-shot process has no connection to keep open.
            conn.status = 501;
            try sendBody(&ctx);
        } else if (!conn.upgraded) {
            try sendBody(&ctx);
        } else if (!ext.ws.accept(conn.upgrade_data orelse "")) {
            runWebSocket(&ctx, handlers.?, socket);
        },
        .aborted => |err| {
            std.log.err("streaming {s}: {t}", .{ args.pathname, err });
            Host.end();
        },
        .not_found => |nf| try sendComponentOrBody(&ctx, nf.component),
    }
}

fn liveStart(ptr: *anyopaque, conn: *Conn) anyerror!void {
    const ctx: *const Ctx = @ptrCast(@alignCast(ptr));
    // So nothing on the way holds it back to compress it.
    try conn.resp_headers.append(ctx.allocator, .{ .name = "content-encoding", .value = "identity" });
    try Host.commit(ctx.allocator, conn, true);
}

fn liveSend(ptr: *anyopaque, bytes: []const u8) anyerror!void {
    const ctx: *const Ctx = @ptrCast(@alignCast(ptr));
    try writeFlushed(ctx.out, bytes);
}

fn liveEnd(_: *anyopaque) anyerror!void {
    Host.end();
}

fn readStdin(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    var buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
    _ = stdin.interface.streamRemaining(&body.writer) catch {};
    return body.toOwnedSlice();
}

fn runWebSocket(ctx: *const Ctx, handlers: core_handler.ServerApp.RouteHandlers, socket: zx.websocket.Conn) void {
    ext.ws.upgrade();
    const upgrade_data = ctx.conn.upgrade_data;
    const allocator = ctx.allocator;

    if (handlers.socket_open) |open_fn| {
        open_fn(socket, upgrade_data, allocator, allocator, ctx.io);
    }

    const recv_buf = allocator.alloc(u8, 64 * 1024) catch return;
    defer allocator.free(recv_buf);

    while (ext.ws.recv(recv_buf)) |n| {
        if (handlers.socket) |socket_fn| {
            socket_fn(socket, .{ .text = recv_buf[0..n] }, upgrade_data, allocator, allocator, ctx.io);
        }
    }

    if (handlers.socket_close) |close_fn| {
        close_fn(socket, upgrade_data, allocator, ctx.io);
    }
}

fn emitComponent(ctx: *const Ctx, component: *zx.Component) !void {
    if (ctx.shouldCapture()) return emitCacheable(ctx, component);
    try Host.commit(ctx.allocator, ctx.conn, false);
    defer Host.end();

    var capture: ?Capture = if (ctx.shouldCapture()) Capture.init(ctx.allocator, ctx.out) else null;
    defer if (capture) |*cap| cap.deinit();
    const out = if (capture) |*cap| &cap.writer else ctx.out;

    ctx.conn.out = out;
    defer ctx.conn.out = null;

    core_handler.renderHtmlDocument(ctx.io, out, component, base_path) catch |err| {
        // Already committed: only the body can change.
        return writeErrorBody(ctx, if (err == error.NotFound) null else err);
    };
    try out.flush();
    if (capture) |*cap| ctx.storePageCache(cap.captured());
}

// A page cache miss renders in full before committing, so the response carries the
// `Cache-Control`/`ETag` headers that storing it sets.
fn emitCacheable(ctx: *const Ctx, component: *zx.Component) !void {
    var body: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer body.deinit();
    ctx.conn.out = &body.writer;
    const rendered = core_handler.renderHtmlDocument(ctx.io, &body.writer, component, base_path);
    ctx.conn.out = null;
    rendered catch |err| {
        const page = if (err == error.NotFound)
            core_handler.prepareNotFound(ctx.http, ctx.pathname, ctx.request, ctx.response, ctx.allocator, ctx.io, null, null)
        else
            core_handler.prepareError(ctx.http, ctx.pathname, ctx.request, ctx.response, ctx.allocator, ctx.io, null, err);
        return sendComponentOrBody(ctx, page);
    };
    ctx.storePageCache(body.written());

    try Host.commit(ctx.allocator, ctx.conn, false);
    defer Host.end();
    ctx.conn.out = ctx.out;
    defer ctx.conn.out = null;
    try ctx.out.writeAll(body.written());
    try ctx.out.flush();
}

fn streamComponent(ctx: *const Ctx, component: zx.Component) !void {
    var shell: std.Io.Writer.Allocating = .init(ctx.allocator);
    const async_components = Router.streamComponent(ctx.io, component, ctx.allocator, &shell.writer, base_path) catch |err| switch (err) {
        error.NotFound => {
            const not_found = core_handler.prepareNotFound(ctx.http, ctx.pathname, ctx.request, ctx.response, ctx.allocator, ctx.io, null, ctx.matched_route);
            return sendComponentOrBody(ctx, not_found);
        },
        // Not committed yet: fall back to a buffered render.
        else => {
            var page = component;
            return emitComponent(ctx, &page);
        },
    };

    try Host.commit(ctx.allocator, ctx.conn, true);
    defer Host.end();

    var capture: ?Capture = if (ctx.shouldCapture()) Capture.init(ctx.allocator, ctx.out) else null;
    defer if (capture) |*cap| cap.deinit();
    const out = if (capture) |*cap| &cap.writer else ctx.out;

    ctx.conn.out = out;
    defer ctx.conn.out = null;

    try writeStreamingBody(ctx.io, ctx.allocator, out, shell.written(), async_components);
    try out.flush();
    if (capture) |*cap| ctx.storePageCache(cap.captured());
}

fn writeStreamingBody(
    io: std.Io,
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    shell: []const u8,
    async_components: []render.AsyncComponent,
) !void {
    try out.writeAll("<!DOCTYPE html>\n");
    try out.writeAll(shell);
    try out.flush();
    if (async_components.len == 0) return;

    try out.writeAll(render.streaming_bootstrap_script);
    try out.flush();
    render.streamAsync(io, allocator, async_components, out, writeFlushed);
}

fn writeFlushed(out: *std.Io.Writer, bytes: []const u8) anyerror!void {
    try out.writeAll(bytes);
    try out.flush();
}

// null err: 404, otherwise its `errorStatus`.
fn writeErrorBody(ctx: *const Ctx, err: ?anyerror) !void {
    const component = if (err) |e|
        core_handler.prepareError(ctx.http, ctx.pathname, ctx.request, ctx.response, ctx.allocator, ctx.io, null, e)
    else
        core_handler.prepareNotFound(ctx.http, ctx.pathname, ctx.request, ctx.response, ctx.allocator, ctx.io, null, null);
    try writeComponentOrBody(ctx, component);
}

fn sendComponentOrBody(ctx: *const Ctx, component: ?zx.Component) !void {
    try Host.commit(ctx.allocator, ctx.conn, false);
    defer Host.end();
    try writeComponentOrBody(ctx, component);
}

fn sendBody(ctx: *const Ctx) !void {
    return sendComponentOrBody(ctx, null);
}

fn writeComponentOrBody(ctx: *const Ctx, component: ?zx.Component) !void {
    if (component) |cmp| {
        var page = cmp;
        core_handler.renderHtmlDocument(ctx.io, ctx.out, &page, base_path) catch {};
    } else {
        try ctx.out.writeAll(ctx.conn.bodySlice());
    }
    try ctx.out.flush();
}

fn headerGet(headers: []const HeaderEntry, name: []const u8) ?[]const u8 {
    for (headers) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
    }
    return null;
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (Host.stdio) return std.log.defaultLog(level, scope, format, args);
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    const msg = zx.allocator.print(prefix ++ format, args) catch return;
    defer zx.allocator.free(msg);
    imports.log(level, msg);
}
