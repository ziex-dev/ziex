/// dusty as a ziex server backend.
const Dusty = @This();

const std = @import("std");
const dusty = @import("dusty");
const zx = @import("zx");

const Server = zx.App.Server;
const Pipeline = Server.Pipeline;

pub const token = "ziex/dusty";

pub fn Backend(comptime H: type) type {
    const Ctx = switch (@typeInfo(H)) {
        .@"struct" => H,
        .pointer => |ptr| ptr.child,
        .void => void,
        else => @compileError("Server app context must be a struct, pointer to struct, or void, got: " ++ @tagName(@typeInfo(H))),
    };

    return struct {
        const Self = @This();
        const Inner = dusty.Server(Self);

        allocator: std.mem.Allocator,
        io: std.Io,
        config: Pipeline.Config,
        app_ctx: H,
        app_ctx_ptr: *Ctx,
        address: std.Io.net.IpAddress,
        port: u16,
        inner_port: ?u16 = null,
        outer_port: ?u16 = null,
        inner: Inner = undefined,
        listen_cfg: [1]dusty.Listener = undefined,
        stop_event: std.Io.Event = .unset,
        serve_err: ?anyerror = null,
        page_cache: ?Pipeline.PageCache = null,
        pinger: Pipeline.Pinger,

        pub fn init(io: std.Io, allocator: std.mem.Allocator, config: Pipeline.Config, app_ctx: H, inita: anytype) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const listen = Pipeline.net.listen(config.server);

            self.* = .{
                .allocator = allocator,
                .io = io,
                .config = config,
                .app_ctx = app_ctx,
                .app_ctx_ptr = if (H == void) undefined else if (@typeInfo(H) == .pointer) app_ctx else &self.app_ctx,
                .address = Pipeline.net.address(listen.host, listen.port),
                .port = listen.port,
                .inner_port = Pipeline.net.port(allocator, inita, .inner),
                .outer_port = Pipeline.net.port(allocator, inita, .outer),
                .page_cache = try Pipeline.pageCache(io, allocator, config),
                .pinger = .{ .interval = config.server.websocket.ping_interval orelse Pipeline.Pinger.default_interval },
            };

            self.inner = Inner.init(allocator, io, serverConfig(config.server), self);
            self.inner.router.any("/", handle);
            self.inner.router.any("/*path", handle);

            return self;
        }

        pub fn deinit(self: *Self) void {
            self.stop();
            self.inner.deinit();
            self.pinger.deinit(self.io);
            if (self.page_cache) |*cache| cache.deinit();
            self.allocator.destroy(self);
        }

        pub fn stop(self: *Self) void {
            self.stop_event.set(self.io);
        }

        pub fn start(self: *Self) !void {
            self.stop_event.reset();
            self.serve_err = null;

            var bind_address = self.address;
            if (self.inner_port) |inner_port| {
                bind_address = std.Io.net.IpAddress.parse("127.0.0.1", inner_port) catch bind_address;
            }

            self.listen_cfg[0] = .{
                .address = .{ .ip = bind_address },
                .reuse_address = self.inner_port != null,
            };
            self.inner.config.listen = &self.listen_cfg;

            var group: std.Io.Group = .init;
            defer group.cancel(self.io);

            try group.concurrent(self.io, serveLoop, .{self});

            // Wait until ready, stop, or serve failed (serveLoop always sets stop_event on exit).
            while (!self.inner.ready.isSet() and !self.stop_event.isSet()) {
                self.stop_event.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => continue,
                    error.Canceled => break,
                };
                break;
            }

            if (!self.inner.ready.isSet()) {
                return self.serve_err orelse error.Canceled;
            }

            if (!self.stop_event.isSet()) {
                self.stop_event.wait(self.io) catch {};
            }
        }

        fn serveLoop(self: *Self) !void {
            defer self.stop_event.set(self.io);
            self.inner.run() catch |err| switch (err) {
                error.Canceled => {},
                error.AddressInUse => {
                    Pipeline.net.busy(self.inner_port orelse self.port);
                    self.serve_err = err;
                },
                else => self.serve_err = err,
            };
        }

        pub fn info(self: *Self) void {
            Pipeline.net.banner(self.outer_port orelse self.port, "dusty");
        }

        pub fn server(self: *Self) Server {
            return .{ .userdata = self, .vtable = &vtable };
        }

        const vtable = Server.bind(Self);

        fn handle(self: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            const arena = req.arena;
            const url = try arena.dupe(u8, req.url);
            const method = http.method(req.method);

            var headers: std.ArrayList(Pipeline.HeaderEntry) = .empty;
            var header_iter = req.headers.iterator();
            while (header_iter.next()) |h| {
                try headers.append(arena, .{
                    .name = try arena.dupe(u8, h.key),
                    .value = try arena.dupe(u8, h.value),
                });
            }

            const body: []const u8 = blk: {
                const maybe_body = req.body() catch break :blk "";
                break :blk try arena.dupe(u8, maybe_body orelse "");
            };

            var request: Request = .{
                .server = self,
                .req = req,
                .res = res,
                .arena = arena,
            };

            const result = try Pipeline.serve(.{
                .arena = arena,
                .allocator = self.allocator,
                .io = self.io,
                .config = self.config,
                .app_ctx = @ptrCast(self.app_ctx_ptr),
                .page_cache = if (self.page_cache) |*cache| cache else null,
            }, .{
                .method = method,
                .url = url,
                .headers = headers.items,
                .body = body,
                .server = token,
            }, request.transport());
            // Cut short: closes without the last chunk, so the client knows it.
            if (!result.keep_http and request.live_body != null) return error.Aborted;
        }

        const Request = struct {
            server: *Self,
            req: *dusty.Request,
            res: *dusty.Response,
            arena: std.mem.Allocator,
            // The body of a streamed route.
            live_body: ?dusty.StreamingBodyWriter = null,

            fn transport(self: *Request) Pipeline.Transport {
                return .{ .ptr = self, .write = &write, .head = &head, .ssr = &ssr, .file = &file, .live = &live, .upgrade = &upgrade };
            }

            fn live(ptr: *anyopaque) Pipeline.Live.Backend {
                return .{ .ptr = ptr, .start = &liveStart, .send = &liveSend, .end = &liveEnd };
            }

            fn liveStart(ptr: *anyopaque, backend: *Pipeline.Conn) anyerror!void {
                const ctx = of(ptr);
                try http.copyHeaders(ctx.res, backend);
                ctx.res.status = http.status(backend.status);
                ctx.live_body = try ctx.res.stream(try ctx.arena.alloc(u8, 4 * 1024));
            }

            fn liveSend(ptr: *anyopaque, bytes: []const u8) anyerror!void {
                try chunk(&of(ptr).live_body.?, bytes);
            }

            fn liveEnd(ptr: *anyopaque) anyerror!void {
                try of(ptr).live_body.?.end();
            }

            fn of(ptr: *anyopaque) *Request {
                return @ptrCast(@alignCast(ptr));
            }

            fn write(ptr: *anyopaque, backend: *Pipeline.Conn, body: []const u8) anyerror!void {
                try http.apply(of(ptr).res, backend, body);
            }

            fn head(ptr: *anyopaque, backend: *Pipeline.Conn, length: ?u64) anyerror!void {
                const ctx = of(ptr);
                try http.apply(ctx.res, backend, "");
                if (length) |n| return ctx.res.header("Content-Length", try ctx.arena.print("{d}", .{n}));
                var body = try ctx.res.stream(&.{});
                try body.end();
            }

            fn ssr(
                ptr: *anyopaque,
                backend: *Pipeline.Conn,
                shell: []const u8,
                async_components: []Pipeline.AsyncComponent,
            ) anyerror!void {
                const ctx = of(ptr);
                try http.copyHeaders(ctx.res, backend);
                ctx.res.status = http.status(backend.status);

                var chunk_buf: [16 * 1024]u8 = undefined;
                var body = try ctx.res.stream(&chunk_buf);
                try chunk(&body, "<!DOCTYPE html>\n");
                try chunk(&body, shell);
                if (async_components.len > 0) {
                    try chunk(&body, Pipeline.ssr_bootstrap);
                    Pipeline.streamAsync(ctx.server.io, ctx.server.allocator, async_components, &body, chunk);
                }
                try body.end();
            }

            fn chunk(body: *dusty.StreamingBodyWriter, bytes: []const u8) anyerror!void {
                try body.interface.writeAll(bytes);
                try body.interface.flush();
            }

            fn file(ptr: *anyopaque, backend: *Pipeline.Conn, found: Pipeline.Static.Response) anyerror!void {
                const ctx = of(ptr);
                try http.copyHeaders(ctx.res, backend);
                ctx.res.status = http.status(backend.status);
                try ctx.res.header("Content-Length", try ctx.arena.print("{d}", .{found.length}));
                var buf: [16 * 1024]u8 = undefined;
                var body = try ctx.res.stream(&buf);
                try found.write(ctx.server.io, &body.interface);
                try body.end();
            }

            fn upgrade(ptr: *anyopaque, handlers: Pipeline.RouteHandlers, upgrade_data: ?[]const u8) anyerror!void {
                const ctx = of(ptr);
                var ws = try ctx.res.upgradeWebSocket(ctx.req) orelse {
                    ctx.res.status = .bad_request;
                    ctx.res.body = "Invalid WebSocket handshake";
                    return;
                };
                defer ws.deinit();

                var conn: Ws = .{
                    .ws = &ws,
                    .io = ctx.server.io,
                    .subscriber = undefined,
                    .peer = undefined,
                    .inner = ws.transport.reader,
                };
                conn.peer = .{ .ctx = &conn, .ping = &Ws.ping, .drop = &Ws.drop };
                ws.transport.reader = &conn.reader;
                conn.subscriber = try Pipeline.PubSub.Subscriber.init(
                    ctx.server.allocator,
                    ctx.server.io,
                    &conn,
                    Ws.onPublish,
                );
                defer conn.subscriber.unsubscribeAll();
                ctx.server.pinger.add(ctx.server.io, &conn.peer);
                defer ctx.server.pinger.remove(ctx.server.io, &conn.peer);

                const sock = conn.socket();

                if (handlers.socket_open) |open_fn| {
                    var open_arena: std.heap.ArenaAllocator = .init(ctx.server.allocator);
                    defer open_arena.deinit();
                    open_fn(sock, upgrade_data, ctx.server.allocator, open_arena.allocator(), ctx.server.io);
                }

                while (true) {
                    const msg = ws.receive() catch break;
                    switch (msg.type) {
                        .close => break,
                        .text, .binary => {
                            const message: zx.websocket.Message = if (msg.type == .binary) .{ .binary = msg.data } else .{ .text = msg.data };
                            if (handlers.socket) |socket_fn| {
                                var msg_arena: std.heap.ArenaAllocator = .init(ctx.server.allocator);
                                defer msg_arena.deinit();
                                socket_fn(sock, message, upgrade_data, ctx.server.allocator, msg_arena.allocator(), ctx.server.io);
                            }
                        },
                        else => {},
                    }
                }

                if (handlers.socket_close) |close_fn| {
                    close_fn(sock, upgrade_data, ctx.server.allocator, ctx.server.io);
                }
            }
        };
    };
}

fn serverConfig(config: Pipeline.Config.Server) dusty.ServerConfig {
    var out: dusty.ServerConfig = .{ .max_connections = config.workers.max_connections };
    out.request.max_body_size = config.request.max_body_size;
    out.request.max_header_count = config.request.max_header_count;
    if (config.request.buffer_size) |size| out.request.buffer_size = size;
    if (config.timeout.request) |t| out.timeout.request = t;
    if (config.timeout.keepalive) |t| out.timeout.keepalive = t;
    out.timeout.request_count = config.timeout.request_count;
    return out;
}

const Ws = struct {
    ws: *dusty.WebSocket,
    io: std.Io,
    subscriber: Pipeline.PubSub.Subscriber,
    peer: Pipeline.Pinger.Peer,
    // Between dusty and its connection, as `receive` doesn't tell of pongs.
    reader: std.Io.Reader = .{ .vtable = &.{ .stream = read }, .buffer = &.{}, .seek = 0, .end = 0 },
    inner: *std.Io.Reader,

    fn read(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Ws = @alignCast(@fieldParentPtr("reader", r));
        const n = try self.inner.stream(w, limit);
        if (n > 0) self.peer.hear();
        return n;
    }

    fn ping(ptr: *anyopaque) bool {
        const self = of(ptr);
        // Not behind a write that may be stuck.
        if (!self.ws.write_mutex.tryLock()) return false;
        self.ws.write_mutex.unlock(self.io);
        self.ws.ping("") catch {};
        return true;
    }

    fn drop(ptr: *anyopaque) void {
        const self = of(ptr);
        const tcp = self.ws.transport.tcp_reader orelse return;
        tcp.stream.shutdown(self.io, .both) catch {};
    }

    fn socket(self: *Ws) Pipeline.Socket {
        return .{ .transport = .{ .userdata = @ptrCast(self), .vtable = &vtable }, .attached = true };
    }

    const vtable = blk: {
        var vt = zx.http.Transport.failing_vtable;
        vt.wsSend = &send;
        vt.wsClose = &close;
        vt.wsSubscribe = &subscribe;
        vt.wsUnsubscribe = &unsubscribe;
        vt.wsPublish = &publish;
        vt.wsIsSubscribed = &isSubscribed;
        vt.wsSetPublishToSelf = &setPublishToSelf;
        break :blk vt;
    };

    fn of(userdata: ?*anyopaque) *Ws {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn send(userdata: ?*anyopaque, message: zx.websocket.Message) anyerror!void {
        switch (message) {
            .text => |data| try of(userdata).ws.send(.text, data),
            .binary => |data| try of(userdata).ws.send(.binary, data),
        }
    }

    fn close(userdata: ?*anyopaque, code: u16) void {
        of(userdata).ws.close(@fromBackingInt(code), "closed") catch {};
    }

    fn subscribe(userdata: ?*anyopaque, topic: []const u8) void {
        of(userdata).subscriber.subscribe(topic);
    }

    fn unsubscribe(userdata: ?*anyopaque, topic: []const u8) void {
        of(userdata).subscriber.unsubscribe(topic);
    }

    fn publish(userdata: ?*anyopaque, topic: []const u8, message: []const u8) usize {
        return Pipeline.PubSub.publish(&of(userdata).subscriber, topic, message);
    }

    fn isSubscribed(userdata: ?*anyopaque, topic: []const u8) bool {
        return of(userdata).subscriber.isSubscribed(topic);
    }

    fn setPublishToSelf(userdata: ?*anyopaque, value: bool) void {
        of(userdata).subscriber.publish_to_self = value;
    }

    fn onPublish(ctx: *anyopaque, message: []const u8) anyerror!void {
        try of(ctx).ws.send(.text, message);
    }
};

/// Dusty request/response bridging.
const http = struct {
    fn apply(res: *dusty.Response, backend: *Pipeline.Conn, body: []const u8) !void {
        try copyHeaders(res, backend);
        res.status = status(backend.status);
        res.body = body;
    }

    fn copyHeaders(res: *dusty.Response, backend: *Pipeline.Conn) !void {
        for (backend.resp_headers.items) |entry| {
            try res.header(entry.name, entry.value);
        }
    }

    fn method(m: dusty.Method) std.http.Method {
        return switch (m) {
            .get => .GET,
            .head => .HEAD,
            .post => .POST,
            .put => .PUT,
            .delete => .DELETE,
            .options => .OPTIONS,
            .trace => .TRACE,
            .connect => .CONNECT,
            .patch => .PATCH,
            else => .GET,
        };
    }

    fn status(code: u16) dusty.Status {
        return @fromBackingInt(@intCast(code));
    }
};
