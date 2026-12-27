/// Serves requests for every server backend: tracing, devtool, static files, page cache,
/// routing and rendering. A backend parses requests, calls `serve`, and sends the result.
const Pipeline = @This();

const std = @import("std");
const app_opts = @import("app_opts");

const zx = @import("../../../../root.zig");
const App = @import("../../App.zig");
const constants = @import("../../constants.zig");
const AppConfig = @import("../Config.zig");
const core_handler = @import("../Router/Handler.zig");
const render = @import("../../../server/render.zig");
const server_meta = @import("../../../server/Server.zig");
const AccessLog = @import("AccessLog.zig");
const Devtool = @import("Devtool.zig");

const Router = zx.Router;

pub const Config = AppConfig;
pub const Conn = zx.http.Conn;
pub const Live = @import("../../http/Live.zig");
pub const Component = zx.Component;
pub const HeaderEntry = Conn.HeaderEntry;
pub const PageCache = @import("../../../server/PageCache.zig");
pub const Pinger = @import("Pinger.zig");
pub const PubSub = @import("PubSub.zig");
pub const Static = @import("Static.zig");
pub const Socket = zx.websocket.Conn;
pub const RouteHandlers = server_meta.App.RouteHandlers;
pub const Meta = server_meta.App;

const is_dev = App.mode == .dev;
const is_static = App.mode == .static;
const feat_cache = app_opts.feat_cache_server;

// Route metadata, for the devtool.
var app_meta: Meta = server_meta.app;

/// What a backend shares with every request it serves.
pub const Ctx = struct {
    // Lives until the response is sent.
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    config: Config,
    app_ctx: ?*anyopaque = null,
    // From `pageCache`.
    page_cache: ?*PageCache = null,
};

pub const Incoming = struct {
    method: std.http.Method,
    // As sent, for a method `std.http.Method` can't name.
    method_name: ?[]const u8 = null,
    url: []const u8,
    headers: []const HeaderEntry,
    body: []const u8 = "",
    // The `Server` response header.
    server: []const u8,
};

pub const Result = struct {
    /// When false, the HTTP connection must not accept further requests (WebSocket upgrade).
    keep_http: bool = true,
};

/// How a backend sends a response. Status and headers are on the `Conn`. A backend that
/// sends after `serve` returns must keep the arena until then.
pub const Transport = struct {
    ptr: *anyopaque,

    write: *const fn (ptr: *anyopaque, conn: *Conn, body: []const u8) anyerror!void,
    // Send status and headers alone, for HEAD and 304. `length` is the Content-Length, null
    // when a GET would be chunked. No other function here is called for a HEAD request.
    head: *const fn (ptr: *anyopaque, conn: *Conn, length: ?u64) anyerror!void,
    /// Stream DOCTYPE + shell + optional async bootstrap/scripts.
    ssr: *const fn (
        ptr: *anyopaque,
        conn: *Conn,
        shell: []const u8,
        async_components: []render.AsyncComponent,
    ) anyerror!void,
    /// Send a static file: `length` bytes. Its body is never `.none`.
    file: *const fn (ptr: *anyopaque, conn: *Conn, file: Static.Response) anyerror!void,
    /// Render straight to the connection. Used on bare metal only, where a page may not
    /// fit in memory; null elsewhere.
    html: ?*const fn (ptr: *anyopaque, conn: *Conn, component: *Component) anyerror!void = null,
    /// Send the body of a streamed route as it is written. Null: whole, once the handler returns.
    live: ?*const fn (ptr: *anyopaque) Live.Backend = null,
    /// Run WebSocket handshake + open/message/close. Null → 501 on upgrade.
    upgrade: ?*const fn (
        ptr: *anyopaque,
        handlers: RouteHandlers,
        upgrade_data: ?[]const u8,
    ) anyerror!void = null,
};

/// The cache for pages with `caching`, or null when the app doesn't enable the feature.
/// The backend owns it, and passes it in each `Ctx`.
pub fn pageCache(io: std.Io, allocator: std.mem.Allocator, config: Config) !?PageCache {
    if (comptime !feat_cache) return null;
    return try PageCache.initMem(io, allocator, config.cache);
}

/// Handle one request and send its response through `transport`.
pub fn serve(ctx: Ctx, in: Incoming, transport: Transport) !Result {
    const target = web.target(in.url);
    const hints = web.headers(in.headers);
    var conn = Conn.init(ctx.arena);
    conn.headers = in.headers;
    conn.search = target.search;
    conn.body = in.body;
    conn.content_type = hints.content_type;
    conn.cookie_header = hints.cookie;
    conn.method_name = in.method_name;
    conn.route_match = Router.matchRoute(target.path, .{ .match = .exact });
    const http = conn.http();
    http.resHeaderSet("Server", in.server);

    const is_devtool_req = is_dev and http.reqHeaderGet(Devtool.header_mode) != null;
    const tracer = if (is_devtool_req) zx.Telemetry.Trace.none else zx.telemetry.trace(ctx.io);
    var span = tracer.start("http.server", .server);
    span.set("http.request.method", in.method_name orelse @tagName(in.method));
    span.set("url.path", target.path);
    if (comptime is_dev) if (Devtool.serverTiming(ctx.arena, &span)) |v| http.resHeaderSet("Server-Timing", v);

    var request = conn.request(in.method, target.path, in.url);
    request.trace = span.trace();
    var exchange: Exchange = .{
        .ctx = ctx,
        .conn = &conn,
        .http = http,
        .request = request,
        .response = conn.response(),
        .path = target.path,
        .route = if (conn.route_match) |m| m.route else null,
        .transport = transport,
    };
    defer {
        span.set("http.response.status_code", conn.status);
        span.set("zx.cache.status", exchange.cache_status);
        span.set("zx.proxy", exchange.proxy);
        span.end();
    }
    return exchange.run(is_devtool_req);
}

const Exchange = struct {
    ctx: Ctx,
    conn: *Conn,
    http: zx.http.Transport,
    request: zx.http.Request,
    response: zx.http.Response,
    path: []const u8,
    route: ?*const Meta.Route,
    transport: Transport,
    cache_status: PageCache.Status = .disabled,
    proxy: AccessLog.Proxy = .none,

    fn run(x: *Exchange, is_devtool_req: bool) !Result {
        if (comptime is_dev) if (try x.devtool()) return .{};
        if (comptime is_static) if (try x.staticProbes()) return .{};

        // Files come first where no route matches, and under /assets/ even before a
        // catch-all route. Proxies don't run for them.
        const files_first = x.route == null or std.mem.startsWith(u8, x.path, "/assets/");
        if (files_first) if (try x.staticFile()) return .{};

        if (comptime feat_cache) if (!is_devtool_req) if (x.ctx.page_cache) |cache| {
            x.cache_status = cache.tryServe(x.request, x.response);
            if (comptime is_dev) switch (x.cache_status) {
                .hit => Devtool.Services.pageAccess(.hit, x.request.pathname),
                .miss => Devtool.Services.pageAccess(.miss, x.request.pathname),
                .skip, .disabled => {},
            };
            if (x.cache_status == .hit) {
                try x.flush();
                return .{};
            }
        };

        const handlers = if (x.route) |r| r.route else null;
        var live: Live = undefined;
        const streams = !is_static and x.request.method != .HEAD and x.transport.live != null and core_handler.streamsBody(x.route);
        if (streams) {
            live = .init(x.conn, x.transport.live.?(x.transport.ptr), try x.ctx.arena.alloc(u8, 1024));
            x.conn.live = &live;
        }
        defer x.conn.live = null;
        const result = Router.handle(.{ .is_dev = is_dev }, .{
            .http = x.http,
            .request = x.request,
            .response = x.response,
            .pathname = x.path,
            .method = x.request.method,
            .allocator = x.ctx.allocator,
            .arena = x.ctx.arena,
            .io = x.ctx.io,
            .base_path = App.base_path,
            .app_ctx = x.ctx.app_ctx,
            .socket = if (handlers != null and handlers.?.socket != null) .{ .transport = x.http, .attached = true } else .{},
            .started = if (streams) &live.started else null,
        }) catch |err| {
            if (streams and live.started) return err;
            try x.fail(err);
            return .{};
        };
        x.proxy = proxyOf(result.proxy);
        if (result.outcome == .aborted) {
            // The connection closes without the last chunk, so the client knows it's cut short.
            std.log.err("streaming {s}: {t}", .{ x.path, result.outcome.aborted });
            return .{ .keep_http = false };
        }
        if (streams and try live.finish()) return .{};

        switch (result.outcome) {
            .response_ready => {
                x.store(x.conn.bodySlice());
                try x.flush();
            },
            .component => |c| {
                if (comptime is_dev) {
                    if (Devtool.isComponentsMode(x.http.reqHeaderGet(Devtool.header_mode))) {
                        try x.devtoolComponents(c.component);
                        return .{};
                    }
                    if (Devtool.isOutlineMode(x.http.reqHeaderGet(Devtool.header_mode))) {
                        try x.devtoolOutline(c.component);
                        return .{};
                    }
                }
                if (x.http.resHeaderGet("Content-Type") == null) x.conn.setContentTypeStr("text/html");
                if (c.streaming) try x.stream(c.component) else try x.page(c.component);
            },
            .ws_upgraded => return x.upgrade(handlers),
            .aborted => unreachable,
            .not_found => |nf| {
                if (!files_first) if (try x.staticFile()) return .{};
                try x.fallback(nf.component);
            },
        }
        return .{};
    }

    fn write(x: *Exchange, body: []const u8) !void {
        if (x.request.method == .HEAD) return x.head(body.len);
        try x.transport.write(x.transport.ptr, x.conn, body);
    }

    // A Content-Length the route set itself wins: its HEAD handler has no body to measure.
    fn head(x: *Exchange, length: ?u64) !void {
        var len = length;
        const headers = &x.conn.resp_headers;
        var i: usize = 0;
        while (i < headers.items.len) {
            if (!std.ascii.eqlIgnoreCase(headers.items[i].name, "Content-Length")) {
                i += 1;
                continue;
            }
            len = std.fmt.parseInt(u64, headers.orderedRemove(i).value, 10) catch len;
        }
        try x.transport.head(x.transport.ptr, x.conn, len);
    }

    fn flush(x: *Exchange) !void {
        try x.write(x.conn.bodySlice());
    }

    fn html(x: *Exchange, component: Component) ![]const u8 {
        var out: std.Io.Writer.Allocating = try .initCapacity(x.ctx.arena, 16 * 1024);
        var c = component;
        try renderHtml(x.ctx.io, &out.writer, &c, App.base_path);
        return out.written();
    }

    // True when the backend rendered `component` to the connection itself.
    fn direct(x: *Exchange, component: Component) !bool {
        if (comptime !zx.platform.isBareMetal()) return false;
        const send = x.transport.html orelse return false;
        if (x.request.method == .HEAD) {
            try x.head(null);
            return true;
        }
        var c = component;
        try send(x.transport.ptr, x.conn, &c);
        return true;
    }

    fn page(x: *Exchange, component: Component) !void {
        if (try x.direct(component)) return;
        const body = x.html(component) catch |err| return x.fail(err);
        x.store(body);
        try x.write(body);
    }

    // Not cached: the page is never whole in memory.
    fn stream(x: *Exchange, component: Component) !void {
        var shell: std.Io.Writer.Allocating = .init(x.ctx.arena);
        const async_components = Router.streamComponent(x.ctx.io, component, x.ctx.arena, &shell.writer, App.base_path) catch |err| return x.fail(err);
        if (x.request.method == .HEAD) return x.head(null);
        try x.transport.ssr(x.transport.ptr, x.conn, shell.written(), async_components);
    }

    // `error.NotFound` answers with the not-found page, anything else with the error page.
    fn fail(x: *Exchange, err: anyerror) !void {
        const c = x.ctx;
        try x.fallback(if (err == error.NotFound)
            core_handler.prepareNotFound(x.http, x.path, x.request, x.response, c.arena, c.io, c.app_ctx, x.route)
        else
            core_handler.prepareError(x.http, x.path, x.request, x.response, c.arena, c.io, c.app_ctx, err));
    }

    // A not-found or error page; without one, the plain text body already set.
    fn fallback(x: *Exchange, component: ?Component) !void {
        const c = component orelse return x.flush();
        if (try x.direct(c)) return;
        const body = x.html(c) catch |err| {
            std.log.err("rendering the {d} page of {s}: {t}", .{ x.conn.status, x.path, err });
            return x.write(try x.ctx.arena.print("{f}", .{x.response}));
        };
        try x.write(body);
    }

    fn store(x: *Exchange, body: []const u8) void {
        if (comptime !feat_cache) return;
        if (x.cache_status != .miss) return;
        x.ctx.page_cache.?.store(x.request, x.response, .{
            .status = x.conn.status,
            .body = body,
            .content_type = x.http.resHeaderGet("Content-Type"),
        });
    }

    fn staticFile(x: *Exchange) !bool {
        const dir = x.ctx.config.static_dir orelse defaults.static_dir;
        const found = Static.serve(x.ctx.io, x.ctx.arena, dir, .{
            .method = x.request.method,
            .path = x.path,
            .accept_encoding = x.http.reqHeaderGet("Accept-Encoding"),
            .if_none_match = x.http.reqHeaderGet("If-None-Match"),
            .if_modified_since = x.http.reqHeaderGet("If-Modified-Since"),
            .range = x.http.reqHeaderGet("Range"),
            .if_range = x.http.reqHeaderGet("If-Range"),
        }) catch |err| {
            try x.fail(err);
            return true;
        };
        const file = found orelse return false;
        defer file.deinit(x.ctx.io);
        x.conn.status = @backingInt(file.status);
        for (file.headers) |h| x.http.resHeaderSet(h.name, h.value);
        if (file.body == .none) try x.head(file.length) else try x.transport.file(x.transport.ptr, x.conn, file);
        return true;
    }

    fn upgrade(x: *Exchange, handlers: ?RouteHandlers) !Result {
        if (!x.conn.upgraded) {
            try x.flush();
            return .{};
        }
        const run_socket = x.transport.upgrade orelse {
            x.conn.status = 501;
            try x.write("WebSocket not supported");
            return .{};
        };
        try run_socket(x.transport.ptr, handlers.?, x.conn.upgrade_data);
        return .{ .keep_http = false };
    }

    fn devtool(x: *Exchange) !bool {
        const http = x.http;
        const arena = x.ctx.arena;
        const action = Devtool.early(http.reqHeaderGet(Devtool.header_mode), x.request.method == .OPTIONS);
        if (action == .none) return false;
        Devtool.applyCors(http);

        switch (action) {
            .none => unreachable,
            .empty => try x.flush(),
            .meta, .routes, .info => {
                var out: std.Io.Writer.Allocating = .init(arena);
                switch (action) {
                    .meta => try Devtool.writeMeta(arena, &app_meta, x.ctx.config.server, &out.writer),
                    .routes => try Devtool.writeRoutes(arena, &app_meta, x.ctx.config.server, &out.writer),
                    else => try Devtool.writeInfo(arena, &app_meta, x.ctx.config.server, &out.writer),
                }
                x.conn.setContentTypeStr("application/json");
                try x.write(out.written());
            },
            .telemetry => {
                const result = try Devtool.telemetry(arena, x.ctx.io, http.reqHeaderGet(Devtool.header_trace), Devtool.since(http.reqHeaderGet(Devtool.header_since)));
                http.resHeaderSet(Devtool.header_offset, try arena.print("{d}", .{result.offset}));
                x.conn.setContentTypeStr("application/json");
                try x.write(result.body);
            },
            .storage, .services => {
                if (x.request.method != .POST or !zx.util.devtool.origin.trusted(http.reqHeaderGet("origin"))) {
                    x.conn.status = 403;
                    try x.write("{\"err\":\"Forbidden\"}");
                    return true;
                }
                const text = http.reqText() orelse "";
                const body = if (action == .storage)
                    try Devtool.Storage.handle(arena, x.ctx.io, text)
                else
                    try Devtool.Services.handle(arena, x.ctx.io, text, x.ctx.page_cache);
                x.conn.setContentTypeStr("application/json");
                try x.write(body);
            },
            .continue_render => return false,
        }
        return true;
    }

    fn devtoolComponents(x: *Exchange, component: Component) !void {
        Devtool.applyCors(x.http);
        var out: std.Io.Writer.Allocating = .init(x.ctx.arena);
        try Devtool.writeComponents(component, Devtool.componentOptions(x.http, x.ctx.io), &out.writer);
        x.conn.setContentTypeStr("application/json");
        try x.write(out.written());
    }

    fn devtoolOutline(x: *Exchange, component: Component) !void {
        var out: std.Io.Writer.Allocating = .init(x.ctx.arena);
        try zx.util.devtool.outline(component, &out.writer, Devtool.componentOptions(x.http, x.ctx.io));
        x.conn.setContentTypeStr("text/plain; charset=utf-8");
        try x.write(out.written());
    }

    // What `zx build --static` asks for besides pages.
    fn staticProbes(x: *Exchange) !bool {
        const http = x.http;
        const c = x.ctx;
        if (http.reqHeaderHas("x-zx-static-notfound")) {
            try x.fallback(core_handler.prepareNotFound(http, x.path, x.request, x.response, c.arena, c.io, c.app_ctx, x.route));
            return true;
        }

        const route = x.route orelse return false;
        var out: std.Io.Writer.Allocating = .init(c.arena);
        if (http.reqHeaderHas("x-zx-static-data")) {
            if (try route.resolveStaticParams(c.arena, c.io)) |params| {
                try std.zon.stringify.serialize(params, .{ .whitespace = true }, &out.writer);
            }
        } else if (route.skipsStatic(http.reqHeaderHas("x-zx-prerendered-only"))) {
            http.resHeaderSet("x-zx-dynamic", "true");
            try std.zon.stringify.serialize(.{ .dynamic = true }, .{ .whitespace = true }, &out.writer);
        } else return false;
        try x.write(out.written());
        return true;
    }
};

pub const renderHtml = core_handler.renderHtmlDocument;

// --- Shared helpers --- //

pub const defaults = struct {
    pub const port = constants.default_port;
    pub const address = constants.default_address;
    pub const static_dir = constants.default_static_dir;
};

pub const colors = struct {
    pub const bold = "\x1b[1m";
    pub const dim = "\x1b[2m";
    pub const red = "\x1b[31m";
    pub const reset = "\x1b[0m";
};

/// Listen / bind / console helpers.
pub const net = struct {
    /// Where to listen: the app's config, else what it was built with, else the defaults.
    pub fn listen(config: Config.Server) struct { host: []const u8, port: u16 } {
        return .{
            .host = config.address orelse app_opts.server_address orelse defaults.address,
            .port = config.port orelse app_opts.server_port orelse defaults.port,
        };
    }

    pub const Port = enum {
        inner,
        outer,

        fn key(self: Port) []const u8 {
            return switch (self) {
                .inner => "ZIEX_INNER_PORT",
                .outer => "ZIEX_OUTER_PORT",
            };
        }
    };

    pub fn address(host: []const u8, port_num: u16) std.Io.net.IpAddress {
        const ip = if (std.mem.eql(u8, host, "localhost")) "127.0.0.1" else host;
        return std.Io.net.IpAddress.parse(ip, port_num) catch .{ .ip4 = .unspecified(port_num) };
    }

    pub fn port(alloc: std.mem.Allocator, inita: anytype, which: Port) ?u16 {
        // Bare metal has no environment.
        if (comptime zx.platform.os == .freestanding) return null;
        const minimal: std.process.Init.Minimal = switch (@TypeOf(inita)) {
            std.process.Init.Minimal => inita,
            std.process.Init => inita.minimal,
            else => return null,
        };
        const value = minimal.environ.getAlloc(alloc, which.key()) catch return null;
        defer alloc.free(value);
        return std.fmt.parseInt(u16, value, 10) catch null;
    }

    pub fn busy(port_num: u16) void {
        std.debug.print("{s}Port {d} is already in use{s}\n", .{ colors.red, port_num, colors.reset });
        std.debug.print("\nTo kill the port, run:\n  {s}kill -9 $(lsof -t -i:{d}){s}\n\n", .{ colors.dim, port_num, colors.reset });
    }

    pub fn banner(port_num: u16, comptime suffix: []const u8) void {
        if (comptime suffix.len == 0) {
            std.debug.print("{s}Ziex{s} {s}- v{s}{s} | http://localhost:{d}\n", .{
                colors.bold,
                colors.reset,
                colors.dim,
                zx.info.version,
                colors.reset,
                port_num,
            });
        } else {
            std.debug.print("{s}Ziex{s} {s}- v{s}{s} | http://localhost:{d} ({s})\n", .{
                colors.bold,
                colors.reset,
                colors.dim,
                zx.info.version,
                colors.reset,
                port_num,
                suffix,
            });
        }
    }
};

/// Request / response / content helpers.
pub const web = struct {
    pub fn status(code: u16) std.http.Status {
        return @fromBackingInt(@intCast(code));
    }

    pub fn target(url: []const u8) struct { path: []const u8, search: []const u8 } {
        if (std.mem.findScalar(u8, url, '?')) |p| {
            return .{ .path = url[0..p], .search = url[p..] };
        }
        return .{ .path = url, .search = "" };
    }

    pub fn headers(entries: []const HeaderEntry) struct { content_type: []const u8, cookie: []const u8 } {
        var content_type: []const u8 = "";
        var cookie: []const u8 = "";
        for (entries) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, "content-type")) content_type = e.value;
            if (std.ascii.eqlIgnoreCase(e.name, "cookie")) cookie = e.value;
        }
        return .{ .content_type = content_type, .cookie = cookie };
    }
};

fn proxyOf(proxy: Router.ProxyResult) AccessLog.Proxy {
    return if (proxy.aborted) .aborted else if (proxy.ran) .ran else .none;
}

/// Streaming bootstrap script for SSR shells.
pub const ssr_bootstrap = render.streaming_bootstrap_script;
pub const AsyncComponent = render.AsyncComponent;
pub const streamAsync = render.streamAsync;
