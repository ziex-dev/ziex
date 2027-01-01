const std = @import("std");

const zx = @import("../../../root.zig");
const core_handler = @import("Router/Handler.zig");
const render = @import("../../server/render.zig");
const Transport = @import("../http/Transport.zig");
const server = @import("../../server/Server.zig");
const navigation = @import("Router/navigation.zig");
const PageCache = @import("../../server/PageCache.zig");
const Static = @import("Server/Static.zig");
const routing = @import("Router/routing.zig");

pub const cast = routing.cast;

const Component = zx.Component;
const ServerApp = zx.server.App;
const Route = ServerApp.Route;

const app = .{
    .meta = server.app,
};

pub const FindRouteOptions = struct {
    match: enum { closest, exact } = .exact,
    has_notfound: bool = false,
    has_error: bool = false,
};

pub const Param = struct {
    name: []const u8,
    value: []const u8,
};

/// Holds the result of a pattern-matched route lookup, including any extracted URL params.
pub const RouteMatch = struct {
    route: *const Route,
    params: [8]Param = undefined,
    param_count: usize = 0,

    pub fn getParam(self: *const RouteMatch, name: []const u8) ?[]const u8 {
        for (self.params[0..self.param_count]) |p| {
            if (std.mem.eql(u8, p.name, name)) return p.value;
        }
        return null;
    }
};

pub const ProxyResult = struct {
    // At least one proxy ran.
    ran: bool = false,
    aborted: bool = false,
    state_ptr: ?*const anyopaque = null,
    // First error a proxy returned.
    err: ?anyerror = null,
};

/// Runs `proxies` as an onion around `terminal` (see `zx.Proxy`).
/// `terminal` runs once, unless a proxy aborts or fails first.
pub fn runProxies(
    proxies: []const ServerApp.ProxyHandler,
    terminal: zx.Proxy.Chain.Terminal,
    req: zx.server.Request,
    res: zx.server.Response,
    arena: std.mem.Allocator,
    io: std.Io,
) ProxyResult {
    var ctx = zx.Proxy.init(req, res, arena, arena, io);
    var chain: zx.Proxy.Chain = .{ .handlers = proxies, .terminal = terminal };
    ctx.chain.runner = &chain;
    chain.run(&ctx);
    return .{
        .ran = proxies.len > 0,
        .aborted = ctx.isAborted(),
        .state_ptr = ctx.chain.state,
        .err = chain.err,
    };
}

/// Proxies for a request to `route`: the page chain when the page serves it,
/// else the API chain.
pub fn routeProxies(route: *const Route, request: zx.server.Request) []const ServerApp.ProxyHandler {
    if (route.page != null and (route.route == null or core_handler.pageAnswers(route, request))) return route.page_proxies;
    if (route.route != null) return route.route_proxies;
    return route.proxies;
}

/// Cascading proxies for a path no route matches: those of its closest ancestor route.
pub fn notFoundProxies(path: []const u8) []const ServerApp.ProxyHandler {
    const route = findRoute(path, .{ .match = .closest }) orelse return &.{};
    return route.proxies;
}

/// Registry for server actions and events (for streaming and event dispatch)
pub const ActionRegistry = struct {
    // ...implementation placeholder...
    // Add lookup, registration, and event dispatch logic as needed
};

/// Streaming support for server actions and async components
pub fn renderStreaming() void {
    // ...implementation placeholder...
    // Add streaming logic for async components
}

/// Flexible handler resolution (custom HTTP methods, event handlers)
pub fn resolveCustomHandler(
    handlers: ServerApp.RouteHandlers,
    method: zx.server.Request.Method,
    method_string: ?[]const u8,
) ?ServerApp.RouteHandler {
    return switch (method) {
        .GET => handlers.get orelse handlers.handler,
        .POST => handlers.post orelse handlers.handler,
        .PUT => handlers.put orelse handlers.handler,
        .DELETE => handlers.delete orelse handlers.handler,
        .PATCH => handlers.patch orelse handlers.handler,
        // Without its own handler, HEAD runs GET's; the backend sends no body.
        .HEAD => handlers.head orelse handlers.handler orelse handlers.get,
        .OPTIONS => handlers.options orelse handlers.handler,
        else => blk: {
            if (handlers.custom_methods) |custom_methods| {
                if (method_string) |ms| {
                    for (custom_methods) |custom| {
                        if (std.mem.eql(u8, custom.method, ms)) {
                            break :blk custom.handler;
                        }
                    }
                }
            }
            break :blk handlers.handler;
        },
    };
}

/// Match a route by path with support for :param and * glob patterns.
/// Returns the matched route and any extracted URL parameters.
pub fn matchRoute(path: []const u8, options: FindRouteOptions) ?RouteMatch {
    switch (options.match) {
        .exact => return findBestRouteMatch(path, options),
        .closest => {
            var current = path;
            while (true) {
                if (findBestRouteMatch(current, options)) |m| return m;
                if (std.mem.findScalarLast(u8, current[0 .. @max(current.len, 1) - 1], '/')) |last_slash| {
                    current = if (last_slash == 0) "/" else current[0..last_slash];
                } else {
                    if (!std.mem.eql(u8, current, "/")) {
                        current = "/";
                    } else {
                        break;
                    }
                }
            }
            return null;
        },
    }
}

fn findBestRouteMatch(path: []const u8, options: FindRouteOptions) ?RouteMatch {
    var best: ?RouteMatch = null;
    var best_score: usize = 0;

    for (app.meta.routes) |*route| {
        if (route.folder and options.match == .exact) continue;
        var m = RouteMatch{ .route = route };
        if (!tryExtractParams(route.path, path, &m)) continue;
        if (options.has_notfound and route.notfound == null) continue;
        if (options.has_error and route.@"error" == null) continue;

        const score = patternMatchScore(route.path);
        if (best == null or score > best_score) {
            best = m;
            best_score = score;
        }
    }

    return best;
}

/// Find a route by path. Supports exact match or closest ancestor match.
/// Supports :param and * glob patterns in route paths.
pub fn findRoute(path: []const u8, options: FindRouteOptions) ?*const Route {
    return if (matchRoute(path, options)) |m| m.route else null;
}

/// Score a route pattern for match priority: literal path parts win over :param/* branches.
pub fn patternMatchScore(pattern: []const u8) usize {
    var score: usize = 0;
    var pat = pattern;

    if (pat.len > 0 and pat[0] == '/') pat = pat[1..];
    if (pat.len > 0 and pat[pat.len - 1] == '/') pat = pat[0 .. pat.len - 1];
    if (pat.len == 0) return 1000;

    var pat_pos: usize = 0;
    while (pat_pos < pat.len) {
        const pat_end = std.mem.findScalarPos(u8, pat, pat_pos, '/') orelse pat.len;
        const pseg = pat[pat_pos..pat_end];

        if (pseg.len == 1 and pseg[0] == '*') {
            score += 1;
        } else if (pseg.len > 0 and pseg[0] == ':') {
            score += 1;
        } else {
            score += 1000;
        }

        pat_pos = pat_end + 1;
    }

    return score;
}

/// Match a URL segment-by-segment against a route pattern.
/// Supports :name (named param) and * (glob) segments.
/// Populates match.params and match.param_count on success.
pub fn tryExtractParams(pattern: []const u8, path: []const u8, match: *RouteMatch) bool {
    match.param_count = 0;

    // Paths ending in '*' are catch-alls, e.g. "/*" or "/:*".
    const glob_all = pattern.len > 0 and pattern[pattern.len - 1] == '*';

    var pat = pattern;
    var url = path;

    if (pat.len > 0 and pat[0] == '/') pat = pat[1..];
    if (pat.len > 0 and pat[pat.len - 1] == '/') pat = pat[0 .. pat.len - 1];
    if (url.len > 0 and url[0] == '/') url = url[1..];
    if (url.len > 0 and url[url.len - 1] == '/') url = url[0 .. url.len - 1];

    // Both empty → root path match
    if (pat.len == 0 and url.len == 0) return true;
    if (pat.len == 0) return false;

    var pat_pos: usize = 0;
    var url_pos: usize = 0;

    while (pat_pos < pat.len) {
        const pat_end = std.mem.findScalarPos(u8, pat, pat_pos, '/') orelse pat.len;
        const pseg = pat[pat_pos..pat_end];
        const is_last = (pat_end == pat.len);

        if (pseg.len == 1 and pseg[0] == '*') {
            // Trailing glob: matches everything remaining (including empty)
            if (is_last) return true;
            // Intermediate glob: matches exactly one URL segment
            if (url_pos >= url.len) return false;
            const url_end = std.mem.findScalarPos(u8, url, url_pos, '/') orelse url.len;
            url_pos = url_end + 1;
            pat_pos = pat_end + 1;
            continue;
        }

        if (url_pos >= url.len) return false;
        const url_end = std.mem.findScalarPos(u8, url, url_pos, '/') orelse url.len;
        const useg = url[url_pos..url_end];

        if (pseg.len > 0 and pseg[0] == ':') {
            // Named param: capture the URL segment value
            if (match.param_count < match.params.len) {
                match.params[match.param_count] = .{ .name = pseg[1..], .value = useg };
                match.param_count += 1;
            }
        } else if (!std.mem.eql(u8, pseg, useg)) {
            return false;
        }

        url_pos = url_end + 1;
        pat_pos = pat_end + 1;
    }

    // All pattern segments consumed; URL must also be fully consumed unless catch-all.
    if (url_pos >= url.len + 1) return true;
    return glob_all;
}

/// Resolve the API route handler for a given HTTP method.
pub fn resolveRouteHandler(handlers: ServerApp.RouteHandlers, method: zx.server.Request.Method) ?ServerApp.RouteHandler {
    return switch (method) {
        .GET => handlers.get orelse handlers.handler,
        .POST => handlers.post orelse handlers.handler,
        .PUT => handlers.put orelse handlers.handler,
        .DELETE => handlers.delete orelse handlers.handler,
        .PATCH => handlers.patch orelse handlers.handler,
        // Without its own handler, HEAD runs GET's; the backend sends no body.
        .HEAD => handlers.head orelse handlers.handler orelse handlers.get,
        .OPTIONS => handlers.options orelse handlers.handler,
        else => handlers.handler,
    };
}

/// A layout in a page's chain, keyed by the concrete path it wraps.
pub const Layer = struct {
    key: []const u8,
    layout: ServerApp.LayoutHandler,
};

pub const Layers = struct {
    items: [16]Layer = undefined,
    len: usize = 0,

    fn add(self: *Layers, key: []const u8, layout: ?ServerApp.LayoutHandler) void {
        const l = layout orelse return;
        if (self.len == self.items.len) return;
        self.items[self.len] = .{ .key = key, .layout = l };
        self.len += 1;
    }

    pub fn slice(self: *const Layers) []const Layer {
        return self.items[0..self.len];
    }
};

fn trimPath(path: []const u8) []const u8 {
    if (path.len > 1 and path[path.len - 1] == '/') return path[0 .. path.len - 1];
    return if (path.len == 0) "/" else path;
}

fn exactLayout(path: []const u8) ?ServerApp.LayoutHandler {
    for (app.meta.routes) |*r| if (std.mem.eql(u8, r.path, path)) return r.layout;
    return null;
}

/// Layouts wrapping `route` at `pathname`, root first: the root layout, the layout of
/// each parent path, then the route's own.
pub fn routeLayouts(route: *const Route, pathname: []const u8) Layers {
    var out: Layers = .{};
    const path = trimPath(pathname);
    if (!std.mem.eql(u8, path, "/")) out.add("/", exactLayout("/"));
    var i: usize = 1;
    while (std.mem.findScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
        const parent = path[0..slash];
        if (!std.mem.eql(u8, parent, route.path)) out.add(parent, exactLayout(parent));
    }
    out.add(path, route.layout);
    return out;
}

fn patternLayout(path: []const u8) ?ServerApp.LayoutHandler {
    const match = findBestRouteMatch(path, .{ .match = .closest }) orelse return null;
    return match.route.layout;
}

/// Layouts wrapping a notfound/error page at `path`, root first.
pub fn pathLayouts(path_in: []const u8) Layers {
    var out: Layers = .{};
    const path = trimPath(path_in);
    out.add("/", patternLayout("/"));
    var i: usize = 1;
    while (std.mem.findScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
        const parent = path[0..slash];
        out.add(parent, patternLayout(parent));
    }
    if (path.len > 1) out.add(path, patternLayout(path));
    return out;
}

/// The children each layout received, deepest first; filled when outlets are marked.
pub const Outlets = struct {
    items: [16]struct { key: []const u8, children: Component } = undefined,
    len: usize = 0,
};

/// Wraps `page` in `layers`, deepest first. With `outlets`, each layout's children are
/// marked as a replaceable range and recorded.
pub fn wrapLayouts(
    layers: []const Layer,
    layoutctx: zx.Layout,
    page: Component,
    app_ptr: ?*const anyopaque,
    state_ptr: ?*const anyopaque,
    outlets: ?*Outlets,
) !Component {
    var component = page;
    var j = layers.len;
    while (j > 0) {
        j -= 1;
        if (outlets) |o| {
            o.items[o.len] = .{ .key = layers[j].key, .children = component };
            o.len += 1;
            component = navigation.segment.outlet(layoutctx.arena, layers[j].key, component);
        }
        component = try layers[j].layout(layoutctx, component, app_ptr, state_ptr);
    }
    return component;
}

/// Apply layout hierarchy for a matched route.
/// Order: route's own layout wraps the page first, then parent layouts wrap outside (leaf to root).
pub fn applyLayouts(
    route: *const Route,
    pathname: []const u8,
    layoutctx: zx.Layout,
    page_component: Component,
    app_ptr: ?*const anyopaque,
    state_ptr: ?*const anyopaque,
    used_layout: ?*bool,
    outlets: ?*Outlets,
) !Component {
    const layers = routeLayouts(route, pathname);
    if (used_layout) |flag| flag.* = layers.len > 0;
    return wrapLayouts(layers.slice(), layoutctx, page_component, app_ptr, state_ptr, outlets);
}

/// Apply layouts for an arbitrary path (used for notfound/error pages).
/// Collects all layouts from root to deepest matching ancestor.
pub fn applyLayoutsForPath(
    path: []const u8,
    layoutctx: zx.Layout,
    page_component: Component,
    app_ptr: ?*const anyopaque,
    state_ptr: ?*const anyopaque,
) !Component {
    var outlets: Outlets = .{};
    const layers = pathLayouts(path);
    return wrapLayouts(layers.slice(), layoutctx, page_component, app_ptr, state_ptr, &outlets);
}

/// Find the closest error handler and render it wrapped in layouts.
/// Returns the rendered error component, or null if no error handler found.
pub fn renderErrorComponent(
    arena: std.mem.Allocator,
    req: zx.server.Request,
    res: zx.server.Response,
    io: std.Io,
    app_ctx: ?*anyopaque,
    path: []const u8,
    err: anyerror,
) ?Component {
    const route = findRoute(path, .{ .match = .closest, .has_error = true }) orelse return null;
    const err_fn = route.@"error" orelse return null;

    const pagectx = zx.Page.init(req, res, arena, io);
    const layoutctx = routing.cast(zx.Layout, pagectx);

    return applyLayoutsForPath(path, layoutctx, err_fn(pagectx, err), app_ctx, null) catch |e| {
        std.log.err("layout failed for {s}: {t}", .{ path, e });
        return null;
    };
}

/// Find the closest notfound handler and render it wrapped in layouts.
/// Returns the rendered notfound component, or null if no handler found.
pub fn renderNotFoundComponent(
    arena: std.mem.Allocator,
    req: zx.server.Request,
    res: zx.server.Response,
    io: std.Io,
    app_ctx: ?*anyopaque,
    path: []const u8,
    matched_route: ?*const Route,
) ?Component {
    // First try the matched route's own notfound handler
    var notfound_fn: ?*const fn (zx.Page) Component = null;
    if (matched_route) |r| notfound_fn = r.notfound;

    // Walk up the hierarchy
    if (notfound_fn == null) {
        if (findRoute(path, .{ .match = .closest, .has_notfound = true })) |r| {
            notfound_fn = r.notfound;
        }
    }

    const nf_fn = notfound_fn orelse return null;

    const pagectx = zx.Page.init(req, res, arena, io);
    const layoutctx = routing.cast(zx.Layout, pagectx);

    return applyLayoutsForPath(path, layoutctx, nf_fn(pagectx), app_ctx, null) catch |e| {
        std.log.err("layout failed for {s}: {t}", .{ path, e });
        return null;
    };
}

pub const HandleOptions = struct {
    http: Transport,
    request: zx.server.Request,
    response: zx.server.Response,
    pathname: []const u8,
    method: zx.server.Request.Method,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    base_path: ?[]const u8 = null,
    /// App context pointer (native server). WASI passes null.
    app_ctx: ?*anyopaque = null,
    /// When the route has a socket handler, the caller supplies a Socket bound
    /// to the same backend so `handle` can dispatch the upgrade.
    socket: zx.websocket.Conn = .{},
    /// True once part of a streamed response was sent, too late for an error page.
    started: ?*const bool = null,
};

pub const Outcome = union(enum) {
    /// Response (status/headers/body) is set on the backend. Emit as-is.
    response_ready: void,
    /// A full page component is ready; render it to the response writer.
    /// `streaming` indicates the route opted into HTML streaming.
    component: struct { component: Component, streaming: bool },
    /// The route handler upgraded to a WebSocket. The caller must run the
    /// receive loop and the open/close lifecycle.
    ws_upgraded: void,
    /// A streamed response failed after part of it was sent.
    aborted: anyerror,
    /// No route/handler matched. Component is pre-built when a notfound
    /// page exists; otherwise the caller should emit plain "404 Not Found".
    not_found: struct { component: ?Component },
};

pub const HandleResult = struct {
    outcome: Outcome,
    proxy: ProxyResult = .{},
};

pub fn handle(comptime handler_options: core_handler.Options, options: HandleOptions) !HandleResult {
    const matched_route = findRoute(options.pathname, .{ .match = .exact });
    const proxies = if (matched_route) |route| routeProxies(route, options.request) else notFoundProxies(options.pathname);

    // Fast path: no proxy wraps this request.
    if (proxies.len == 0) return .{ .outcome = try dispatch(handler_options, options, matched_route, null) };

    const Terminal = struct {
        options: *const HandleOptions,
        route: ?*const Route,
        outcome: ?Outcome = null,
        err: ?anyerror = null,

        fn call(ptr: *anyopaque, ctx: *zx.Proxy) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.outcome = dispatch(handler_options, self.options.*, self.route, ctx.chain.state) catch |e| {
                self.err = e;
                return;
            };
        }
    };
    var terminal: Terminal = .{ .options = &options, .route = matched_route };
    const proxy = runProxies(
        proxies,
        .{ .userdata = &terminal, .call = &Terminal.call },
        options.request,
        options.response,
        options.arena,
        options.io,
    );

    if (terminal.err) |e| return e;
    if (proxy.err) |err| {
        if (terminal.outcome) |o| if (o == .ws_upgraded) return .{ .outcome = o, .proxy = proxy };
        return .{ .outcome = errorOutcome(options, err), .proxy = proxy };
    }
    const outcome = terminal.outcome orelse return .{ .outcome = .response_ready, .proxy = proxy };
    if (proxy.aborted and outcome != .ws_upgraded) return .{ .outcome = .response_ready, .proxy = proxy };
    return .{ .outcome = outcome, .proxy = proxy };
}

fn errorOutcome(options: HandleOptions, err: anyerror) Outcome {
    if (options.started) |started| if (started.*) return .{ .aborted = err };
    const cmp = core_handler.prepareError(options.http, options.pathname, options.request, options.response, options.arena, options.io, options.app_ctx, err) orelse return .response_ready;
    return .{ .component = .{ .component = cmp, .streaming = false } };
}

// Changed states of a handled action/event; no content when nothing changed.
fn stateReply(http: anytype, body: ?[]const u8) Outcome {
    if (body) |b| {
        http.resHeaderSet("Content-Type", "application/json");
        http.resSetBody(b);
    } else http.resSetStatus(204);
    return .response_ready;
}

// Runs the page, action/event or API handler for `matched_route`, else not-found.
fn dispatch(
    comptime handler_options: core_handler.Options,
    options: HandleOptions,
    matched_route: ?*const Route,
    state_ptr: ?*const anyopaque,
) !Outcome {
    const http = options.http;
    const request = options.request;
    const response = options.response;
    const pathname = options.pathname;
    const arena = options.arena;
    const io = options.io;

    if (matched_route) |route| {
        // -- Page (action/event dispatch + render) --
        const page_result = try core_handler.handlePage(
            handler_options,
            route,
            request,
            response,
            options.allocator,
            arena,
            io,
            options.app_ctx,
            state_ptr,
        );

        switch (page_result) {
            .handled => |r| return stateReply(http, r.body),
            .handler_not_found => {
                http.resSetStatus(404);
                http.resSetBody("No server action or event registered under this id");
                return .response_ready;
            },
            .stale => {
                http.resSetStatus(409);
                return .response_ready;
            },
            .stale_native => {
                http.resSetStatus(303);
                http.resHeaderSet("Location", request.pathname);
                return .response_ready;
            },
            .page_error => |err| return errorOutcome(options, err),
            .component, .partial => |cmp| {
                if (try revalidated(options, route, cmp)) return .response_ready;
                return .{ .component = .{
                    .component = cmp,
                    .streaming = core_handler.isStreamingEnabled(route),
                } };
            },
            .not_found => {
                // Fall through to API route dispatch below.
            },
        }

        // -- API route dispatch --
        if (route.route) |handlers| {
            if (resolveCustomHandler(handlers, options.method, null)) |_| {
                const api_result = core_handler.handleApi(
                    route,
                    request,
                    response,
                    options.allocator,
                    io,
                    options.app_ctx,
                    state_ptr,
                    options.socket,
                );

                if (options.socket.isUpgraded()) return .ws_upgraded;
                switch (api_result) {
                    .handler_error => |err| return errorOutcome(options, err),
                    .handled => return .response_ready,
                    .not_found => {},
                }
            }
        }
    }

    // -- Not found --
    const nf_component = core_handler.prepareNotFound(http, pathname, request, response, arena, io, options.app_ctx, matched_route);
    return .{ .not_found = .{ .component = nf_component } };
}

// A prerendered page this server renders itself: sent with an `ETag`, as its file would be,
// or as a 304 when the browser has it. False leaves `page` to the backend.
fn revalidated(options: HandleOptions, route: *const Route, page: Component) !bool {
    if (comptime zx.platform.isBareMetal()) return false;
    if (!route.rendering.prerender or route.rendering.stream) return false;
    if (options.method != .GET and options.method != .HEAD) return false;
    if (options.http.resGetStatus() != 200) return false;
    // The dev tools read the component itself.
    if (options.http.reqHeaderHas("x-zx-devtool")) return false;
    if (PageCache.routeTtl(route)) |_| return false else |_| {}

    var out: std.Io.Writer.Allocating = .init(options.arena);
    var component = page;
    // The backend renders it again to report the error.
    core_handler.renderHtmlDocument(options.io, &out.writer, &component, options.base_path) catch return false;
    const body = out.written();

    const http = options.http;
    const etag = try options.arena.print("\"{x}\"", .{std.hash.Wyhash.hash(0, body)});
    http.resHeaderSet("ETag", etag);
    if (http.resHeaderGet("Cache-Control") == null) http.resHeaderSet("Cache-Control", "no-cache");
    if (http.resHeaderGet("Content-Type") == null) http.resHeaderSet("Content-Type", "text/html");
    if (http.reqHeaderGet("If-None-Match")) |known| if (Static.etagMatches(known, etag)) {
        http.resSetStatus(304);
        return true;
    };
    http.resSetBody(body);
    return true;
}

pub fn streamComponent(io: std.Io, component: Component, allocator: std.mem.Allocator, writer: *std.Io.Writer, base_path: ?[]const u8) ![]render.AsyncComponent {
    return render.stream(component, allocator, writer, .{ .base_path = base_path, .io = io });
}
