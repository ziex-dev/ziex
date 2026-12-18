const std = @import("std");
const builtin = @import("builtin");
const httpz = @import("httpz");
const app_opts = @import("app_opts");

const zx = @import("../../../../root.zig");
const constants = @import("../../constants.zig");
const App = @import("../../App.zig");
const Server = @import("../Server.zig");
const AppConfig = @import("../Config.zig");
const server_meta = @import("../../../server/Server.zig");
const Transport = @import("../../http/Transport.zig");
const Request = @import("../../http/Request.zig");
const Response = @import("../../http/Response.zig");
const CookieOptions = @import("../../http.zig").CookieOptions;
const core_handler = @import("../Router/Handler.zig");
const routing = @import("../Router/routing.zig");
const rndr = @import("../../../server/render.zig");
const PageCache = @import("../../../server/PageCache.zig");
const Devtool = @import("Devtool.zig");
const PubSub = @import("PubSub.zig");
const Pipeline = @import("Pipeline.zig");

fn onPublish(ctx: *anyopaque, message: []const u8) anyerror!void {
    const conn: *httpz.websocket.Conn = @ptrCast(@alignCast(ctx));
    try wsWrite(conn, .text, message);
}

fn wsWrite(conn: *httpz.websocket.Conn, op: httpz.websocket.OpCode, data: []const u8) !void {
    if (comptime zx.platform.os == .windows) return conn.writeFrame(op, data);
    var buf: [10]u8 = undefined;
    const head = httpz.websocket.proto.writeFrameHeader(&buf, op, data.len, false);
    try wsWriteAll(conn, &.{ head, data });
}

// httpz sockets are non-blocking and its writev drops partial progress on
// EAGAIN, so a large frame gets resent from the start and corrupts the stream.
// This resumes where the kernel stopped, waiting for the socket to drain.
fn wsWriteAll(conn: *httpz.websocket.Conn, parts: []const []const u8) !void {
    if (comptime zx.platform.os == .windows) {
        for (parts) |p| try conn.writeFramed(p);
        return;
    }
    const posix = std.posix;
    var vecs: [2]posix.iovec_const = undefined;
    std.debug.assert(parts.len <= vecs.len);
    var n_vecs: usize = 0;
    for (parts) |p| {
        if (p.len == 0) continue;
        vecs[n_vecs] = .{ .base = p.ptr, .len = p.len };
        n_vecs += 1;
    }

    const io = conn.io;
    conn.lock.lockUncancelable(io);
    defer conn.lock.unlock(io);

    const fd = conn.stream.socket.handle;
    var i: usize = 0;
    while (i < n_vecs) {
        if (conn.isClosed()) return error.Closed;
        const rc = posix.system.writev(fd, vecs[i..n_vecs].ptr, @intCast(n_vecs - i));
        switch (posix.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => {
                var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
                if (try posix.poll(&fds, 30_000) == 0) return error.Timeout;
                continue;
            },
            .PIPE => return error.BrokenPipe,
            .CONNRESET => return error.ConnectionResetByPeer,
            else => return error.Unexpected,
        }
        var n: usize = @intCast(rc);
        while (i < n_vecs and n >= vecs[i].len) {
            n -= vecs[i].len;
            i += 1;
        }
        if (i < n_vecs) {
            vecs[i].base += n;
            vecs[i].len -= n;
        }
    }
}

pub const token = "ziex/httpz";

const Allocator = std.mem.Allocator;
const Component = zx.Component;
const Socket = zx.websocket.Socket;
const ServerApp = server_meta.App;
const server_app = server_meta.app;
const log = std.log.scoped(.app);

/// httpz ↔ std.http conversions.
const conv = struct {
    fn method(m: httpz.Method) std.http.Method {
        return switch (m) {
            .GET => .GET,
            .HEAD => .HEAD,
            .POST => .POST,
            .PUT => .PUT,
            .DELETE => .DELETE,
            .CONNECT => .CONNECT,
            .OPTIONS => .OPTIONS,
            .PATCH => .PATCH,
            .OTHER => .CONNECT,
        };
    }

    fn protocol(p: httpz.Protocol) std.http.Version {
        return switch (p) {
            .HTTP10 => .@"HTTP/1.0",
            .HTTP11 => .@"HTTP/1.1",
        };
    }

    fn mime(ct: ?httpz.ContentType) ?[]const u8 {
        return if (ct) |c| switch (c) {
            .BINARY => "application/octet-stream",
            .CSS => "text/css",
            .CSV => "text/csv",
            .EOT => "application/vnd.ms-fontobject",
            .EVENTS => "text/event-stream",
            .GIF => "image/gif",
            .GZ => "application/gzip",
            .HTML => "text/html",
            .ICO => "image/vnd.microsoft.icon",
            .JPG => "image/jpeg",
            .JS => "text/javascript",
            .JSON => "application/json",
            .OTF => "font/otf",
            .PDF => "application/pdf",
            .PNG => "image/png",
            .SVG => "image/svg+xml",
            .TAR => "application/x-tar",
            .TEXT => "text/plain",
            .TTF => "font/ttf",
            .WASM => "application/wasm",
            .WEBP => "image/webp",
            .WOFF => "font/woff",
            .WOFF2 => "font/woff2",
            .XML => "text/xml",
            .UNKNOWN => null,
        } else null;
    }
};
// --- Request/response pair --- //
pub const Exchange = struct {
    req: *httpz.Request,
    res: *httpz.Response,

    pub fn http(self: *Exchange) Transport {
        return .{ .userdata = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = Transport.VTable{
        .reqText = &reqText,
        .reqHeaderGet = &reqHeaderGet,
        .reqHeaderHas = &reqHeaderHas,
        .reqParam = &reqParam,
        .reqQueryGet = &reqQueryGet,
        .reqQueryHas = &reqQueryHas,
        .reqFieldGet = &reqFieldGet,
        .reqFieldHas = &reqFieldHas,
        .reqPartGet = &reqPartGet,
        .reqPartHas = &reqPartHas,
        .reqPartGetAll = &reqPartGetAll,
        .resSetStatus = &resSetStatus,
        .resGetStatus = &resGetStatus,
        .resSetBody = &resSetBody,
        .resHeaderGet = &resHeaderGet,
        .resHeaderSet = &resHeaderSet,
        .resHeaderAppend = &resHeaderAppend,
        .resWriter = &resWriter,
        .resWrite = &resWrite,
        .resSetCookie = &resSetCookie,
        // WebSocket ops are not available on the plain request/response backend.
        .wsUpgrade = Transport.failing_vtable.wsUpgrade,
        .wsSend = Transport.failing_vtable.wsSend,
        .wsRead = Transport.failing_vtable.wsRead,
        .wsClose = Transport.failing_vtable.wsClose,
        .wsSubscribe = Transport.failing_vtable.wsSubscribe,
        .wsUnsubscribe = Transport.failing_vtable.wsUnsubscribe,
        .wsPublish = Transport.failing_vtable.wsPublish,
        .wsIsSubscribed = Transport.failing_vtable.wsIsSubscribed,
        .wsSetPublishToSelf = Transport.failing_vtable.wsSetPublishToSelf,
    };

    fn ctx(userdata: ?*anyopaque) *Exchange {
        return @ptrCast(@alignCast(userdata.?));
    }

    // --- request --- //

    fn reqText(userdata: ?*anyopaque) ?[]const u8 {
        return ctx(userdata).req.body();
    }

    fn reqHeaderGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
        return ctx(userdata).req.headers.get(name);
    }

    fn reqHeaderHas(userdata: ?*anyopaque, name: []const u8) bool {
        return ctx(userdata).req.headers.has(name);
    }

    fn reqParam(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
        return ctx(userdata).req.param(name);
    }

    fn reqQueryGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
        const query = ctx(userdata).req.query() catch return null;
        return query.get(name);
    }

    fn reqQueryHas(userdata: ?*anyopaque, name: []const u8) bool {
        const query = ctx(userdata).req.query() catch return false;
        return query.has(name);
    }

    fn reqFieldGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
        if (ctx(userdata).req.formData()) |fd| {
            return fd.get(name);
        } else |_| {}
        return null;
    }

    fn reqFieldHas(userdata: ?*anyopaque, name: []const u8) bool {
        if (ctx(userdata).req.formData()) |fd| {
            return fd.has(name);
        } else |_| {}
        return false;
    }

    fn reqPartGet(userdata: ?*anyopaque, name: []const u8) ?zx.http.Form.Part {
        if (ctx(userdata).req.multiFormData()) |mfd| {
            if (mfd.get(name)) |entry| {
                return .{ .data = entry.value, .filename = entry.filename };
            }
        } else |_| {}
        return null;
    }

    fn reqPartHas(userdata: ?*anyopaque, name: []const u8) bool {
        if (ctx(userdata).req.multiFormData()) |mfd| {
            return mfd.has(name);
        } else |_| {}
        return false;
    }

    fn reqPartGetAll(userdata: ?*anyopaque, name: []const u8, allocator: std.mem.Allocator) ?[]const zx.http.Form.Part {
        const mfd = ctx(userdata).req.multiFormData() catch return null;
        if (mfd.get(name)) |entry| {
            const result = allocator.alloc(zx.http.Form.Part, 1) catch return null;
            result[0] = .{ .data = entry.value, .filename = entry.filename };
            return result;
        }
        return null;
    }

    // --- response --- //

    fn resSetStatus(userdata: ?*anyopaque, code: u16) void {
        ctx(userdata).res.status = code;
    }

    fn resGetStatus(userdata: ?*anyopaque) u16 {
        return ctx(userdata).res.status;
    }

    fn resSetBody(userdata: ?*anyopaque, content: []const u8) void {
        ctx(userdata).res.body = content;
    }

    fn resHeaderGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
        return ctx(userdata).res.headers.get(name);
    }

    fn resHeaderSet(userdata: ?*anyopaque, name: []const u8, value: []const u8) void {
        // httpz only appends; replace an existing value so `set` matches the other backends.
        const headers = &ctx(userdata).res.headers;
        for (headers.keys[0..headers.len], 0..) |key, i| {
            if (std.ascii.eqlIgnoreCase(key, name)) {
                headers.values[i] = value;
                return;
            }
        }
        ctx(userdata).res.header(name, value);
    }

    fn resHeaderAppend(userdata: ?*anyopaque, name: []const u8, value: []const u8) void {
        ctx(userdata).res.headers.add(name, value);
    }

    fn resWriter(userdata: ?*anyopaque) ?*std.Io.Writer {
        return ctx(userdata).res.writer();
    }

    fn resWrite(userdata: ?*anyopaque, data: []const u8) anyerror!void {
        try ctx(userdata).res.chunk(data);
    }

    fn resSetCookie(userdata: ?*anyopaque, name: []const u8, value: []const u8, opts: CookieOptions) anyerror!void {
        const res = ctx(userdata).res;
        const httpz_opts: httpz.response.CookieOpts = .{
            .path = opts.path,
            .domain = opts.domain,
            .max_age = opts.maxAgeSeconds(),
            .secure = opts.secure,
            .http_only = opts.http_only,
            .partitioned = opts.partitioned,
            .same_site = if (opts.same_site) |ss| switch (ss) {
                .lax => .lax,
                .strict => .strict,
                .none => .none,
            } else null,
        };
        try res.setCookie(name, value, httpz_opts);
    }
};

// --- Facade construction --- //

/// Build an abstract `Request` backed by the given httpz request/response pair.
const span_key = "zx.span";

// The `http.server` span `dispatch` started for `req`, while it is recording.
fn requestSpan(req: *httpz.Request) ?*zx.Telemetry.Span {
    const ptr = req.middlewares.get(span_key) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn createRequest(ctx: *Exchange) Request {
    const inner = ctx.req;
    var request: Request = .init(.{
        .url = inner.url.raw,
        .method = conv.method(inner.method),
        .method_name = inner.method_string,
        .pathname = inner.url.path,
        .referrer = inner.headers.get("referer") orelse "",
        .search = inner.url.query,
        .version = conv.protocol(inner.protocol),
        .arena = inner.arena,
        .cookie_header = inner.headers.get("cookie") orelse "",
        .transport = ctx.http(),
    });
    if (requestSpan(inner)) |span| request.trace = span.trace();
    return request;
}

/// Build an abstract `Response` backed by the given httpz request/response pair.
pub fn createResponse(ctx: *Exchange, arena: std.mem.Allocator) Response {
    if (!ctx.res.headers.has("Server")) {
        ctx.res.header("Server", token);
    }
    return .init(.{
        .arena = arena,
        .transport = ctx.http(),
    });
}

// --- WebSocket: pre-upgrade --- //

pub const UpgradeBackend = struct {
    req: *httpz.Request,
    res: *httpz.Response,
    allocator: std.mem.Allocator,
    upgraded: bool = false,
    upgrade_data: ?[]const u8 = null,

    pub fn socket(self: *UpgradeBackend) Socket {
        return .{ .transport = .{ .userdata = @ptrCast(self), .vtable = &vtable }, .attached = true };
    }

    const vtable = blk: {
        var vt = Transport.failing_vtable;
        vt.wsUpgrade = &wsUpgrade;
        break :blk vt;
    };

    fn ctx(userdata: ?*anyopaque) *UpgradeBackend {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn wsUpgrade(userdata: ?*anyopaque, data: ?[]const u8) anyerror!void {
        const self = ctx(userdata);
        self.upgraded = true;
        if (data) |bytes| {
            // Outlives the request's arena: it lasts as long as the WebSocket.
            self.upgrade_data = try self.allocator.dupe(u8, bytes);
        }
    }
};

// --- Native httpz server --- //

pub fn Backend(comptime H: type) type {
    const Ctx = switch (@typeInfo(H)) {
        .@"struct" => H,
        .pointer => |ptr| ptr.child,
        .void => void,
        else => @compileError("Server app context must be a struct, pointer to struct, or void, got: " ++ @tagName(@typeInfo(H))),
    };

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        meta: ServerApp,
        handler: HandlerType,
        inner: httpz.Server(*HandlerType),
        config: AppConfig,
        app_ctx: H,
        io: std.Io,
        /// Dev proxy bind port (`ZIEX_INNER_PORT`), parsed from process Init.
        inner_port: ?u16 = null,
        /// User-facing port (`ZIEX_OUTER_PORT`), parsed from process Init.
        outer_port: ?u16 = null,

        listening: bool = false,

        const HandlerType = Handler(Ctx);

        pub fn init(io: std.Io, allocator: std.mem.Allocator, config: AppConfig, app_ctx: H, inita: anytype) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            self.allocator = allocator;
            self.meta = server_app;
            self.app_ctx = app_ctx;
            self.io = io;
            self.listening = false;
            self.inner_port = Pipeline.net.port(allocator, inita, .inner);
            self.outer_port = Pipeline.net.port(allocator, inita, .outer);

            // Get pointer to app context for handler initialization
            // When H is void, pass undefined; when H is pointer, use directly; when H is value, get pointer from self
            const app_ctx_ptr: *Ctx = if (H == void)
                undefined
            else if (@typeInfo(H) == .pointer)
                app_ctx
            else
                &self.app_ctx;

            self.config = config;
            self.handler = try HandlerType.init(self.io, allocator, &self.meta, config, app_ctx_ptr);
            errdefer self.handler.deinit();
            self.inner = try httpz.Server(*HandlerType).init(self.io, allocator, mapStruct(httpz.Config, config.server), &self.handler);

            // -- Routing -- //
            var router = try self.inner.router(.{});

            // Static assets
            router.get("/assets/*", HandlerType.static, .{});
            router.head("/assets/*", HandlerType.static, .{});
            router.get("/*", HandlerType.static, .{});
            router.head("/*", HandlerType.static, .{});

            // Routes
            inline for (server_app.routes) |*route| {
                // Check if this is an API-only route (no page)
                const is_api_only = route.page == null;

                if (!is_api_only) {
                    // Page routes
                    var method_found = false;
                    var get_method_found = false;
                    if (route.page_opts) |pg_opts| {
                        inline for (pg_opts.methods) |method| {
                            method_found = true;
                            switch (method) {
                                .GET => {
                                    get_method_found = true;
                                    router.get(route.path, HandlerType.page, .{ .data = route });
                                },
                                .POST => router.post(route.path, HandlerType.page, .{ .data = route }),
                                .PUT => router.put(route.path, HandlerType.page, .{ .data = route }),
                                .DELETE => router.delete(route.path, HandlerType.page, .{ .data = route }),
                                .PATCH => router.patch(route.path, HandlerType.page, .{ .data = route }),
                                .OPTIONS => router.options(route.path, HandlerType.page, .{ .data = route }),
                                .HEAD => router.head(route.path, HandlerType.page, .{ .data = route }),
                                .CONNECT => router.connect(route.path, HandlerType.page, .{ .data = route }),
                                .TRACE => router.trace(route.path, HandlerType.page, .{ .data = route }),
                                .ALL => router.all(route.path, HandlerType.page, .{ .data = route }),
                            }
                        }
                    }

                    if (!method_found or !get_method_found) {
                        router.get(route.path, HandlerType.page, .{ .data = route });
                    }
                }

                // API routes
                if (route.route) |handlers| {
                    if (handlers.get) |_| router.get(route.path, HandlerType.page, .{ .data = route });
                    if (handlers.post) |_| router.post(route.path, HandlerType.page, .{ .data = route });
                    if (handlers.put) |_| router.put(route.path, HandlerType.page, .{ .data = route });
                    if (handlers.delete) |_| router.delete(route.path, HandlerType.page, .{ .data = route });
                    if (handlers.patch) |_| router.patch(route.path, HandlerType.page, .{ .data = route });
                    if (handlers.head) |_| router.head(route.path, HandlerType.page, .{ .data = route });
                    if (handlers.options) |_| router.options(route.path, HandlerType.page, .{ .data = route });

                    if (handlers.handler) |_| {
                        if (handlers.get == null and is_api_only) router.get(route.path, HandlerType.page, .{ .data = route });
                        if (handlers.post == null) router.post(route.path, HandlerType.page, .{ .data = route });
                        if (handlers.put == null) router.put(route.path, HandlerType.page, .{ .data = route });
                        if (handlers.delete == null) router.delete(route.path, HandlerType.page, .{ .data = route });
                        if (handlers.patch == null) router.patch(route.path, HandlerType.page, .{ .data = route });
                        if (handlers.head == null) router.head(route.path, HandlerType.page, .{ .data = route });
                        if (handlers.options == null) router.options(route.path, HandlerType.page, .{ .data = route });
                    }

                    if (handlers.custom_methods) |custom_methods| {
                        inline for (custom_methods) |custom| {
                            router.method(custom.method, route.path, HandlerType.page, .{ .data = route });
                        }
                    }
                }
            }

            self.applyServerDefaults();

            return self;
        }

        pub fn deinit(self: *Self) void {
            const allocator = self.allocator;

            if (self.listening) {
                self.inner.stop();
                self.listening = false;
            }
            self.inner.deinit();
            self.handler.deinit();
            allocator.destroy(self);
        }

        pub fn stop(self: *Self) void {
            if (self.listening) {
                self.inner.stop();
                self.listening = false;
            }
        }

        pub fn start(self: *Self) !void {
            if (self.listening) return;
            self.listening = true;

            // When running under the dev proxy, bind to the inner port on
            // loopback only - the proxy owns the user-facing port.
            if (self.inner_port) |inner_port| {
                setServerAddress(&self.inner.config, "127.0.0.1", inner_port);
            }

            self.inner.listen() catch |err| {
                self.listening = false;

                switch (err) {
                    error.AddressInUse => {
                        // Dev port fallback lives in DevServer (outer proxy).
                        // The app binary must stay on ZIEX_INNER_PORT when proxied.
                        const port = serverPort(&self.inner.config).?;
                        self.infoWithCrossedOutPort(port);
                        Pipeline.net.busy(port);
                        return err;
                    },
                    else => return err,
                }
            };
        }

        /// Print the server info to the console
        /// Ziex - v{version} | http://localhost:{port}
        pub fn info(self: *Self) void {
            const display_port: u16 = self.outer_port orelse serverPort(&self.inner.config).?;
            Pipeline.net.banner(display_port, "");
        }

        pub fn server(self: *Self) Server {
            return .{ .userdata = self, .vtable = &vtable };
        }

        const vtable = Server.bind(Self);

        /// Print the info line with the address/port part crossed out
        fn infoWithCrossedOutPort(_: *Self, port: u16) void {
            const c = Pipeline.colors;
            std.debug.print(
                "{s}\r{s}Ziex{s} {s}- v{s}{s} {s} | {s}http://localhost:{d}{s}\n",
                .{
                    c.move_up,
                    c.bold,
                    c.reset,
                    c.dim,
                    zx.info.version,
                    c.reset,
                    c.dim,
                    c.strikethrough,
                    port,
                    c.reset,
                },
            );
        }

        fn applyServerDefaults(self: *Self) void {
            const port = serverPort(&self.inner.config) orelse app_opts.server_port orelse Pipeline.defaults.port;
            const address = self.config.server.address orelse app_opts.server_address orelse Pipeline.defaults.address;

            setServerAddress(&self.inner.config, address, port);
            // Config already carries ziex form defaults; keep httpz in sync if
            // an older mapped null somehow remains.
            if (self.inner.config.request.max_form_count == null) {
                self.inner.config.request.max_form_count = constants.default_max_form_count;
            }
            if (self.inner.config.request.max_multiform_count == null) {
                self.inner.config.request.max_multiform_count = constants.default_max_multiform_count;
            }
        }
    };
}

/// Comptime-map any struct into a target struct type by matching field names.
/// Used to convert our AppConfig.Server into httpz.Config without manually
/// listing each field. Only fields present in both are copied; nested structs
/// recurse. This keeps AppConfig decoupled from httpz (so wasm/wasi builds work).
pub fn mapStruct(comptime T: type, src: anytype) T {
    var out: T = .{};
    const S = @TypeOf(src);
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, field_type| {
        if (comptime T == httpz.Config and std.mem.eql(u8, field_name, "address")) {
            // handled after the loop because our app config stores host/port
            // separately while httpz expects a tagged union
        } else if (@hasField(S, field_name)) {
            const sv = @field(src, field_name);
            if (comptime @TypeOf(sv) == ?std.Io.Duration) {
                // httpz takes whole seconds.
                @field(out, field_name) = if (sv) |d| std.math.lossyCast(@typeInfo(field_type).optional.child, @max(0, d.toSeconds())) else null;
            } else switch (@typeInfo(field_type)) {
                .@"struct" => @field(out, field_name) = mapStruct(field_type, sv),
                else => @field(out, field_name) = sv,
            }
        }
    }
    if (comptime T == httpz.Config) out.address = mapServerAddress(src);
    return out;
}

fn mapServerAddress(src: AppConfig.Server) httpz.Config.Address {
    if (src.unix_path) |unix_path| return .{ .unix = unix_path };
    const port = src.port orelse Pipeline.defaults.port;
    const address = src.address orelse Pipeline.defaults.address;

    if (std.mem.eql(u8, address, "localhost")) return httpz.Config.Address.localhost(port);
    if (std.mem.eql(u8, address, "0.0.0.0")) return httpz.Config.Address.all(port);

    return .{ .ip = std.Io.net.IpAddress.parse(address, port) catch .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } } };
}

fn serverPort(config: *const httpz.Config) ?u16 {
    return switch (config.address) {
        .ip => |ip| ip.getPort(),
        .unix => null,
    };
}

fn setServerAddress(config: *httpz.Config, address: []const u8, port: u16) void {
    config.address = if (std.mem.eql(u8, address, "localhost"))
        httpz.Config.Address.localhost(port)
    else if (std.mem.eql(u8, address, "0.0.0.0"))
        httpz.Config.Address.all(port)
    else
        .{ .ip = std.Io.net.IpAddress.parse(address, port) catch .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } } };
}

// --- Shared native server request handler --- //

/// Converts transport-specific (httpz) types to abstract Request/Response,
/// then runs cache / Router / render / static / WebSocket orchestration.
fn Handler(comptime Ctx: type) type {
    const is_dev = App.mode == .dev;
    const is_static = App.mode == .static;
    const feat_cache = app_opts.feat_cache_server;

    return struct {
        const Self = @This();

        meta: *ServerApp,
        config: AppConfig,
        page_cache: if (feat_cache) PageCache else void,
        allocator: std.mem.Allocator,
        app_ctx: *Ctx,
        io: std.Io,

        pub fn init(io: std.Io, allocator: std.mem.Allocator, meta: *ServerApp, config: AppConfig, app_ctx: *Ctx) !Self {
            const cache_config = config.cache;

            return Self{
                .meta = meta,
                .config = config,
                .allocator = allocator,
                .page_cache = if (feat_cache) try PageCache.initMem(io, allocator, cache_config) else {},
                .app_ctx = app_ctx,
                .io = io,
            };
        }

        pub fn deinit(self: *Self) void {
            if (feat_cache) self.page_cache.deinit();
        }

        pub fn dispatch(self: *Self, action: httpz.Action(*Self), req: *httpz.Request, res: *httpz.Response) !void {
            const is_devtool_req = (comptime is_dev) and req.header("x-zx-devtool") != null;
            const tracer = if (is_devtool_req) zx.Telemetry.Trace.none else zx.telemetry.trace(self.io);
            var span = tracer.start("http.server", .server);
            span.set("http.request.method", @tagName(req.method));
            span.set("url.path", req.url.path);
            // httpz runs `action` without us; the request carries the span to it.
            if (span.recording()) req.middlewares.put(span_key, @ptrCast(&span)) catch {};
            defer _ = req.middlewares.remove(span_key);
            if (comptime is_dev) if (Devtool.serverTiming(req.arena, &span)) |v| res.header("Server-Timing", v);

            // Try cache first, execute action on miss
            // Note: Middlewares are handled by httpz before this dispatch is called
            var hctx = Exchange{ .req = req, .res = res };
            const abstract_req = createRequest(&hctx);
            const abstract_res = createResponse(&hctx, req.arena);

            const cache_status = if (feat_cache and !is_devtool_req) self.page_cache.tryServe(abstract_req, abstract_res) else PageCache.Status.disabled;
            if (cache_status != .hit) {
                try action(self, req, res);
                if (cache_status == .miss) {
                    const buffered = res.buffer.writer.buffered();
                    const body = if (buffered.len > 0) buffered else res.body;
                    self.page_cache.store(abstract_req, abstract_res, .{
                        .status = res.status,
                        .body = body,
                        .content_type = conv.mime(res.content_type),
                    });
                }
            }

            span.set("http.response.status_code", res.status);
            span.set("zx.cache.status", cache_status);
            span.end();
        }

        pub fn notFound(self: *Self, req: *httpz.Request, res: *httpz.Response) !void {
            var hctx = Exchange{ .req = req, .res = res };
            const abstract_req = createRequest(&hctx);
            const abstract_res = createResponse(&hctx, req.arena);
            const http = hctx.http();
            const path = req.url.path;

            const matched_route: ?*const ServerApp.Route = if (req.route_data) |rd|
                @ptrCast(@alignCast(rd))
            else
                zx.Router.findRoute(path, .{ .match = .exact });

            const NotFound = struct {
                http: zx.http.Transport,
                path: []const u8,
                req: zx.server.Request,
                res: zx.server.Response,
                arena: std.mem.Allocator,
                io: std.Io,
                app_ctx: ?*anyopaque,
                route: ?*const ServerApp.Route,
                component: ?Component = null,

                fn call(ptr: *anyopaque, _: *zx.Proxy) void {
                    const nf: *@This() = @ptrCast(@alignCast(ptr));
                    nf.component = core_handler.prepareNotFound(nf.http, nf.path, nf.req, nf.res, nf.arena, nf.io, nf.app_ctx, nf.route);
                }
            };
            var nf: NotFound = .{ .http = http, .path = path, .req = abstract_req, .res = abstract_res, .arena = req.arena, .io = self.io, .app_ctx = @ptrCast(self.app_ctx), .route = matched_route };
            const proxy_result = core_handler.executeNotFoundProxy(path, .{ .userdata = &nf, .call = &NotFound.call }, abstract_req, abstract_res, req.arena, self.io);
            if (requestSpan(req)) |s| s.set("zx.proxy", Pipeline.proxyOf(proxy_result));

            if (proxy_result.err) |err| {
                const component = core_handler.prepareError(http, path, abstract_req, abstract_res, req.arena, self.io, @ptrCast(self.app_ctx), err);
                return self.emitHtmlOrPlain(req, res, component);
            }
            if (proxy_result.aborted) return;
            try self.emitHtmlOrPlain(req, res, nf.component);
        }

        pub fn uncaughtError(self: *Self, req: *httpz.Request, res: *httpz.Response, err: anyerror) void {
            var hctx = Exchange{ .req = req, .res = res };
            const abstract_req = createRequest(&hctx);
            const abstract_res = createResponse(&hctx, req.arena);
            const http = hctx.http();

            const component = core_handler.prepareError(http, req.url.path, abstract_req, abstract_res, req.arena, self.io, @ptrCast(self.app_ctx), err);
            self.emitHtmlOrPlain(req, res, component) catch {
                res.body = "500 Internal Server Error";
            };
        }

        fn emitHtmlOrPlain(self: *Self, _: *httpz.Request, res: *httpz.Response, component: ?Component) !void {
            if (component) |cmp| {
                var page_component = cmp;

                res.clearWriter();
                const writer = res.writer();
                core_handler.renderHtmlDocument(self.io, writer, &page_component, app_opts.app_base_path) catch {
                    if (res.body.len == 0) {
                        res.body = if (res.status == 404) "404 Not Found" else "500 Internal Server Error";
                    }
                };
                res.content_type = .HTML;
            } else {
                res.content_type = .HTML;
                // prepare* already set res.body via Transport.resSetBody
            }
        }

        pub fn page(self: *Self, req: *httpz.Request, res: *httpz.Response) !void {
            const allocator = self.allocator;

            if (comptime is_dev) {
                if (try self.devtool(req, res)) return;
            }

            // Static-only early outs
            if (comptime is_static) {
                if (req.header("x-zx-static-notfound")) |_| {
                    return self.notFound(req, res);
                }
                if (req.route_data) |rd| {
                    const route: *const ServerApp.Route = @ptrCast(@alignCast(rd));
                    if (req.header("x-zx-static-data")) |_| {
                        if (try route.resolveStaticParams(req.arena, self.io)) |params| {
                            try std.zon.stringify.serialize(params, .{ .whitespace = true }, res.writer());
                        }
                        return;
                    }

                    if (route.skipsStatic(req.header("x-zx-prerendered-only") != null)) {
                        res.header("x-zx-dynamic", "true");
                        try std.zon.stringify.serialize(.{ .dynamic = true }, .{ .whitespace = true }, res.writer());
                        return;
                    }
                }
            }

            var hctx = Exchange{ .req = req, .res = res };
            const abstract_req = createRequest(&hctx);
            const abstract_res = createResponse(&hctx, req.arena);
            const http = hctx.http();

            const route: ?*const ServerApp.Route = if (req.route_data) |rd|
                @ptrCast(@alignCast(rd))
            else
                null;

            var upgrade_ctx = UpgradeBackend{
                .allocator = allocator,
                .req = req,
                .res = res,
            };
            var use_socket = false;
            const socket: zx.websocket.Socket = blk: {
                if (route) |r| {
                    if (r.route) |handlers| {
                        if (handlers.socket != null) {
                            use_socket = true;
                            break :blk upgrade_ctx.socket();
                        }
                    }
                }
                break :blk .{};
            };

            const result = try zx.Router.handle(.{ .is_dev = is_dev }, .{
                .http = http,
                .request = abstract_req,
                .response = abstract_res,
                .pathname = req.url.path,
                .method = abstract_req.method,
                .allocator = allocator,
                .arena = req.arena,
                .io = self.io,
                .base_path = app_opts.app_base_path,
                .app_ctx = @ptrCast(self.app_ctx),
                .socket = socket,
            });
            if (requestSpan(req)) |s| s.set("zx.proxy", Pipeline.proxyOf(result.proxy));

            switch (result.outcome) {
                .response_ready => {},
                .component => |c| {
                    var page_component = c.component;

                    if (comptime is_dev) {
                        if (Devtool.isComponentsMode(req.header(Devtool.header_mode))) {
                            res.content_type = .JSON;
                            try Devtool.writeComponents(page_component, Devtool.componentOptions(http, self.io), res.writer());
                            return;
                        }
                    }

                    if (c.streaming) {
                        try self.renderStreaming(res, &page_component, req.arena);
                    } else {
                        const writer = &res.buffer.writer;
                        core_handler.renderHtmlDocument(self.io, writer, &page_component, app_opts.app_base_path) catch |err| switch (err) {
                            error.NotFound => return self.notFound(req, res),
                            else => {
                                log.err("rendering page: {}", .{err});
                                return self.uncaughtError(req, res, err);
                            },
                        };
                    }
                    res.content_type = .HTML;
                },
                .ws_upgraded => {
                    if (use_socket and upgrade_ctx.upgraded) {
                        if (route) |r| {
                            if (r.route) |handlers| {
                                const ws_ctx = WebsocketContext{
                                    .socket_handler = handlers.socket,
                                    .socket_open_handler = handlers.socket_open,
                                    .socket_close_handler = handlers.socket_close,
                                    .allocator = allocator,
                                    .io = self.io,
                                    .upgrade_data = upgrade_ctx.upgrade_data,
                                };
                                if (try httpz.upgradeWebsocket(WebsocketHandler, req, res, ws_ctx) == false) {
                                    if (upgrade_ctx.upgrade_data) |data| allocator.free(data);
                                    res.status = 400;
                                    res.body = "Invalid WebSocket handshake";
                                }
                            }
                        }
                    }
                },
                .not_found => |nf| {
                    try self.emitHtmlOrPlain(req, res, nf.component);
                },
            }
        }

        /// Returns true when the request was fully handled.
        fn devtool(self: *Self, req: *httpz.Request, res: *httpz.Response) !bool {
            const action = Devtool.early(req.header(Devtool.header_mode), req.method == .OPTIONS);
            if (action == .none) return false;
            inline for (Devtool.cors) |pair| {
                res.header(pair[0], pair[1]);
            }

            switch (action) {
                .none => unreachable,
                .empty => {
                    res.status = 200;
                    return true;
                },
                .meta => {
                    res.content_type = .JSON;
                    try Devtool.writeMeta(req.arena, self.meta, self.config.server, res.writer());
                    return true;
                },
                .info => {
                    res.content_type = .JSON;
                    try Devtool.writeInfo(req.arena, self.meta, self.config.server, res.writer());
                    return true;
                },
                .telemetry => {
                    const result = try Devtool.telemetry(req.arena, self.io, req.header(Devtool.header_trace), Devtool.since(req.header(Devtool.header_since)));
                    res.header(Devtool.header_offset, try req.arena.print("{d}", .{result.offset}));
                    res.content_type = .JSON;
                    try res.writer().writeAll(result.body);
                    return true;
                },
                .continue_render => return false,
            }
        }

        /// Render a page with streaming SSR support
        /// Sends the initial shell immediately, then streams async components as they complete
        fn renderStreaming(self: *Self, res: *httpz.Response, page_component: *Component, arena: std.mem.Allocator) !void {
            var shell_writer = std.Io.Writer.Allocating.init(arena);
            const async_components = rndr.stream(page_component.*, arena, &shell_writer.writer, .{ .base_path = app_opts.app_base_path, .io = self.io }) catch |err| {
                log.err("streaming page: {}", .{err});
                return err;
            };

            res.chunk("<!DOCTYPE html>\n") catch |err| {
                log.err("sending DOCTYPE: {}", .{err});
                return err;
            };
            res.chunk(shell_writer.written()) catch |err| {
                log.err("sending shell: {}", .{err});
                return err;
            };

            if (async_components.len > 0) {
                res.chunk(Pipeline.ssr_bootstrap) catch |err| {
                    log.err("sending bootstrap script: {}", .{err});
                    return err;
                };
                Pipeline.streamAsync(self.io, self.allocator, async_components, res, chunk);
            }
        }

        fn chunk(res: *httpz.Response, bytes: []const u8) anyerror!void {
            return res.chunk(bytes);
        }

        pub fn static(self: *Self, req: *httpz.Request, res: *httpz.Response) !void {
            const staticdir = self.config.staticdir orelse Pipeline.defaults.staticdir;
            const file = Pipeline.Static.serve(self.io, res.arena, staticdir, .{
                .method = conv.method(req.method),
                .path = req.url.path,
                .accept_encoding = req.header("accept-encoding"),
                .if_none_match = req.header("if-none-match"),
                .if_modified_since = req.header("if-modified-since"),
                .range = req.header("range"),
                .if_range = req.header("if-range"),
            }) catch |err| {
                return self.uncaughtError(req, res, err);
            } orelse return self.notFound(req, res);
            defer file.deinit(self.io);

            res.status = @backingInt(file.status);
            for (file.headers) |h| res.header(h.name, h.value);
            switch (file.body) {
                .bytes => |b| res.body = b,
                // HEAD and 304 declare a length but send nothing.
                .none => res.header("Content-Length", try res.arena.print("{d}", .{file.length})),
                // Streamed past httpz's buffered body, as `res.chunk` does.
                .file => {
                    res.header("Content-Length", try res.arena.print("{d}", .{file.length}));
                    try res.writeHeader();
                    var w = ConnWriter{ .conn = res.conn, .interface = .{ .buffer = try res.arena.alloc(u8, 16 * 1024), .vtable = &.{ .drain = ConnWriter.drain } } };
                    try file.write(self.io, &w.interface);
                    try w.interface.flush();
                    res.written = true;
                },
            }
        }

        const ConnWriter = struct {
            conn: @FieldType(httpz.Response, "conn"),
            interface: std.Io.Writer,

            fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
                const self: *ConnWriter = @alignCast(@fieldParentPtr("interface", w));
                self.conn.writeAll(w.buffered()) catch return error.WriteFailed;
                w.end = 0;
                var n: usize = 0;
                for (data[0 .. data.len - 1]) |bytes| {
                    self.conn.writeAll(bytes) catch return error.WriteFailed;
                    n += bytes.len;
                }
                const pattern = data[data.len - 1];
                for (0..splat) |_| {
                    self.conn.writeAll(pattern) catch return error.WriteFailed;
                    n += pattern.len;
                }
                return n;
            }
        };

        /// Context passed when upgrading to WebSocket
        /// Contains the socket handler functions and allocator
        pub const WebsocketContext = struct {
            socket_handler: ?ServerApp.SocketHandler = null,
            socket_open_handler: ?ServerApp.SocketOpenHandler = null,
            socket_close_handler: ?ServerApp.SocketCloseHandler = null,
            allocator: std.mem.Allocator,
            io: std.Io = .failing,
            /// Copied user data bytes passed during upgrade
            upgrade_data: ?[]const u8 = null,
        };

        pub const WebsocketHandler = struct {
            conn: *httpz.websocket.Conn,
            socket_handler: ?ServerApp.SocketHandler,
            socket_open_handler: ?ServerApp.SocketOpenHandler,
            socket_close_handler: ?ServerApp.SocketCloseHandler,
            ws_allocator: std.mem.Allocator,
            io: std.Io,
            upgrade_data: ?[]const u8,
            /// Subscriber data for pub/sub (stored directly on connection)
            subscriber: PubSub.Subscriber,

            pub fn init(conn: *httpz.websocket.Conn, ctx: WebsocketContext) !WebsocketHandler {
                return .{
                    .conn = conn,
                    .socket_handler = ctx.socket_handler,
                    .socket_open_handler = ctx.socket_open_handler,
                    .socket_close_handler = ctx.socket_close_handler,
                    .ws_allocator = ctx.allocator,
                    .io = ctx.io,
                    .upgrade_data = ctx.upgrade_data,
                    .subscriber = try PubSub.Subscriber.init(ctx.allocator, ctx.io, conn, onPublish),
                };
            }

            /// Called after the WebSocket connection is established
            pub fn afterInit(self: *WebsocketHandler) !void {
                if (self.socket_open_handler) |handler| {
                    var arena_instance = std.heap.ArenaAllocator.init(self.ws_allocator);
                    defer arena_instance.deinit();
                    const socket = self.createSocket();
                    handler(socket, self.upgrade_data, self.ws_allocator, arena_instance.allocator(), self.io) catch |err| {
                        log.err("SocketOpen handler error: {}", .{err});
                    };
                }
            }

            /// Called when a text or binary message is received from the client
            pub fn clientMessage(self: *WebsocketHandler, _: Allocator, data: []const u8, message_type: httpz.websocket.MessageTextType) !void {
                const message: zx.websocket.Message = switch (message_type) {
                    .text => .{ .text = data },
                    .binary => .{ .binary = data },
                };

                if (self.socket_handler) |handler| {
                    var arena_instance = std.heap.ArenaAllocator.init(self.ws_allocator);
                    defer arena_instance.deinit();
                    const socket = self.createSocket();
                    handler(socket, message, self.upgrade_data, self.ws_allocator, arena_instance.allocator(), self.io) catch |err| {
                        log.err("Socket handler error: {}", .{err});
                    };
                } else {
                    // Default echo behavior when no handler defined
                    try self.conn.write(data);
                }
            }

            /// Called when the connection is being closed (for any reason)
            pub fn close(self: *WebsocketHandler) void {
                // Unsubscribe from all topics (pub/sub cleanup)
                self.subscriber.unsubscribeAll();

                if (self.socket_close_handler) |handler| {
                    const socket = self.createSocket();
                    handler(socket, self.upgrade_data, self.ws_allocator, self.io);
                }

                if (self.upgrade_data) |data| self.ws_allocator.free(data);
            }

            /// Create a Socket interface for the current connection, backed by
            /// this handler via the unified `Transport` vtable (only `ws*` slots).
            fn createSocket(self: *WebsocketHandler) zx.websocket.Socket {
                return .{
                    .transport = .{ .userdata = @ptrCast(self), .vtable = &socket_vtable },
                    .attached = true,
                };
            }

            const socket_vtable = blk: {
                var vt = zx.http.Transport.failing_vtable;
                vt.wsSend = &socketSend;
                vt.wsClose = &socketClose;
                vt.wsSubscribe = &socketSubscribe;
                vt.wsUnsubscribe = &socketUnsubscribe;
                vt.wsPublish = &socketPublish;
                vt.wsIsSubscribed = &socketIsSubscribed;
                vt.wsSetPublishToSelf = &socketSetPublishToSelf;
                break :blk vt;
            };

            fn handlerOf(userdata: ?*anyopaque) *WebsocketHandler {
                return @ptrCast(@alignCast(userdata.?));
            }

            fn socketSend(userdata: ?*anyopaque, message: zx.websocket.Message) anyerror!void {
                const conn = handlerOf(userdata).conn;
                switch (message) {
                    .text => |data| try wsWrite(conn, .text, data),
                    .binary => |data| try wsWrite(conn, .binary, data),
                }
            }

            fn socketClose(userdata: ?*anyopaque) void {
                handlerOf(userdata).conn.close(.{ .code = 1000, .reason = "closed" }) catch {};
            }

            // Pub/Sub vtable implementations - use subscriber data stored on connection
            fn socketSubscribe(userdata: ?*anyopaque, topic: []const u8) void {
                handlerOf(userdata).subscriber.subscribe(topic);
            }

            fn socketUnsubscribe(userdata: ?*anyopaque, topic: []const u8) void {
                handlerOf(userdata).subscriber.unsubscribe(topic);
            }

            fn socketPublish(userdata: ?*anyopaque, topic: []const u8, message: []const u8) usize {
                const handler = handlerOf(userdata);
                return PubSub.publish(&handler.subscriber, topic, message);
            }

            fn socketIsSubscribed(userdata: ?*anyopaque, topic: []const u8) bool {
                return handlerOf(userdata).subscriber.isSubscribed(topic);
            }

            fn socketSetPublishToSelf(userdata: ?*anyopaque, value: bool) void {
                handlerOf(userdata).subscriber.publish_to_self = value;
            }
        };
    };
}
