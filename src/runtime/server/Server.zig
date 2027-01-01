const std = @import("std");
const builtin = @import("builtin");
const app_module = @import("app");

const zx = @import("../../root.zig");
const constants = @import("../core/constants.zig");
const AppConfig = @import("../core/App/Config.zig");
const validate = @import("validate.zig");
const schema = @import("../core/App/Router/schema.zig");
const routing = @import("../core/App/Router/routing.zig");

const Allocator = std.mem.Allocator;
const Component = zx.Component;

pub const AppMeta = struct {
    pub const Opts = struct {
        rendering: ?[]const u8 = null,
        caching_ttl_s: ?i64 = null,
        caching_key: ?[]const u8 = null,
        prerender: bool = false,
        dynamic: bool = false,
        stream: bool = false,
        has_static: bool = false,
    };

    pub const Route = struct {
        path: []const u8,
        kind: []const u8 = "Page",
        methods: []const []const u8 = &.{},
        has_page: bool = false,
        has_route: bool = false,
        has_layout: bool = false,
        has_notfound: bool = false,
        has_error: bool = false,
        has_proxy: bool = false,
        is_dynamic: bool = false,
        page_opts: ?Opts = null,
        route_opts: ?Opts = null,
        layout_opts: ?Opts = null,
        /// Effective rendering after layout inheritance.
        rendering: Opts = .{},
    };
    pub const Config = struct {
        server: AppConfig.Server,
    };

    routes: []const Route,
    config: AppMeta.Config,
    version: []const u8,

    pub fn init(allocator: std.mem.Allocator, meta: *App, config: AppConfig.Server) !AppMeta {
        var routes = try allocator.alloc(Route, meta.routes.len);

        for (meta.routes, 0..) |route, i| {
            const is_dynamic = std.mem.find(u8, route.path, ":") != null;
            const kind, const methods = try getRouteKindAndMethods(allocator, route);
            routes[i] = Route{
                .path = try allocator.dupe(u8, route.path),
                .kind = kind,
                .methods = methods,
                .has_page = route.page != null,
                .has_route = route.route != null,
                .has_layout = route.layout != null,
                .has_notfound = route.notfound != null,
                .has_error = route.@"error" != null,
                .has_proxy = route.proxy != null,
                .is_dynamic = is_dynamic,
                .page_opts = try serializePageOpts(allocator, route.page_opts),
                .route_opts = try serializeRouteOpts(allocator, route.route_opts),
                .layout_opts = try serializeLayoutOpts(allocator, route.layout_opts),
            };
            renderingOpts(&routes[i].rendering, route.rendering);
        }

        const version = try allocator.dupe(u8, zx.info.version);

        return AppMeta{
            .routes = routes,
            .config = AppMeta.Config{
                .server = config,
            },
            .version = version,
        };
    }

    pub fn deinit(self: *AppMeta, allocator: std.mem.Allocator) void {
        for (self.routes) |route| {
            allocator.free(route.path);
            allocator.free(route.methods);
        }
        allocator.free(self.routes);
        allocator.free(self.version);
    }

    pub fn serializeRoutes(self: AppMeta, writer: anytype) !void {
        try zx.util.zxon.serialize(self.routes, writer, .{});
    }
    pub fn serializeInfo(self: AppMeta, writer: anytype) !void {
        const Info = struct {
            version: []const u8,
            route_count: usize,
            address: ?[]const u8 = null,
            port: ?u16 = null,
            workers: ?u16 = null,
            thread_pool: ?u16 = null,
        };
        try zx.util.zxon.serialize(Info{
            .version = self.version,
            .route_count = self.routes.len,
            .address = self.config.server.address,
            .port = self.config.server.port,
            .workers = self.config.server.workers.count,
            .thread_pool = self.config.server.thread_pool.count,
        }, writer, .{});
    }

    fn serializeCaching(allocator: std.mem.Allocator, caching: ?zx.attr.Caching) !struct { ?i64, ?[]const u8 } {
        const c = caching orelse return .{ null, null };
        const ttl_s: i64 = @intCast(c.ttl.toSeconds());
        const key = if (c.key) |k| try allocator.dupe(u8, k) else null;
        return .{ ttl_s, key };
    }

    /// Name of the matching `zx.Page.Options.Rendering` preset, or "custom".
    fn renderingName(r: zx.Page.Options.Rendering) []const u8 {
        inline for (.{ "default", "prerendered", "request", "streamed" }) |name| {
            if (std.meta.eql(r, @field(zx.Page.Options.Rendering, name))) return name;
        }
        return "custom";
    }

    fn renderingOpts(o: *Opts, rendering: ?zx.Page.Options.Rendering) void {
        const r = rendering orelse return;
        o.rendering = renderingName(r);
        o.prerender = r.prerender;
        o.dynamic = r.dynamic;
        o.stream = r.stream;
    }

    fn serializePageOpts(allocator: std.mem.Allocator, opts: ?zx.Page.Options) !?Opts {
        const o = opts orelse return null;
        const ttl_s, const key = try serializeCaching(allocator, o.caching);
        var out = Opts{ .caching_ttl_s = ttl_s, .caching_key = key, .has_static = o.static != null };
        renderingOpts(&out, o.rendering);
        return out;
    }

    fn serializeRouteOpts(allocator: std.mem.Allocator, opts: ?zx.Route.Options) !?Opts {
        const o = opts orelse return null;
        const ttl_s, const key = try serializeCaching(allocator, o.caching);
        var out = Opts{ .caching_ttl_s = ttl_s, .caching_key = key, .has_static = o.static != null };
        renderingOpts(&out, o.rendering);
        return out;
    }

    fn serializeLayoutOpts(allocator: std.mem.Allocator, opts: ?zx.Layout.Options) !?Opts {
        const o = opts orelse return null;
        const ttl_s, const key = try serializeCaching(allocator, o.caching);
        var out = Opts{ .caching_ttl_s = ttl_s, .caching_key = key };
        renderingOpts(&out, o.rendering);
        return out;
    }

    fn getRouteKindAndMethods(allocator: std.mem.Allocator, route: App.Route) !struct { []const u8, []const []const u8 } {
        var methods = std.ArrayList([]const u8).empty;
        defer methods.deinit(allocator);

        if (route.route) |handlers| {
            if (handlers.handler != null) try methods.append(allocator, "ANY");
            if (handlers.get != null) try methods.append(allocator, "GET");
            if (handlers.post != null) try methods.append(allocator, "POST");
            if (handlers.put != null) try methods.append(allocator, "PUT");
            if (handlers.delete != null) try methods.append(allocator, "DELETE");
            if (handlers.patch != null) try methods.append(allocator, "PATCH");
            if (handlers.head != null) try methods.append(allocator, "HEAD");
            if (handlers.options != null) try methods.append(allocator, "OPTIONS");

            if (handlers.custom_methods) |custom_methods| {
                for (custom_methods) |custom| {
                    try methods.append(allocator, custom.method);
                }
            }

            return .{ "Route", try methods.toOwnedSlice(allocator) };
        }

        if (route.folder) return .{ "Folder", &.{} };

        try methods.append(allocator, "GET");

        if (route.page_opts) |page_opts| {
            for (page_opts.methods) |method| {
                if (method == .GET) continue;
                try methods.append(allocator, @tagName(method));
            }
        }

        return .{ "Page", try methods.toOwnedSlice(allocator) };
    }
};

fn getOptions(comptime T: type, comptime R: type) ?R {
    return if (@hasDecl(T, "options")) T.options else null;
}

// A not-found page takes `zx.Page.Options`, but only `caching` applies to it.
fn notFoundOptions(comptime path: []const u8, comptime T: type) ?zx.Page.Options {
    const o = getOptions(T, zx.Page.Options) orelse return null;
    const defaults: zx.Page.Options = .{};
    for (@typeInfo(zx.Page.Options).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "caching")) continue;
        if (!std.meta.eql(@field(o, name), @field(defaults, name)))
            @compileError(path ++ "/notfound.zx: `options." ++ name ++ "` has no effect on a not-found page; only `caching` applies");
    }
    return o;
}

pub const App = struct {
    pub const StdInput = struct {
        const Header = struct {
            name: []const u8,
            value: []const u8,
        };
        url: []const u8,
        method: zx.server.Request.Method,
        headers: []const Header,
        body: []const u8,
    };

    /// Route handler function type for API routes
    pub const RouteHandler = *const fn (ctx: zx.Route, app_ptr: ?*const anyopaque, state_ptr: ?*const anyopaque) anyerror!void;

    /// Socket message handler function type for WebSocket connections
    /// Called for each message received from the client
    pub const SocketHandler = *const fn (
        socket: zx.websocket.Conn,
        message: zx.websocket.Message,
        upgrade_data: ?[]const u8,
        allocator: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
    ) void;

    /// Socket open handler function type (optional)
    /// Called once when the WebSocket connection is established
    pub const SocketOpenHandler = *const fn (
        socket: zx.websocket.Conn,
        upgrade_data: ?[]const u8,
        allocator: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
    ) void;

    /// Socket close handler function type (optional)
    /// Called once when the WebSocket connection is closed
    pub const SocketCloseHandler = *const fn (
        socket: zx.websocket.Conn,
        upgrade_data: ?[]const u8,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) void;

    /// Custom method entry for non-standard HTTP methods
    pub const CustomMethod = struct {
        method: []const u8,
        handler: RouteHandler,
    };

    /// Struct containing all HTTP method handlers for an API route
    pub const RouteHandlers = struct {
        handler: ?RouteHandler = null, // Catch-all undefined standard HTTP method
        get: ?RouteHandler = null,
        post: ?RouteHandler = null,
        put: ?RouteHandler = null,
        delete: ?RouteHandler = null,
        patch: ?RouteHandler = null,
        head: ?RouteHandler = null,
        options: ?RouteHandler = null,
        custom_methods: ?[]const CustomMethod = null, // Arbitrary uppercase methods
        socket: ?SocketHandler = null,
        socket_open: ?SocketOpenHandler = null,
        socket_close: ?SocketCloseHandler = null,
    };

    // Standard HTTP methods to exclude from custom detection
    fn isStandardMethod(name: []const u8) bool {
        const standard_methods = [_][]const u8{ "Route", "Socket", "SocketOpen", "SocketClose", "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS" };
        for (standard_methods) |std_method| {
            if (std.mem.eql(u8, name, std_method)) return true;
        }
        return false;
    }

    fn isAllUppercase(name: []const u8) bool {
        if (name.len == 0) return false;
        for (name) |c| if (!std.ascii.isUpper(c)) return false;
        return true;
    }

    /// Comptime function to build RouteHandlers from a route module
    /// Optionally takes a page module to validate for method conflicts
    pub fn route(comptime T: type, comptime PageModule: ?type) RouteHandlers {
        @setEvalBranchQuota(20_000);

        // Validate for method conflicts when page module is provided
        if (PageModule) |P| {
            const page_methods = if (@hasDecl(P, "options") and @hasField(@TypeOf(P.options), "methods"))
                P.options.methods
            else
                &[_]zx.Page.Options.Method{.GET};

            // Check for specific method conflicts
            inline for (page_methods) |method| {
                const method_name = @tagName(method);
                if (@hasDecl(T, method_name)) {
                    @compileError("route.zig cannot define " ++ method_name ++ " handler when page.zx handles it. Remove the method from route.zig or page_opts.methods.");
                }
            }

            // Check for Route() catch-all conflict when page handles non-GET methods
            // Route() would intercept methods that page.zx should handle
            if (@hasDecl(T, "Route")) {
                inline for (page_methods) |method| {
                    if (method != .GET) {
                        @compileError("route.zig cannot define Route() catch-all handler when page.zx handles " ++ @tagName(method) ++ ". Use specific method handlers (POST, PUT, etc.) in route.zig instead.");
                    }
                }
            }
        }

        // Count custom methods first
        comptime var custom_count: usize = 0;
        const decls = @typeInfo(T).@"struct".decl_names;
        for (decls) |decl| {
            if (!isStandardMethod(decl) and isAllUppercase(decl)) {
                const field = @field(T, decl);
                const FieldType = @TypeOf(field);
                if (@typeInfo(FieldType) == .@"fn") {
                    custom_count += 1;
                }
            }
        }

        // Build custom methods array as const
        const custom_methods = comptime blk: {
            var methods: [custom_count]CustomMethod = undefined;
            var idx: usize = 0;
            for (decls) |decl| {
                if (!isStandardMethod(decl) and isAllUppercase(decl)) {
                    const field = @field(T, decl);
                    const FieldType = @TypeOf(field);
                    if (@typeInfo(FieldType) == .@"fn") {
                        methods[idx] = .{
                            .method = decl,
                            .handler = wrapRoute(field),
                        };
                        idx += 1;
                    }
                }
            }
            break :blk methods;
        };

        return .{
            .handler = if (@hasDecl(T, "Route")) wrapRoute(T.Route) else null,
            .get = if (@hasDecl(T, "GET")) wrapRoute(T.GET) else null,
            .post = if (@hasDecl(T, "POST")) wrapRoute(T.POST) else null,
            .put = if (@hasDecl(T, "PUT")) wrapRoute(T.PUT) else null,
            .delete = if (@hasDecl(T, "DELETE")) wrapRoute(T.DELETE) else null,
            .patch = if (@hasDecl(T, "PATCH")) wrapRoute(T.PATCH) else null,
            .head = if (@hasDecl(T, "HEAD")) wrapRoute(T.HEAD) else null,
            .options = if (@hasDecl(T, "OPTIONS")) wrapRoute(T.OPTIONS) else null,
            .custom_methods = if (custom_count > 0) &custom_methods else null,
            .socket = if (@hasDecl(T, "Socket")) wrapSocket(T.Socket) else null,
            .socket_open = if (@hasDecl(T, "SocketOpen")) wrapSocketOpen(T.SocketOpen) else null,
            .socket_close = if (@hasDecl(T, "SocketClose")) wrapSocketClose(T.SocketClose) else null,
        };
    }

    fn wrapSocket(comptime func: anytype) SocketHandler {
        return struct {
            fn wrapper(conn: zx.websocket.Conn, message: zx.websocket.Message, upgrade_data: ?[]const u8, allocator: std.mem.Allocator, _: std.mem.Allocator, io: std.Io) void {
                callSocket(func, conn, .{message}, upgrade_data, allocator, io) catch |err|
                    std.log.err("Socket handler error: {t}", .{err});
            }
        }.wrapper;
    }

    fn wrapSocketOpen(comptime func: anytype) SocketOpenHandler {
        return struct {
            fn wrapper(conn: zx.websocket.Conn, upgrade_data: ?[]const u8, allocator: std.mem.Allocator, _: std.mem.Allocator, io: std.Io) void {
                callSocket(func, conn, .{}, upgrade_data, allocator, io) catch |err| {
                    std.log.err("SocketOpen handler error: {t}", .{err});
                    // Internal error: the socket may be half set up.
                    conn.transport.wsClose(1011);
                };
            }
        }.wrapper;
    }

    fn wrapSocketClose(comptime func: anytype) SocketCloseHandler {
        return struct {
            fn wrapper(conn: zx.websocket.Conn, upgrade_data: ?[]const u8, allocator: std.mem.Allocator, io: std.Io) void {
                callSocket(func, conn, .{}, upgrade_data, allocator, io) catch |err|
                    std.log.err("SocketClose handler error: {t}", .{err});
            }
        }.wrapper;
    }

    // Calls `func(socket, event..., data)`; handlers may leave out the trailing upgrade data.
    fn callSocket(
        comptime func: anytype,
        conn: zx.websocket.Conn,
        event: anytype,
        upgrade_data: ?[]const u8,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) anyerror!void {
        var arena_instance = std.heap.ArenaAllocator.init(allocator);
        defer arena_instance.deinit();

        const socket: zx.Route.Socket = .{
            .conn = conn,
            .allocator = allocator,
            .arena = arena_instance.allocator(),
            .io = io,
        };
        const args = .{socket} ++ event;
        const param_types = @typeInfo(@TypeOf(func)).@"fn".param_types;
        if (comptime param_types.len == args.len) return @call(.auto, func, args);

        const Data = param_types[args.len].?;
        const data: Data = if (upgrade_data) |bytes|
            std.mem.bytesToValue(Data, bytes[0..@sizeOf(Data)])
        else
            std.mem.zeroes(Data);
        return @call(.auto, func, args ++ .{data});
    }

    fn injectApp(comptime AppType: type, app_ptr: ?*const anyopaque) error{MissingAppContext}!AppType {
        if (AppType == void) return {};

        if (app_ptr == null) {
            if (comptime @typeInfo(AppType) == .optional) return null;
            return error.MissingAppContext;
        }
        return fromPtr(AppType, app_ptr.?);
    }

    // `ptr` points at a plain value, so `?T` wraps what `T` would read.
    fn fromPtr(comptime T: type, ptr: *const anyopaque) T {
        return switch (@typeInfo(T)) {
            .optional => |o| fromPtr(o.child, ptr),
            .pointer => @ptrFromInt(@intFromPtr(ptr)),
            else => @as(*align(1) const T, @ptrCast(ptr)).*,
        };
    }

    fn injectState(comptime StateType: type, state_ptr: ?*const anyopaque) error{MissingProxyState}!StateType {
        if (StateType == void) return {};

        if (state_ptr == null) {
            if (comptime @typeInfo(StateType) == .optional) return null;
            if (comptime @typeInfo(StateType) == .pointer) return error.MissingProxyState;
            return std.mem.zeroes(StateType);
        }
        return fromPtr(StateType, state_ptr.?);
    }

    /// Wrapper to allow routes to return void or !void.
    /// Route function shape: `(ctx?: zx.Route, app?: App, state?: State)`. `app` and `state` are
    /// positional; a `zx.Route.Schema(...)` is found by type and can sit in any slot.
    fn wrapRoute(comptime routeFn: anytype) RouteHandler {
        const fn_info = @typeInfo(@TypeOf(routeFn)).@"fn";
        const R = fn_info.return_type.?;

        return struct {
            fn wrapper(ctx: zx.Route, app_ptr: ?*const anyopaque, state_ptr: ?*const anyopaque) anyerror!void {
                comptime var types: [fn_info.param_types.len]type = undefined;
                inline for (fn_info.param_types, 0..) |P, i| types[i] = P.?;

                var args: @Tuple(&types) = undefined;
                comptime var injected: usize = 0;
                inline for (types, 0..) |T, i| {
                    if (T == zx.Route) {
                        args[i] = ctx;
                    } else if (comptime schema.isSchema(T)) {
                        args[i] = .init(ctx);
                    } else {
                        args[i] = switch (injected) {
                            0 => try injectApp(T, app_ptr),
                            1 => try injectState(T, state_ptr),
                            else => @compileError("Route function takes at most (ctx, app?, state?) and a zx.Route.Schema"),
                        };
                        injected += 1;
                    }
                }
                if (R == void) @call(.auto, routeFn, args) else try @call(.auto, routeFn, args);
            }
        }.wrapper;
    }

    /// Proxy handler function type - called before page/route handlers
    pub const ProxyHandler = zx.Proxy.Handler;

    /// Wrapper to allow proxy handlers to return void or !void
    fn wrapProxy(comptime proxyFn: anytype) ProxyHandler {
        const R = @typeInfo(@TypeOf(proxyFn)).@"fn".return_type.?;
        return struct {
            fn wrapper(ctx: *zx.Proxy) anyerror!void {
                if (R == void) {
                    proxyFn(ctx);
                } else {
                    try proxyFn(ctx);
                }
            }
        }.wrapper;
    }

    /// Comptime function to extract global Proxy handler from a proxy module (cascades to child routes)
    pub fn proxy(comptime T: type) ?ProxyHandler {
        if (@hasDecl(T, "Proxy")) {
            return wrapProxy(T.Proxy);
        }
        return null;
    }

    /// Comptime function to extract PageProxy handler from a proxy module (does NOT cascade)
    pub fn pageProxy(comptime T: type) ?ProxyHandler {
        if (@hasDecl(T, "PageProxy")) {
            return wrapProxy(T.PageProxy);
        }
        return null;
    }

    /// Comptime function to extract RouteProxy handler from a proxy module (does NOT cascade)
    pub fn routeProxy(comptime T: type) ?ProxyHandler {
        if (@hasDecl(T, "RouteProxy")) {
            return wrapProxy(T.RouteProxy);
        }
        return null;
    }

    /// Page handler function type
    pub const PageHandler = *const fn (ctx: zx.Page, app_ptr: ?*const anyopaque, state_ptr: ?*const anyopaque) anyerror!Component;

    /// Layout handler function type
    pub const LayoutHandler = *const fn (ctx: zx.Layout, component: Component, app_ptr: ?*const anyopaque, state_ptr: ?*const anyopaque) anyerror!Component;

    /// Comptime function to wrap a page module's Page function.
    /// The app context and state are read from type-erased pointers in ctx and cast to the appropriate types.
    pub fn page(comptime T: type) PageHandler {
        const pageFn = routing.pageFn(T);

        const FnType = @TypeOf(pageFn);
        const fn_info = @typeInfo(FnType).@"fn";
        const R = fn_info.return_type.?;
        const n_params = fn_info.param_types.len;

        return struct {
            fn wrapper(ctx: zx.Page, app_ptr: ?*const anyopaque, state_ptr: ?*const anyopaque) anyerror!Component {
                if (n_params <= 1) return routing.callPage(pageFn, ctx);
                if (n_params == 2) {
                    const app_with_ctx = try injectApp(fn_info.param_types[1].?, app_ptr);
                    if (R == Component) return pageFn(ctx, app_with_ctx) else return try pageFn(ctx, app_with_ctx);
                }
                if (n_params == 3) {
                    const app_with_ctx = try injectApp(fn_info.param_types[1].?, app_ptr);
                    const state = try injectState(fn_info.param_types[2].?, state_ptr);
                    if (R == Component) return pageFn(ctx, app_with_ctx, state) else return try pageFn(ctx, app_with_ctx, state);
                }
                @compileError("Page function must have 0-3 parameters: () for a comptime page, or (ctx, app?, state?)");
            }
        }.wrapper;
    }

    /// Comptime function to wrap a layout module's Layout function.
    /// Layout signature (positional): `(ctx: zx.Layout, children: Component, app?, state?)`
    pub fn layout(comptime T: type) LayoutHandler {
        const layoutFn = T.Layout;
        const FnType = @TypeOf(layoutFn);
        const fn_info = @typeInfo(FnType).@"fn";
        const n_params = fn_info.param_types.len;

        return struct {
            fn wrapper(ctx: zx.Layout, component: Component, app_ptr: ?*const anyopaque, state_ptr: ?*const anyopaque) anyerror!Component {
                if (n_params <= 2) return routing.callLayout(layoutFn, ctx, component);
                if (n_params == 3) {
                    const app_with_ctx = try injectApp(fn_info.param_types[2].?, app_ptr);
                    return layoutFn(ctx, component, app_with_ctx);
                }
                if (n_params == 4) {
                    const app_with_ctx = try injectApp(fn_info.param_types[2].?, app_ptr);
                    const state = try injectState(fn_info.param_types[3].?, state_ptr);
                    return layoutFn(ctx, component, app_with_ctx, state);
                }
                @compileError("Layout function must have 1-4 parameters: (children) for a comptime layout, or (ctx, children, app?, state?)");
            }
        }.wrapper;
    }

    pub fn notfound(comptime T: type) ?*const fn (page: zx.Page) Component {
        if (@hasDecl(T, "NotFound")) {
            return T.NotFound;
        }
        return null;
    }
    pub fn @"error"(comptime T: type) ?*const fn (page: zx.Page, err: anyerror) Component {
        if (@hasDecl(T, "Error")) {
            return T.Error;
        }
        return null;
    }

    pub const Route = struct {
        path: []const u8,
        // Has no page or route: it never matches a request, but its layout, notfound,
        // error and proxies apply to the paths below it.
        folder: bool = false,
        page: ?PageHandler = null,
        layout: ?LayoutHandler = null,
        notfound: ?*const fn (page: zx.Page) Component = null,
        @"error": ?*const fn (page: zx.Page, err: anyerror) Component = null,
        page_opts: ?zx.Page.Options = null,
        layout_opts: ?zx.Layout.Options = null,
        notfound_opts: ?zx.Page.Options = null,
        route: ?RouteHandlers = null,
        route_opts: ?zx.Route.Options = null,
        proxy: ?ProxyHandler = null,
        page_proxy: ?ProxyHandler = null,
        route_proxy: ?ProxyHandler = null,
        // Full chains, resolved at comptime: every ancestor `Proxy` (root first,
        // this route's own last), then `PageProxy` / `RouteProxy`.
        proxies: []const ProxyHandler = &.{},
        page_proxies: []const ProxyHandler = &.{},
        route_proxies: []const ProxyHandler = &.{},
        /// Effective rendering after layout inheritance (see `resolveRendering`).
        rendering: zx.Page.Options.Rendering = .default,
        /// Effective navigation after layout inheritance (see `resolveNavigation`).
        navigation: zx.Page.Options.Navigation = .native,
        /// Effective caching after layout inheritance (see `resolveCaching`).
        caching: ?zx.attr.Caching = null,

        /// Prefer `page_opts.static` over `route_opts.static` when both are set.
        pub fn staticFn(self: *const Route) ?zx.Static.Fn {
            if (self.page_opts) |page_opts| {
                if (page_opts.static) |s| return s;
            }
            if (self.route_opts) |route_opts| {
                if (route_opts.static) |s| return s;
            }
            return null;
        }

        /// True when a static build should skip this route.
        pub fn isDynamic(self: *const Route) bool {
            return self.rendering.dynamic;
        }

        /// Whether a static build should skip this route. With `prerendered_only`, only routes
        /// with `rendering.prerender` are written.
        pub fn skipsStatic(self: *const Route, prerendered_only: bool) bool {
            if (self.rendering.dynamic) return true;
            return prerendered_only and !self.rendering.prerender;
        }

        /// Run the route's `static` fn and return ZON-ready param sets, or null if unset.
        pub fn resolveStaticParams(self: *const Route, allocator: Allocator, io: std.Io) !?[]const []const zx.Static.Param {
            const static_fn = self.staticFn() orelse return null;
            var ctx = zx.Static.init(allocator, io);
            try static_fn(&ctx);
            return try ctx.params.entries.toOwnedSlice(allocator);
        }
    };

    routes: []const Route,
};

const server_routes = blk: {
    var routes: [app_module.routes.len]App.Route = undefined;
    for (app_module.routes, 0..) |route, i| {
        validateRoute(route);
        const rendering = resolveRendering(route.path, route);
        // Served from the static dir: drop the handlers (and all they pull in).
        const omit = @import("app_opts").omit_prerendered and rendering.prerender;
        routes[i] = App.Route{
            .path = route.path,
            .folder = route.page == null and route.route == null,

            .page = if (omit) null else if (route.page) |page| App.page(page) else null,
            .layout = if (route.layout) |layout| App.layout(layout) else null,
            .notfound = if (route.notfound) |notfound| App.notfound(notfound) else null,
            .@"error" = if (route.@"error") |err| App.@"error"(err) else null,
            .route = if (omit) null else if (route.route) |rt| App.route(rt, if (route.page) |page| page else null) else null,

            .route_opts = if (route.route) |o| withoutStatic(getOptions(o, zx.Route.Options), omit) else null,
            .page_opts = if (route.page) |o| withoutStatic(getOptions(o, zx.Page.Options), omit) else null,
            .layout_opts = if (route.layout) |o| getOptions(o, zx.Layout.Options) else null,
            .notfound_opts = if (route.notfound) |o| notFoundOptions(route.path, o) else null,

            .proxy = if (route.proxy) |proxy| App.proxy(proxy) else null,
            .page_proxy = if (route.proxy) |proxy| App.pageProxy(proxy) else null,
            .route_proxy = if (route.proxy) |proxy| App.routeProxy(proxy) else null,
            .proxies = proxyChain(route.path, null),
            .page_proxies = proxyChain(route.path, if (route.proxy) |proxy| App.pageProxy(proxy) else null),
            .route_proxies = proxyChain(route.path, if (route.proxy) |proxy| App.routeProxy(proxy) else null),
            .rendering = rendering,
            .navigation = resolveNavigation(route.path, route),
            .caching = resolveCaching(route, inherited(.caching, route.path), rendering),
        };
    }

    break :blk routes;
};

/// A page's own `navigation`, else the nearest layout's at or above its path, else `.native`.
fn resolveNavigation(comptime path: []const u8, comptime route: anytype) zx.Page.Options.Navigation {
    @setEvalBranchQuota(100_000);
    const page = route.page orelse return .native;
    if (getOptions(page, zx.Page.Options)) |o| if (o.navigation) |n| return n;

    return inherited(.navigation, path) orelse .native;
}

/// A page's own `caching`, else the nearest layout's at or above its path unless the page
/// is `dynamic`. API routes only use their own setting.
fn resolveCaching(comptime route: anytype, comptime layout: ?zx.attr.Caching, comptime rendering: zx.Page.Options.Rendering) ?zx.attr.Caching {
    if (route.page) |page| {
        if (getOptions(page, zx.Page.Options)) |o| if (o.caching) |c| return c;
        if (!rendering.dynamic) if (layout) |c| return c;
    }
    if (route.route) |rt| if (getOptions(rt, zx.Route.Options)) |o| return o.caching;
    return null;
}

/// An option of the nearest layout at or above `path` that sets it.
fn inherited(comptime option: @EnumLiteral(), comptime path: []const u8) @FieldType(zx.Layout.Options, @tagName(option)) {
    @setEvalBranchQuota(100_000);
    var best: @FieldType(zx.Layout.Options, @tagName(option)) = null;
    var best_len: usize = 0;
    for (app_module.routes) |ancestor| {
        const layout = ancestor.layout orelse continue;
        const lo = getOptions(layout, zx.Layout.Options) orelse continue;
        const value = @field(lo, @tagName(option)) orelse continue;
        if (!isPathAncestor(ancestor.path, path)) continue;
        if (best == null or ancestor.path.len > best_len) {
            best = value;
            best_len = ancestor.path.len;
        }
    }
    return best;
}

// Signature checks with route-specific messages (see `validate.zig`).
fn validateRoute(comptime route: zx.App.Route) void {
    if (route.page) |m| validate.page(route.path, m);
    if (route.layout) |m| validate.layout(route.path, m);
    if (route.notfound) |m| validate.notfound(route.path, m);
    if (route.@"error") |m| validate.@"error"(route.path, m);
    if (route.route) |m| validate.route(route.path, m);
    if (route.proxy) |m| validate.proxy(route.path, m);
}

fn withoutStatic(opts: anytype, omit: bool) @TypeOf(opts) {
    var o = opts orelse return null;
    if (omit and @hasField(@TypeOf(o), "static")) o.static = null;
    return o;
}

/// A page's own `rendering`, else the nearest layout's at or above its path, else
/// `.default`. API routes only use their own setting.
fn resolveRendering(comptime path: []const u8, comptime route: anytype) zx.Page.Options.Rendering {
    @setEvalBranchQuota(100_000);
    if (route.page) |page| {
        if (getOptions(page, zx.Page.Options)) |o| if (o.rendering) |r| return checkRendering(path, r);
        if (inherited(.rendering, path)) |r| return checkRendering(path, r);
    }
    if (route.route) |rt| {
        if (getOptions(rt, zx.Route.Options)) |o| if (o.rendering) |r| return checkRendering(path, r);
    }
    return .default;
}

fn checkRendering(comptime path: []const u8, comptime r: zx.Page.Options.Rendering) zx.Page.Options.Rendering {
    if (r.prerender and r.dynamic) @compileError(path ++ ": rendering cannot set both `prerender` and `dynamic`");
    return r;
}

/// Whether `ancestor` is `path` or one of its parent paths, on segment boundaries.
// Ancestor `Proxy` handlers of `path` ordered root first, then `local`.
fn proxyChain(comptime path: []const u8, comptime local: ?App.ProxyHandler) []const App.ProxyHandler {
    comptime {
        @setEvalBranchQuota(100_000);
        var lens: []const usize = &.{};
        var chain: []const App.ProxyHandler = &.{};
        for (app_module.routes) |r| {
            const m = r.proxy orelse continue;
            const handler = App.proxy(m) orelse continue;
            if (!isPathAncestor(r.path, path)) continue;
            // Insert sorted by depth, keeping file order for equal paths.
            var at = lens.len;
            while (at > 0 and lens[at - 1] > r.path.len) at -= 1;
            lens = lens[0..at] ++ [_]usize{r.path.len} ++ lens[at..];
            chain = chain[0..at] ++ [_]App.ProxyHandler{handler} ++ chain[at..];
        }
        if (local) |l| chain = chain ++ [_]App.ProxyHandler{l};
        const out = chain[0..chain.len].*;
        return &out;
    }
}

fn isPathAncestor(comptime ancestor: []const u8, comptime path: []const u8) bool {
    if (std.mem.eql(u8, ancestor, "/")) return true;
    if (!std.mem.startsWith(u8, path, ancestor)) return false;
    return path.len == ancestor.len or path[ancestor.len] == '/';
}

pub const app = App{
    .routes = &server_routes,
};
