const std = @import("std");
const zx = @import("../../../../root.zig");

const server_dispatch = @import("../../../server/dispatch.zig");
const injections = @import("injections.zig");
const navigation = @import("navigation.zig");
const routing = @import("routing.zig");

const Router = zx.Router;
const Component = zx.Component;
const Allocator = std.mem.Allocator;
const Request = zx.http.Request;
const Response = zx.http.Response;

pub const ServerApp = zx.server.App;
pub const Route = ServerApp.Route;
pub const ProxyResult = Router.ProxyResult;

pub const Options = struct {
    is_dev: bool = false,
};

/// Result of page handling.
pub const PageResult = union(enum) {
    /// Successfully rendered page component (with layouts + injections applied).
    component: Component,
    /// Head and changed segment only, for a navigation fetch (see `navigation/segment.zig`).
    partial: Component,
    /// A server action or event ran; `body` holds the changed states, null if none.
    handled: struct { body: ?[]u8 = null },
    /// No page handler for this route.
    not_found: void,
    /// Error during page rendering.
    page_error: anyerror,
    /// No server action or event is registered under the request's id.
    handler_not_found: void,
    /// Action or event id from another build; the client reloads.
    stale: void,
    /// Native form post from another build; redirected to load the current one.
    stale_native: void,
};

/// Result of API handling.
pub const ApiResult = union(enum) {
    /// Request handled successfully.
    handled: void,
    /// No route handlers defined.
    not_found: void,
    /// Error during handler execution.
    handler_error: anyerror,
};

/// Run the cascading proxies of the closest route for a path no route matches.
/// `terminal` runs once the chain gets through (see `zx.Proxy`).
pub fn executeNotFoundProxy(
    pathname: []const u8,
    terminal: zx.Proxy.Chain.Terminal,
    request: Request,
    response: Response,
    arena: Allocator,
    io: std.Io,
) ProxyResult {
    return Router.runProxies(Router.notFoundProxies(pathname), terminal, request, response, arena, io);
}

/// Whether the page answers the request: by its `methods`, or because it runs a server action or event.
pub fn pageAnswers(route: *const Route, request: Request) bool {
    return pageMethodAllowed(route, request.method) or server_dispatch.isTriggered(request);
}

fn pageMethodAllowed(route: *const Route, method: Request.Method) bool {
    if (method == .GET) return true;
    // Answered like GET, unless a route.zig beside the page takes it.
    if (method == .HEAD) {
        const handlers = route.route orelse return true;
        if (handlers.head == null and handlers.handler == null) return true;
    }

    const methods = if (route.page_opts) |opts| opts.methods else &[_]zx.Page.Options.Method{.GET};
    for (methods) |m| {
        if (pageMethodEquals(m, method)) return true;
    }
    return false;
}

fn pageMethodEquals(page_method: zx.Page.Options.Method, method: Request.Method) bool {
    return switch (page_method) {
        .GET => method == .GET,
        .POST => method == .POST,
        .PUT => method == .PUT,
        .DELETE => method == .DELETE,
        .PATCH => method == .PATCH,
        .OPTIONS => method == .OPTIONS,
        .HEAD => method == .HEAD,
        .CONNECT => method == .CONNECT,
        .TRACE => method == .TRACE,
        .ALL => true,
    };
}

/// Handle a page request.
///
/// Performs action/event dispatch, renders the page component, applies
/// layout hierarchy, and injects build-time HTML. Returns the final
/// component ready to be serialized by the backend.
///
/// The caller is responsible for:
/// - Writing the component to the response (streaming or buffered)
/// - Dev-mode features (dev script injection, logging)
/// - Caching
pub fn handlePage(
    comptime options: Options,
    route: *const Route,
    request: Request,
    response: Response,
    allocator: Allocator,
    arena: Allocator,
    io: std.Io,
    app_ctx: ?*anyopaque,
    proxy_state_ptr: ?*const anyopaque,
) !PageResult {
    const app_ptr: ?*const anyopaque = if (app_ctx) |p| @ptrCast(p) else null;
    const pagectx = zx.Page.init(request, response, allocator, io);

    const page_fn = route.page orelse return .not_found;

    // -- Server action / event dispatch --
    switch (try server_dispatch.dispatch(request, response, allocator, arena, pagectx)) {
        .not_triggered, .ok_native => {},
        .ok => |r| return .{ .handled = .{ .body = r.body } },
        .not_found => return .handler_not_found,
        .stale => return .stale,
        .stale_native => return .stale_native,
    }

    if (!pageAnswers(route, request)) return .not_found;

    // -- Render page --
    var page_component = page_fn(pagectx, app_ptr, proxy_state_ptr) catch |err| {
        return .{ .page_error = err };
    };

    if (comptime options.is_dev) {
        page_component = zx.util.devtool.namedBoundary(arena, "Page", page_component);
    }

    const layoutctx = routing.cast(zx.Layout, pagectx);
    var used_layout = false;
    var outlets: Router.Outlets = .{};
    const mode = navigation.mode(route);
    page_component = Router.applyLayouts(
        route,
        request.pathname,
        layoutctx,
        page_component,
        app_ptr,
        proxy_state_ptr,
        if (comptime options.is_dev) &used_layout else null,
        if (mode == .segment) &outlets else null,
    ) catch |err| return .{ .page_error = err };

    injections.inject(arena, pagectx.io, &page_component, request.pathname, mode == .segment);

    // Without a layout there is nothing to keep: load documents.
    if (outlets.len > 0) {
        const segment = navigation.segment;
        if (segment.requested(request)) {
            if (segment.partial(arena, pagectx.io, request, &page_component, &outlets)) |p| {
                segment.setHeaders(arena, response, route);
                return .{ .partial = p };
            }
        }
        segment.markHead(arena, pagectx.io, &page_component);
    } else switch (mode) {
        .native => {},
        .speculative => |s| navigation.speculative.inject(arena, pagectx.io, &page_component, s),
        .segment => navigation.speculative.inject(arena, pagectx.io, &page_component, .{}),
    }

    if (comptime options.is_dev) {
        if (used_layout) {
            page_component = zx.util.devtool.namedBoundary(arena, "Layout", page_component);
        }
    }

    return .{ .component = page_component };
}

/// Handle an API request.
///
/// Resolves the handler based on HTTP method and calls it.
/// For WebSocket routes, the caller should pass a backend-specific Socket
/// and check for upgrades after this returns.
///
/// The caller is responsible for:
/// - WebSocket upgrade detection and completion
/// - Error rendering on handler_error
pub fn handleApi(
    route: *const Route,
    request: Request,
    response: Response,
    allocator: Allocator,
    io: std.Io,
    app_ctx: ?*anyopaque,
    proxy_state_ptr: ?*const anyopaque,
    socket: zx.websocket.Conn,
) ApiResult {
    const handlers = route.route orelse return .not_found;

    // Resolve handler for HTTP method
    const route_fn = Router.resolveCustomHandler(handlers, request.method, request.method_name) orelse return .not_found;

    const app_ptr: ?*const anyopaque = if (app_ctx) |p| @ptrCast(p) else null;
    var routectx = zx.Route.init(request, response, allocator, io);
    if (handlers.socket != null) routectx.socket = socket;
    route_fn(routectx, app_ptr, proxy_state_ptr) catch |err| return .{ .handler_error = err };

    return .handled;
}

/// Render a not-found page with layout hierarchy.
/// Returns the rendered component, or null if no notfound handler found.
pub fn renderNotFound(
    pathname: []const u8,
    request: Request,
    response: Response,
    allocator: Allocator,
    io: std.Io,
    app_ctx: ?*anyopaque,
    matched_route: ?*const Route,
) ?Component {
    return Router.renderNotFoundComponent(allocator, request, response, io, app_ctx, pathname, matched_route);
}

/// Render an error page with layout hierarchy.
/// Returns the rendered component, or null if no error handler found.
pub fn renderError(
    pathname: []const u8,
    request: Request,
    response: Response,
    allocator: Allocator,
    io: std.Io,
    app_ctx: ?*anyopaque,
    err: anyerror,
) ?Component {
    return Router.renderErrorComponent(allocator, request, response, io, app_ctx, pathname, err);
}

/// Set 404 status/content-type and build the notfound component (if any).
/// When no notfound page exists, sets the plain-text fallback body.
pub fn prepareNotFound(
    http: zx.http.Transport,
    pathname: []const u8,
    request: Request,
    response: Response,
    allocator: Allocator,
    io: std.Io,
    app_ctx: ?*anyopaque,
    matched_route: ?*const Route,
) ?Component {
    http.resSetStatus(404);
    http.resHeaderSet("Content-Type", "text/html");
    if (renderNotFound(pathname, request, response, allocator, io, app_ctx, matched_route)) |cmp| {
        var page = cmp;
        injections.inject(allocator, io, &page, pathname, false);
        return page;
    }
    http.resSetBody("404 Not Found");
    return null;
}

/// Set the error's status (`zx.http.errorStatus`)/content-type and build the error component (if any).
/// When no error page exists, sets the plain-text fallback body.
pub fn prepareError(
    http: zx.http.Transport,
    pathname: []const u8,
    request: Request,
    response: Response,
    allocator: Allocator,
    io: std.Io,
    app_ctx: ?*anyopaque,
    err: anyerror,
) ?Component {
    const status = zx.http.errorStatus(err);
    // The client's mistake, not the app's.
    const bad_request = status.class() == .client_error;
    if (bad_request) std.log.debug("bad request at {s}: {t}", .{ pathname, err }) else std.log.err("handler error at {s}: {t}", .{ pathname, err });
    // freestanding/WASI has no @returnAddress, so traces are always empty there.
    if (comptime std.debug.sys_can_stack_trace and zx.platform.os != .freestanding) {
        if (!bad_request) if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        };
    }
    response.setStatus(status);
    http.resHeaderSet("Content-Type", "text/html");
    if (renderError(pathname, request, response, allocator, io, app_ctx, err)) |cmp| {
        var page = cmp;
        injections.inject(allocator, io, &page, pathname, false);
        return page;
    }
    http.resSetBody(allocator.print("{f}", .{response}) catch "");
    return null;
}

/// Write `<!DOCTYPE html>` followed by the rendered component.
pub fn renderHtmlDocument(io: std.Io, writer: *std.Io.Writer, component: *Component, base_path: ?[]const u8) !void {
    try writer.writeAll("<!DOCTYPE html>\n");
    try component.render(writer, .{ .base_path = base_path, .io = io });
}

/// Inject build-time HTML (scripts, styles, etc.) into head/body elements.
/// See `injections.zig` for the comptime rendering of structured injections.
/// Only injections whose `pathname` filter matches are applied.
/// Whether `route` is an API route that sends its body as it writes it.
pub fn streamsBody(route: ?*const Route) bool {
    const r = route orelse return false;
    return r.route != null and r.page == null and r.rendering.stream;
}

/// Check if streaming is enabled for a route.
pub fn isStreamingEnabled(route: *const Route) bool {
    return route.rendering.stream;
}
