/// httpz (http.zig) as a ziex server backend.
const Httpz = @This();

const std = @import("std");
const httpz = @import("httpz");
const zx = @import("zx");

const Server = zx.App.Server;
const Pipeline = Server.Pipeline;
const PubSub = Pipeline.PubSub;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.server_httpz);

pub const token = "ziex/httpz";

pub fn Backend(comptime H: type) type {
    const Ctx = switch (@typeInfo(H)) {
        .@"struct" => H,
        .pointer => |ptr| ptr.child,
        .void => void,
        else => @compileError("Server app context must be a struct, pointer to struct, or void, got: " ++ @tagName(@typeInfo(H))),
    };

    return struct {
        const Self = @This();

        allocator: Allocator,
        app_ctx: H,
        handler: Handler,
        inner: httpz.Server(*Handler),
        inner_port: ?u16,
        outer_port: ?u16,
        listening: bool = false,

        const vtable = Server.bind(Self);

        pub fn init(io: std.Io, allocator: Allocator, config: Pipeline.Config, app_ctx: H, inita: anytype) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            self.* = .{
                .allocator = allocator,
                .app_ctx = app_ctx,
                .handler = .{
                    .allocator = allocator,
                    .io = io,
                    .config = config,
                    .app_ctx = if (H == void) null else @ptrCast(@as(*Ctx, if (@typeInfo(H) == .pointer) app_ctx else &self.app_ctx)),
                    .page_cache = try Pipeline.pageCache(io, allocator, config),
                    .pinger = .{ .interval = config.server.websocket.ping_interval orelse Pipeline.Pinger.default_interval },
                },
                .inner = undefined,
                .inner_port = Pipeline.net.port(allocator, inita, .inner),
                .outer_port = Pipeline.net.port(allocator, inita, .outer),
            };
            errdefer if (self.handler.page_cache) |*cache| cache.deinit();

            var inner_config = mapStruct(httpz.Config, config.server);
            // Under the dev proxy, which owns the user-facing port.
            if (self.inner_port) |p| inner_config.address = .localhost(p);
            self.inner = try httpz.Server(*Handler).init(io, allocator, inner_config, &self.handler);
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.stop();
            self.inner.deinit();
            self.handler.pinger.deinit(self.handler.io);
            if (self.handler.page_cache) |*cache| cache.deinit();
            self.allocator.destroy(self);
        }

        pub fn stop(self: *Self) void {
            if (!self.listening) return;
            self.inner.stop();
            self.listening = false;
        }

        pub fn start(self: *Self) !void {
            if (self.listening) return;
            self.listening = true;
            self.inner.listen() catch |err| {
                self.listening = false;
                if (err == error.AddressInUse) if (self.port()) |p| Pipeline.net.busy(p);
                return err;
            };
        }

        pub fn info(self: *Self) void {
            if (self.outer_port orelse self.port()) |p| Pipeline.net.banner(p, "httpz");
        }

        pub fn server(self: *Self) Server {
            return .{ .userdata = self, .vtable = &vtable };
        }

        // Null on a unix socket.
        fn port(self: *Self) ?u16 {
            return switch (self.inner.config.address) {
                .ip => |ip| ip.getPort(),
                .unix => null,
            };
        }
    };
}

const Handler = struct {
    allocator: Allocator,
    io: std.Io,
    config: Pipeline.Config,
    app_ctx: ?*anyopaque,
    page_cache: ?Pipeline.PageCache,
    pinger: Pipeline.Pinger,

    // httpz looks this up here.
    pub const WebsocketHandler = Httpz.WebsocketHandler;

    // Takes every request, in place of httpz's router.
    pub fn handle(self: *Handler, req: *httpz.Request, res: *httpz.Response) void {
        self.serve(req, res) catch |err| {
            log.err("{s} {s}: {t}", .{ req.method_string, req.url.path, err });
            if (res.written or res.chunked) return;
            res.status = 500;
            res.clearWriter();
            res.body = "500 Internal Server Error";
        };
    }

    fn serve(self: *Handler, req: *httpz.Request, res: *httpz.Response) !void {
        const headers = try req.arena.alloc(Pipeline.HeaderEntry, req.headers.len);
        for (headers, req.headers.keys[0..headers.len], req.headers.values[0..headers.len]) |*h, name, value| {
            h.* = .{ .name = name, .value = value };
        }

        var exchange: Exchange = .{ .io = self.io, .allocator = self.allocator, .pinger = &self.pinger, .req = req, .res = res };
        const result = try Pipeline.serve(.{
            .arena = req.arena,
            .allocator = self.allocator,
            .io = self.io,
            .config = self.config,
            .app_ctx = self.app_ctx,
            .page_cache = if (self.page_cache) |*cache| cache else null,
        }, .{
            .method = method(req.method),
            .method_name = req.method_string,
            .url = req.url.raw,
            .headers = headers,
            .body = req.body() orelse "",
            .server = token,
        }, exchange.transport());
        // Cut short: without the last chunk, the client knows it.
        if (!result.keep_http and res.chunked) {
            res.written = true;
            res.conn.handover = .close;
        }
    }
};

// A request being served, as the pipeline's transport. httpz sends `res` after `handle`.
const Exchange = struct {
    io: std.Io,
    allocator: Allocator,
    pinger: *Pipeline.Pinger,
    req: *httpz.Request,
    res: *httpz.Response,

    fn transport(self: *Exchange) Pipeline.Transport {
        return .{ .ptr = self, .write = &write, .head = &head, .ssr = &ssr, .file = &file, .live = &live, .upgrade = &upgrade };
    }

    fn live(ptr: *anyopaque) Pipeline.Live.Backend {
        return .{ .ptr = ptr, .start = &liveStart, .send = &liveSend, .end = &liveEnd };
    }

    fn liveStart(ptr: *anyopaque, conn: *Pipeline.Conn) anyerror!void {
        apply(of(ptr).res, conn);
    }

    fn liveSend(ptr: *anyopaque, bytes: []const u8) anyerror!void {
        try of(ptr).res.chunk(bytes);
    }

    // httpz sends the last chunk after `handle`.
    fn liveEnd(_: *anyopaque) anyerror!void {}

    fn of(ptr: *anyopaque) *Exchange {
        return @ptrCast(@alignCast(ptr));
    }

    fn apply(res: *httpz.Response, conn: *Pipeline.Conn) void {
        res.status = conn.status;
        for (conn.resp_headers.items) |h| res.header(h.name, h.value);
    }

    fn write(ptr: *anyopaque, conn: *Pipeline.Conn, body: []const u8) anyerror!void {
        const res = of(ptr).res;
        apply(res, conn);
        res.body = body;
    }

    fn head(ptr: *anyopaque, conn: *Pipeline.Conn, length: ?u64) anyerror!void {
        const res = of(ptr).res;
        apply(res, conn);
        if (length) |n| return res.header("Content-Length", try res.arena.print("{d}", .{n}));
        res.chunked = true;
        res.written = true;
        errdefer res.conn.handover = .close;
        try res.writeHeader();
        // The blank line, which httpz leaves to the first chunk.
        try res.conn.writeAll("\r\n");
    }

    fn ssr(ptr: *anyopaque, conn: *Pipeline.Conn, shell: []const u8, async_components: []Pipeline.AsyncComponent) anyerror!void {
        const self = of(ptr);
        apply(self.res, conn);
        try self.res.chunk("<!DOCTYPE html>\n");
        try self.res.chunk(shell);
        if (async_components.len == 0) return;
        try self.res.chunk(Pipeline.ssr_bootstrap);
        Pipeline.streamAsync(self.io, self.allocator, async_components, self.res, chunk);
    }

    fn chunk(res: *httpz.Response, bytes: []const u8) anyerror!void {
        return res.chunk(bytes);
    }

    fn file(ptr: *anyopaque, conn: *Pipeline.Conn, found: Pipeline.Static.Response) anyerror!void {
        const self = of(ptr);
        const res = self.res;
        apply(res, conn);
        switch (found.body) {
            .none => unreachable,
            .bytes => |b| res.body = b,
            // Straight to the connection, past httpz's buffered body.
            .file => {
                res.header("Content-Length", try res.arena.print("{d}", .{found.length}));
                res.written = true;
                errdefer res.conn.handover = .close;
                try res.writeHeader();
                var w: ConnWriter = .{ .conn = res.conn, .interface = .{ .buffer = try res.arena.alloc(u8, 16 * 1024), .vtable = &.{ .drain = ConnWriter.drain } } };
                try found.write(self.io, &w.interface);
                try w.interface.flush();
            },
        }
    }

    fn upgrade(ptr: *anyopaque, handlers: Pipeline.RouteHandlers, upgrade_data: ?[]const u8) anyerror!void {
        const self = of(ptr);
        // Outlives the request's arena: it lasts as long as the WebSocket.
        const data = if (upgrade_data) |d| try self.allocator.dupe(u8, d) else null;
        const upgraded = try httpz.upgradeWebsocket(WebsocketHandler, self.req, self.res, WebsocketHandler.Context{
            .handlers = handlers,
            .allocator = self.allocator,
            .io = self.io,
            .pinger = self.pinger,
            .upgrade_data = data,
        });
        if (upgraded) return;
        if (data) |d| self.allocator.free(d);
        self.res.status = 400;
        self.res.body = "Invalid WebSocket handshake";
    }
};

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

pub const WebsocketHandler = struct {
    conn: *httpz.websocket.Conn,
    handlers: Pipeline.RouteHandlers,
    allocator: Allocator,
    io: std.Io,
    upgrade_data: ?[]const u8,
    subscriber: PubSub.Subscriber,
    pinger: *Pipeline.Pinger,
    // Set by `afterInit`, once the handler is in place.
    peer: ?Pipeline.Pinger.Peer = null,
    opening: bool = false,

    const Context = struct {
        handlers: Pipeline.RouteHandlers,
        allocator: Allocator,
        io: std.Io,
        pinger: *Pipeline.Pinger,
        upgrade_data: ?[]const u8,
    };

    pub fn init(conn: *httpz.websocket.Conn, ctx: Context) !WebsocketHandler {
        return .{
            .conn = conn,
            .handlers = ctx.handlers,
            .allocator = ctx.allocator,
            .io = ctx.io,
            .pinger = ctx.pinger,
            .upgrade_data = ctx.upgrade_data,
            .subscriber = try .init(ctx.allocator, ctx.io, conn, onPublish),
        };
    }

    pub fn afterInit(self: *WebsocketHandler) !void {
        self.peer = .{ .ctx = self, .ping = &ping, .drop = &drop };
        self.pinger.add(self.io, &self.peer.?);
        const onOpen = self.handlers.socket_open orelse return;
        self.opening = true;
        defer self.opening = false;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        onOpen(self.socket(), self.upgrade_data, self.allocator, arena.allocator(), self.io);
    }

    pub fn clientMessage(self: *WebsocketHandler, _: Allocator, data: []const u8, message_type: httpz.websocket.MessageTextType) !void {
        if (self.peer) |*peer| peer.hear();
        const message: zx.websocket.Message = switch (message_type) {
            .text => .{ .text = data },
            .binary => .{ .binary = data },
        };
        const onMessage = self.handlers.socket orelse return;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        onMessage(self.socket(), message, self.upgrade_data, self.allocator, arena.allocator(), self.io);
    }

    pub fn clientPong(self: *WebsocketHandler, _: []const u8) !void {
        if (self.peer) |*peer| peer.hear();
    }

    fn ping(ptr: *anyopaque) bool {
        const conn = of(ptr).conn;
        // Not behind a write that may be stuck.
        if (!conn.lock.tryLock()) return false;
        conn.lock.unlock(conn.io);
        wsWrite(conn, .ping, "") catch {};
        return true;
    }

    fn drop(ptr: *anyopaque) void {
        const conn = of(ptr).conn;
        if (!conn.isClosed()) conn.stream.shutdown(conn.io, .both) catch {};
    }

    // Called however the connection ends.
    pub fn close(self: *WebsocketHandler) void {
        if (self.peer) |*peer| self.pinger.remove(self.io, peer);
        self.subscriber.unsubscribeAll();
        if (self.handlers.socket_close) |onClose| onClose(self.socket(), self.upgrade_data, self.allocator, self.io);
        if (self.upgrade_data) |data| self.allocator.free(data);
    }

    fn socket(self: *WebsocketHandler) Pipeline.Socket {
        return .{ .transport = .{ .userdata = @ptrCast(self), .vtable = &vtable }, .attached = true };
    }

    const vtable = blk: {
        var vt = zx.http.Transport.failing_vtable;
        vt.wsSend = &wsSend;
        vt.wsClose = &wsClose;
        vt.wsSubscribe = &wsSubscribe;
        vt.wsUnsubscribe = &wsUnsubscribe;
        vt.wsPublish = &wsPublish;
        vt.wsIsSubscribed = &wsIsSubscribed;
        vt.wsSetPublishToSelf = &wsSetPublishToSelf;
        break :blk vt;
    };

    fn of(userdata: ?*anyopaque) *WebsocketHandler {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn wsSend(userdata: ?*anyopaque, message: zx.websocket.Message) anyerror!void {
        try wsWrite(of(userdata).conn, if (message == .binary) .binary else .text, message.bytes());
    }

    fn wsClose(userdata: ?*anyopaque, code: u16) void {
        const self = of(userdata);
        // httpz still sets up the file descriptor after `afterInit`, so don't close it there:
        // the peer's answer to the close frame does.
        if (self.opening) return self.conn.writeFrame(.close, &std.mem.toBytes(std.mem.nativeToBig(u16, code))) catch {};
        self.conn.close(.{ .code = code, .reason = "closed" }) catch {};
    }

    fn wsSubscribe(userdata: ?*anyopaque, topic: []const u8) void {
        of(userdata).subscriber.subscribe(topic);
    }

    fn wsUnsubscribe(userdata: ?*anyopaque, topic: []const u8) void {
        of(userdata).subscriber.unsubscribe(topic);
    }

    fn wsPublish(userdata: ?*anyopaque, topic: []const u8, message: []const u8) usize {
        return PubSub.publish(&of(userdata).subscriber, topic, message);
    }

    fn wsIsSubscribed(userdata: ?*anyopaque, topic: []const u8) bool {
        return of(userdata).subscriber.isSubscribed(topic);
    }

    fn wsSetPublishToSelf(userdata: ?*anyopaque, value: bool) void {
        of(userdata).subscriber.publish_to_self = value;
    }
};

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

/// Comptime-map any struct into a target struct type by matching field names.
/// Used to convert our Pipeline.Config.Server into httpz.Config without manually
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
    if (comptime T == httpz.Config) {
        out.address = mapServerAddress(src);
        // Named differently in httpz.
        out.workers.max_conn = src.workers.max_connections;
        out.workers.min_conn = src.workers.min_connections;
        out.websocket.compression_write_treshold = src.websocket.compression_write_threshold;
    }
    return out;
}

fn mapServerAddress(src: Pipeline.Config.Server) httpz.Config.Address {
    if (src.unix_path) |unix_path| return .{ .unix = unix_path };
    const listen = Pipeline.net.listen(src);
    return .{ .ip = Pipeline.net.address(listen.host, listen.port) };
}
