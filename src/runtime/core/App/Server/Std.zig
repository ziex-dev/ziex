/// App.Server.Std - server backend over std.http.Server.
const Std = @This();

const std = @import("std");
const builtin = @import("builtin");
const is_dev = @import("../../App.zig").mode == .dev;
const Services = @import("Services.zig");

const zx = @import("../../../../root.zig");
const Server = @import("../Server.zig");
const Pipeline = @import("Pipeline.zig");

pub const token = "ziex/std";

// `timeout.keepalive` and `timeout.request` when unset.
const default_timeout: std.Io.Duration = .fromSeconds(10);
// How long a blocked wait goes before checking whether the server is stopping.
const poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

pub fn Backend(comptime H: type) type {
    const App = switch (@typeInfo(H)) {
        .@"struct" => H,
        .pointer => |pointer| pointer.child,
        .void => void,
        else => @compileError("Server app context must be a struct, pointer to struct, or void, " ++
            "got: " ++ @tagName(@typeInfo(H))),
    };

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        io: std.Io,
        config: Pipeline.Config,
        app: H,
        app_ptr: *App,
        address: std.Io.net.IpAddress,
        port: u16,
        inner_port: ?u16 = null,
        outer_port: ?u16 = null,
        listener: ?std.Io.net.Server = null,
        stopping: std.atomic.Value(bool) = .init(false),
        // Held by `stop`, so what it uses isn't freed under it.
        stop_mutex: std.Io.Mutex = .init,
        worker_count: u32,
        workers: std.Io.Group = .init,
        // No concurrency available: connections are served on the accept loop.
        serve_inline: bool = false,
        queue: Queue = .{},
        connections: Connections = .{},
        pinger: Pipeline.Pinger,
        page_cache: ?Pipeline.PageCache = null,

        const vtable = Server.bind(Self);

        pub fn init(
            io: std.Io,
            allocator: std.mem.Allocator,
            config: Pipeline.Config,
            app: H,
            process: anytype,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const listen = Pipeline.net.listen(config.server);

            self.* = .{
                .allocator = allocator,
                .io = io,
                .config = config,
                .app = app,
                .app_ptr = switch (@typeInfo(H)) {
                    .void => undefined,
                    .pointer => app,
                    else => &self.app,
                },
                .address = Pipeline.net.address(listen.host, listen.port),
                .port = listen.port,
                .inner_port = Pipeline.net.port(allocator, process, .inner),
                .outer_port = Pipeline.net.port(allocator, process, .outer),
                .pinger = .{ .interval = config.server.websocket.ping_interval orelse Pipeline.Pinger.default_interval },
                .worker_count = @max(config.server.thread_pool.count orelse 1, 1),
                .page_cache = try Pipeline.pageCache(io, allocator, config),
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.stop();
            self.pinger.deinit(self.io);
            if (self.page_cache) |*cache| cache.deinit();
            self.allocator.destroy(self);
        }

        pub fn server(self: *Self) Server {
            return .{ .userdata = self, .vtable = &vtable };
        }

        /// Print the server info to the console: Ziex - v{version} | http://localhost:{port}
        pub fn info(self: *Self) void {
            Pipeline.net.banner(self.outer_port orelse self.port, "");
        }

        pub fn start(self: *Self) !void {
            self.stopping.store(false, .release);
            var address = self.address;
            if (self.inner_port) |inner_port| {
                address = std.Io.net.IpAddress.parse("127.0.0.1", inner_port) catch address;
            }

            const backlog = self.config.server.thread_pool.backlog;
            self.listener = address.listen(self.io, .{
                .reuse_address = true,
                // Connections past `workers.max_connections` wait to be accepted, up to this many.
                .kernel_backlog = @intCast(@min(backlog, std.Io.net.default_kernel_backlog)),
            }) catch |err| {
                if (err == error.AddressInUse) Pipeline.net.busy(address.getPort());
                return err;
            };
            defer if (self.listener) |*listener| {
                listener.deinit(self.io);
                self.listener = null;
            };

            const run_worker = try self.startWorkers();
            defer self.stopWorkers();
            if (run_worker) self.work() else self.accept();
        }

        pub fn stop(self: *Self) void {
            if (self.stopping.load(.acquire)) return;
            self.stop_mutex.lockUncancelable(self.io);
            defer self.stop_mutex.unlock(self.io);
            if (self.stopping.swap(true, .acq_rel)) return;
            if (self.listener) |listener| {
                const port = self.inner_port orelse self.port;
                if (zx.platform.os == .windows) {
                    wake(self.io, port);
                } else {
                    const stream: std.Io.net.Stream = .{ .socket = listener.socket };
                    stream.shutdown(self.io, .both) catch wake(self.io, port);
                }
            }
            self.connections.shutdownAll(self.io);
            self.queue.wakeAll(self.io);
        }

        // True when the caller is to run a worker: its stack is the one the app sizes
        // itself, so it takes the heaviest task and the rest can run on small stacks.
        fn startWorkers(self: *Self) !bool {
            const cfg = self.config.server;
            try self.connections.init(self.allocator, .{
                .max = cfg.workers.max_connections,
                .max_websockets = cfg.websocket.max_connections orelse cfg.workers.max_connections,
                .keepalive = cfg.timeout.keepalive orelse default_timeout,
                .request_timeout = cfg.timeout.request orelse default_timeout,
            });
            errdefer self.connections.deinit(self.allocator);
            try self.queue.init(self.allocator, self.connections.slots.len);

            self.workers = .init;
            var spawned: u32 = 0;
            while (spawned + 1 < self.worker_count) : (spawned += 1) {
                self.workers.concurrent(self.io, work, .{self}) catch break;
            }
            // Before any connection is accepted: without the reader, workers keep theirs.
            self.connections.reader_running = true;
            self.workers.concurrent(self.io, read, .{self}) catch {
                self.connections.reader_running = false;
            };
            if (self.workers.concurrent(self.io, accept, .{self})) |_| return true else |_| {}

            // No task to accept on: the caller accepts, and serves too if no worker started.
            self.serve_inline = spawned == 0;
            if (self.serve_inline) self.connections.reader_running = false;
            return false;
        }

        fn stopWorkers(self: *Self) void {
            self.stopping.store(true, .release);
            self.connections.shutdownAll(self.io);
            self.queue.wakeAll(self.io);
            self.workers.await(self.io) catch {};
            // Any later `stop` returns early.
            self.stop_mutex.lockUncancelable(self.io);
            self.stop_mutex.unlock(self.io);
            while (self.queue.tryPop(self.io)) |conn| self.close(conn);
            self.queue.deinit(self.allocator);
            self.connections.deinit(self.allocator);
        }

        fn accept(self: *Self) void {
            const listener = &self.listener.?;
            while (!self.stopping.load(.acquire)) {
                const stream = listener.accept(self.io) catch continue;
                // Waits for a free slot; refused only when out of memory.
                const conn = self.open(stream) orelse continue;
                if (self.serve_inline) self.serveHttp(conn, &.{}) else self.dispatch(conn);
            }
        }

        fn open(self: *Self, stream: std.Io.net.Stream) ?*Connection {
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                return null;
            }
            // A slot first, so a connection waiting for one holds no buffers.
            const slot = self.connections.reserve(self.io, &self.stopping) orelse {
                stream.close(self.io);
                return null;
            };
            const conn = Connection.create(self.allocator, self.io, stream, .{
                .recv = self.config.server.request.buffer_size orelse 8192,
                .send = self.config.server.response.buffer_size orelse 8192,
            }) catch {
                self.connections.unreserve(self.io, slot);
                stream.close(self.io);
                return null;
            };
            self.connections.assign(self.io, slot, conn);
            return conn;
        }

        fn close(self: *Self, conn: *Connection) void {
            self.connections.release(self.io, conn);
            if (conn.socket) |socket| {
                // Fails publishers' writes under way, which `destroy` waits out.
                conn.stream.shutdown(self.io, .both) catch {};
                if (socket.handlers.socket_close) |onClose| {
                    onClose(socket.socket(), socket.upgrade_data, self.allocator, self.io);
                }
                socket.destroy();
            }
            conn.destroy(self.allocator, self.io);
        }

        fn dispatch(self: *Self, conn: *Connection) void {
            self.queue.push(self.io, conn, &self.stopping) catch self.close(conn);
        }

        // Awaits every idle connection at once, and hands each to a worker once a whole
        // request or WebSocket frame is in, so a slow client can't hold a worker.
        fn read(self: *Self) void {
            const connections = &self.connections;
            var unavailable = false;
            while (!self.stopping.load(.acquire)) {
                if (!connections.submit(self.io, &self.stopping)) continue;
                connections.batch.awaitConcurrent(self.io, Connections.rearm) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => break,
                    error.ConcurrencyUnavailable => {
                        std.log.warn("std.Io can't await many reads: connections keep workers", .{});
                        unavailable = true;
                        break;
                    },
                };
                while (connections.batch.next()) |done| {
                    const conn = connections.take(self.io, done.index);
                    conn.received(done.result.net_read, .now(self.io, .awake));
                    if (!self.park(conn)) self.dispatch(conn);
                }
            }

            // From here on, workers wait on their connections themselves, or close them.
            connections.stopReader(self.io);
            // No read started, and Windows leaves the batch inconsistent (zig 0.17), so
            // `cancel` would panic: start over, and `takeWaiting` hands every slot back.
            if (unavailable) connections.resetBatch() else connections.batch.cancel(self.io);
            while (connections.batch.next()) |done| {
                const conn = connections.take(self.io, done.index);
                conn.received(done.result.net_read, .now(self.io, .awake));
                self.dispatch(conn);
            }
            while (connections.takeWaiting(self.io)) |conn| self.dispatch(conn);
        }

        fn work(self: *Self) void {
            // Where each request's arena starts, so rendering a page doesn't wait on (or
            // fragment) the shared heap.
            const size = self.config.server.thread_pool.buffer_size;
            const reserved: []u8 = self.allocator.alloc(u8, size) catch &.{};
            defer self.allocator.free(reserved);
            while (self.queue.pop(self.io, &self.stopping)) |conn| {
                if (conn.socket) |socket| {
                    self.serveSocket(socket);
                } else self.serveHttp(conn, reserved);
            }
        }

        // Serves requests until the connection closes, upgrades, or waits for the next
        // request, which it does in the reader.
        fn serveHttp(self: *Self, conn: *Connection, reserved: []u8) void {
            while (!conn.closed and !self.stopping.load(.acquire)) {
                if (self.park(conn)) return;
                var request = conn.http.receiveHead() catch break;
                const persistent = request.head.keep_alive;
                switch (self.serveRequest(&request, conn, reserved) catch break) {
                    .upgraded => return self.serveSocket(conn.socket.?),
                    .keep_alive => if (!persistent) break,
                    .close => break,
                }
                conn.shrink();
                // Bytes left over are the next request's.
                const pipelined = conn.reader.bufferedLen() > 0;
                conn.head_since = if (pipelined) .now(self.io, .awake) else null;
            }
            self.close(conn);
        }

        // Handles what `socket` has received, then leaves it to the reader until more arrives.
        fn serveSocket(self: *Self, socket: *WebSocket) void {
            const conn = socket.conn;
            while (!conn.closed and !self.stopping.load(.acquire)) {
                if (self.park(conn)) return;
                if (!socket.readMessages()) break;
                // A large message grew the read buffer; give it back once it's handled.
                conn.shrink();
            }
            self.close(conn);
        }

        fn maxBody(self: *Self) usize {
            return self.config.server.request.max_body_size;
        }

        // The largest WebSocket frame taken: `websocket.max_message_size`, else `maxBody`.
        fn maxMessage(self: *Self) usize {
            return self.config.server.websocket.max_message_size orelse self.maxBody();
        }

        // Leaves `conn` to the reader until there is work for a worker on it.
        fn park(self: *Self, conn: *Connection) bool {
            return conn.awaitsMore(self.maxBody(), self.maxMessage()) and self.connections.watch(self.io, conn);
        }

        fn serveRequest(
            self: *Self,
            request: *std.http.Server.Request,
            conn: *Connection,
            reserved: []u8,
        ) !enum { keep_alive, close, upgraded } {
            // The worker's reserve first, then blocks of 1 KiB: a fragmented heap has
            // room for those long after it has none for an arena's ever larger ones.
            var overflow: zx.heap.BlockArena = .init(self.allocator, 1024);
            defer overflow.deinit();
            var buffer_first: std.heap.BufferFirstAllocator = .init(reserved, overflow.allocator());
            const arena = buffer_first.allocator();

            const head = &request.head;
            const target = try arena.dupe(u8, head.target);
            const ws_key: ?[]const u8 = switch (request.upgradeRequested()) {
                .websocket => |key| if (key) |k| try arena.dupe(u8, k) else null,
                else => null,
            };

            var headers: std.ArrayList(Pipeline.HeaderEntry) = .empty;
            var header_iter = request.iterateHeaders();
            while (header_iter.next()) |header| {
                headers.append(arena, .{
                    .name = try arena.dupe(u8, header.name),
                    .value = try arena.dupe(u8, header.value),
                }) catch {};
            }

            // A request without Content-Length or Transfer-Encoding has no body (RFC 9112
            // §6.3); std.http would otherwise read the connection until EOF and stall.
            const has_body = head.content_length != null or head.transfer_encoding != .none;
            if (!has_body and ws_key == null) request.server.reader.state = .ready;

            if (conn.continued) {
                head.expect = null;
                conn.continued = false;
            }
            const body: []const u8 = if (ws_key != null or !has_body) "" else body: {
                const max = self.maxBody();
                if (head.content_length orelse 0 <= max) {
                    const size = self.config.server.request.buffer_size orelse 8192;
                    const reader = try request.readerExpectContinue(try arena.alloc(u8, size));
                    if (reader.allocRemaining(arena, .limited(max))) |bytes| {
                        break :body bytes;
                    } else |err| if (err != error.StreamTooLong) return err;
                }
                try request.respond("Payload Too Large", .{
                    .status = .payload_too_large,
                    .keep_alive = false,
                });
                return .close;
            };

            var req: Request = .{
                .backend = self,
                .http = request,
                .conn = conn,
                .arena = arena,
                .path = Pipeline.web.target(target).path,
                .ws_key = ws_key,
            };
            const result = try Pipeline.serve(.{
                .arena = arena,
                .allocator = self.allocator,
                .io = self.io,
                .config = self.config,
                .app_ctx = @ptrCast(self.app_ptr),
                .page_cache = if (self.page_cache) |*cache| cache else null,
            }, .{
                .method = head.method,
                .url = target,
                .headers = headers.items,
                .body = body,
                .server = token,
            }, req.transport());

            if (req.upgraded) return .upgraded;
            return if (result.keep_http) .keep_alive else .close;
        }

        // A request being served, as the pipeline's transport.
        const Request = struct {
            backend: *Self,
            http: *std.http.Server.Request,
            conn: *Connection,
            arena: std.mem.Allocator,
            path: []const u8,
            ws_key: ?[]const u8,
            upgraded: bool = false,
            // The body of a streamed route.
            live_body: std.http.BodyWriter = undefined,

            fn transport(req: *Request) Pipeline.Transport {
                return .{
                    .ptr = req,
                    .write = &write,
                    .head = &head,
                    .ssr = &ssr,
                    .file = &file,
                    .html = if (zx.platform.isBareMetal()) &html else null,
                    .live = &live,
                    .upgrade = &upgrade,
                };
            }

            fn live(ptr: *anyopaque) Pipeline.Live.Backend {
                return .{ .ptr = ptr, .start = &liveStart, .send = &liveSend, .end = &liveEnd };
            }

            fn liveStart(ptr: *anyopaque, res: *Pipeline.Conn) anyerror!void {
                const req = of(ptr);
                req.live_body = try req.respondStreaming(res);
            }

            fn liveSend(ptr: *anyopaque, bytes: []const u8) anyerror!void {
                try response.chunk(&of(ptr).live_body, bytes);
            }

            fn liveEnd(ptr: *anyopaque) anyerror!void {
                try of(ptr).live_body.end();
            }

            fn of(ptr: *anyopaque) *Request {
                return @ptrCast(@alignCast(ptr));
            }

            fn write(ptr: *anyopaque, res: *Pipeline.Conn, body: []const u8) anyerror!void {
                const req = of(ptr);
                try req.http.respond(body, .{
                    .status = Pipeline.web.status(res.status),
                    .extra_headers = try response.headers(req.arena, res),
                });
            }

            fn head(ptr: *anyopaque, res: *Pipeline.Conn, length: ?u64) anyerror!void {
                const req = of(ptr);
                _ = try req.http.respondStreaming(&.{}, .{
                    .content_length = length,
                    .respond_options = .{
                        .status = Pipeline.web.status(res.status),
                        .extra_headers = try response.headers(req.arena, res),
                    },
                });
                try req.http.server.out.flush();
            }

            fn html(
                ptr: *anyopaque,
                res: *Pipeline.Conn,
                component: *Pipeline.Component,
            ) anyerror!void {
                const req = of(ptr);
                var body = try req.respondStreaming(res);
                Pipeline.renderHtml(req.backend.io, &body.writer, component, zx.App.base_path) catch {};
                try body.end();
            }

            fn ssr(
                ptr: *anyopaque,
                res: *Pipeline.Conn,
                shell: []const u8,
                async_components: []Pipeline.AsyncComponent,
            ) anyerror!void {
                const req = of(ptr);
                const backend = req.backend;
                var body = try req.respondStreaming(res);
                try response.chunk(&body, "<!DOCTYPE html>\n");
                try response.chunk(&body, shell);
                if (async_components.len > 0) {
                    try response.chunk(&body, Pipeline.ssr_bootstrap);
                    Pipeline.streamAsync(
                        backend.io,
                        backend.allocator,
                        async_components,
                        &body,
                        response.chunk,
                    );
                }
                try body.end();
            }

            fn file(ptr: *anyopaque, res: *Pipeline.Conn, found: Pipeline.Static.Response) anyerror!void {
                const req = of(ptr);
                var body = try req.http.respondStreaming(try req.bodyBuffer(), .{
                    .content_length = found.length,
                    .respond_options = .{
                        .status = found.status,
                        .extra_headers = try response.headers(req.arena, res),
                    },
                });
                try found.write(req.backend.io, &body.writer);
                try body.end();
            }

            fn upgrade(
                ptr: *anyopaque,
                handlers: Pipeline.RouteHandlers,
                upgrade_data: ?[]const u8,
            ) anyerror!void {
                const req = of(ptr);
                const key = req.ws_key orelse {
                    req.http.respond("Invalid WebSocket handshake", .{
                        .status = .bad_request,
                    }) catch {};
                    return;
                };

                const backend = req.backend;
                if (!backend.connections.reserveWebSocket(backend.io)) {
                    req.http.respond("Too many WebSocket connections", .{
                        .status = .service_unavailable,
                    }) catch {};
                    return;
                }
                errdefer backend.connections.releaseWebSocket(backend.io);

                var ws = try req.http.respondWebSocket(.{ .key = key });
                try ws.flush();
                const socket = try WebSocket.create(
                    backend.allocator,
                    backend.io,
                    &backend.pinger,
                    req.conn,
                    ws,
                    handlers,
                    upgrade_data,
                );
                if (comptime is_dev) Services.opened(&socket.subscriber, req.path);
                req.conn.socket = socket;
                backend.pinger.add(backend.io, &socket.peer);
                req.upgraded = true;

                if (handlers.socket_open) |onOpen| {
                    onOpen(
                        socket.socket(),
                        socket.upgrade_data,
                        backend.allocator,
                        req.arena,
                        backend.io,
                    );
                }
            }

            fn bodyBuffer(req: *Request) ![]u8 {
                return req.arena.alloc(u8, req.backend.config.server.response.buffer_size orelse 16 * 1024);
            }

            fn respondStreaming(req: *Request, res: *Pipeline.Conn) !std.http.BodyWriter {
                return req.http.respondStreaming(try req.bodyBuffer(), .{
                    .respond_options = .{
                        .status = Pipeline.web.status(res.status),
                        .extra_headers = try response.headers(req.arena, res),
                    },
                });
            }
        };
    };
}

// Connections ready for a worker. It has room for every open connection, each in it
// at most once, so a push never waits.
const Queue = struct {
    mutex: std.Io.Mutex = .init,
    not_empty: std.Io.Condition = .init,
    items: []*Connection = &.{},
    head: usize = 0,
    len: usize = 0,

    fn init(self: *Queue, gpa: std.mem.Allocator, capacity: usize) !void {
        self.* = .{ .items = try gpa.alloc(*Connection, capacity) };
    }

    fn deinit(self: *Queue, gpa: std.mem.Allocator) void {
        gpa.free(self.items);
        self.* = .{};
    }

    fn push(
        self: *Queue,
        io: std.Io,
        conn: *Connection,
        stopping: *const std.atomic.Value(bool),
    ) error{Stopping}!void {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (stopping.load(.acquire)) return error.Stopping;
            std.debug.assert(self.len < self.items.len);
            self.items[(self.head + self.len) % self.items.len] = conn;
            self.len += 1;
        }
        // Unlocked, or the woken worker blocks on the mutex right away.
        self.not_empty.signal(io);
    }

    // Waits for a connection; null once `stopping`, which `wakeAll` must follow.
    fn pop(self: *Queue, io: std.Io, stopping: *const std.atomic.Value(bool)) ?*Connection {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.len == 0) {
            if (stopping.load(.acquire)) return null;
            self.not_empty.wait(io, &self.mutex) catch return null;
        }
        return self.take();
    }

    fn tryPop(self: *Queue, io: std.Io) ?*Connection {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (self.len == 0) null else self.take();
    }

    fn take(self: *Queue) *Connection {
        const conn = self.items[self.head];
        self.head = (self.head + 1) % self.items.len;
        self.len -= 1;
        return conn;
    }

    fn wakeAll(self: *Queue, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.not_empty.broadcast(io);
    }
};

// An accepted connection. It lives on the heap so it can wait in `Connections`
// between requests or WebSocket messages instead of on a worker.
const Connection = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    buffer: []u8,
    // The read buffer of its own, which a request body may outgrow.
    base: []u8,
    reader: std.Io.Reader,
    writer: std.Io.Writer,
    http: std.http.Server,
    // Set once upgraded.
    socket: ?*WebSocket = null,
    // Its place in `Connections`.
    slot: u32 = undefined,
    // The reader found it closed.
    closed: bool = false,
    // When the request being received started to arrive.
    head_since: ?std.Io.Timestamp = null,
    // The reader answered the request's `Expect: 100-continue`.
    continued: bool = false,
    // When the read or write under way started (`wrappingMs`); 0 when none.
    reading_since: std.atomic.Value(u32) = .init(0),
    writing_since: std.atomic.Value(u32) = .init(0),
    // Where the reader's read lands: the free end of the read buffer.
    read_vec: [1][]u8 = undefined,

    fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
        len: struct { recv: usize, send: usize },
    ) !*Connection {
        const conn = try gpa.create(Connection);
        errdefer gpa.destroy(conn);
        const buffer = try gpa.alloc(u8, len.recv + len.send);
        conn.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .buffer = buffer,
            .base = buffer[0..len.recv],
            .reader = .{
                .vtable = &.{ .stream = readStream, .readVec = readVec },
                .buffer = buffer[0..len.recv],
                .seek = 0,
                .end = 0,
            },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer[len.recv..] },
            .http = undefined,
        };
        conn.http = .init(&conn.reader, &conn.writer);
        return conn;
    }

    fn destroy(conn: *Connection, gpa: std.mem.Allocator, io: std.Io) void {
        conn.stream.close(io);
        if (conn.reader.buffer.ptr != conn.base.ptr) gpa.free(conn.reader.buffer);
        gpa.free(conn.buffer);
        gpa.destroy(conn);
    }

    fn readOperation(conn: *Connection) std.Io.Operation {
        const r = &conn.reader;
        const len = r.bufferedLen();
        std.debug.assert(len < r.buffer.len);
        @memmove(r.buffer[0..len], r.buffered());
        r.seek = 0;
        r.end = len;
        conn.read_vec = .{r.buffer[len..]};
        return .{ .net_read = .{
            .socket_handle = conn.stream.socket.handle,
            .data = &conn.read_vec,
        } };
    }

    fn received(
        conn: *Connection,
        result: std.Io.Operation.NetRead.Result,
        now: std.Io.Timestamp,
    ) void {
        const n = if (result) |r| r.data_len else |_| 0;
        if (n == 0) {
            conn.closed = true;
            return;
        }
        conn.reader.end += n;
        if (conn.socket) |socket| socket.peer.hear();
        if (conn.socket == null and conn.head_since == null) conn.head_since = now;
    }

    // Nothing for a worker to do until more arrives: no whole HTTP request, or no
    // whole WebSocket frame. A body may grow the read buffer up to `max_body`, a frame
    // up to `max_message`; past those the worker takes it and refuses it.
    fn awaitsMore(conn: *Connection, max_body: usize, max_message: usize) bool {
        if (conn.closed) return false;
        const bytes = conn.reader.buffered();
        if (conn.socket != null) {
            const partial = bytes.len == 0 or !framesComplete(bytes, max_message);
            return partial and conn.makeRoom(@max(max_message, conn.base.len));
        }

        var parser: std.http.HeadParser = .{};
        const head_len = parser.feed(bytes);
        if (parser.state != .finished) return conn.makeRoom(conn.base.len);
        const head = std.http.Server.Request.Head.parse(bytes[0..head_len]) catch return false;
        if (!head.method.requestHasBody()) return false;

        const body = bytes[head_len..];
        const length: ?u64 = head.content_length orelse
            if (head.transfer_encoding == .chunked) null else return false;
        if (length) |n| {
            if (body.len >= n or n > max_body) return false;
        } else if (chunkedComplete(body)) return false;

        if (head.expect) |expect| {
            if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) return false;
            if (!conn.continued) {
                conn.continued = true;
                conn.writer.writeAll("HTTP/1.1 100 Continue\r\n\r\n") catch return false;
                conn.writer.flush() catch return false;
            }
        }
        return conn.makeRoom(head_len + if (length) |n| @as(usize, @intCast(n)) else max_body);
    }

    // Room to read more, growing the read buffer up to `limit` bytes.
    fn makeRoom(conn: *Connection, limit: usize) bool {
        const r = &conn.reader;
        const len = r.bufferedLen();
        if (len < r.buffer.len) return true;
        if (r.buffer.len >= limit) return false;
        const grown = conn.gpa.alloc(u8, @min(r.buffer.len * 2, limit)) catch return false;
        @memcpy(grown[0..len], r.buffered());
        if (r.buffer.ptr != conn.base.ptr) conn.gpa.free(r.buffer);
        r.buffer = grown;
        r.seek = 0;
        r.end = len;
        return true;
    }

    // Back to its own read buffer, once what's buffered fits.
    fn shrink(conn: *Connection) void {
        const r = &conn.reader;
        const len = r.bufferedLen();
        if (r.buffer.ptr == conn.base.ptr or len > conn.base.len) return;
        @memcpy(conn.base[0..len], r.buffered());
        conn.gpa.free(r.buffer);
        r.buffer = conn.base;
        r.seek = 0;
        r.end = len;
    }

    // A read or write has been under way for `timeout_ms` or more.
    fn stalled(conn: *Connection, now_ms: u32, timeout_ms: i32) bool {
        const started = [_]u32{
            conn.reading_since.load(.monotonic),
            conn.writing_since.load(.monotonic),
        };
        for (started) |since| {
            // Signed: one started after `now_ms` was taken is just under way.
            if (since != 0 and @as(i32, @bitCast(now_ms -% since)) >= timeout_ms) return true;
        }
        return false;
    }

    fn stamp(conn: *Connection, since: *std.atomic.Value(u32)) void {
        // Odd, so never the 0 that means none.
        since.store(wrappingMs(.now(conn.io, .awake)) | 1, .monotonic);
    }

    fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const conn: *Connection = @alignCast(@fieldParentPtr("reader", r));
        var iovecs: [8][]u8 = undefined;
        const dest_n, const data_size = try r.writableVector(&iovecs, data);
        conn.stamp(&conn.reading_since);
        defer conn.reading_since.store(0, .monotonic);
        const result = conn.io.operate(.{ .net_read = .{
            .socket_handle = conn.stream.socket.handle,
            .data = iovecs[0..dest_n],
        } }) catch return error.ReadFailed;
        const n = (result.net_read catch return error.ReadFailed).data_len;
        if (n == 0) return error.EndOfStream;
        if (conn.socket) |socket| socket.peer.hear();
        if (n > data_size) {
            r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn readStream(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        var data: [1][]u8 = .{limit.slice(try w.writableSliceGreedy(1))};
        const n = try readVec(r, &data);
        w.advance(n);
        return n;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const conn: *Connection = @alignCast(@fieldParentPtr("writer", w));
        conn.stamp(&conn.writing_since);
        defer conn.writing_since.store(0, .monotonic);
        const result = conn.io.operate(.{ .net_write = .{
            .socket_handle = conn.stream.socket.handle,
            .header = w.buffered(),
            .data = data,
            .splat = splat,
        } }) catch return error.WriteFailed;
        return w.consume(result.net_write catch return error.WriteFailed);
    }
};

// Every open connection, at most `workers.max_connections`. Idle ones each have a read in
// `batch`, all awaited at once by the reader task.
const Connections = struct {
    mutex: std.Io.Mutex = .init,
    // Signaled when a connection starts waiting.
    changed: std.Io.Condition = .init,
    // Signaled when a slot frees up.
    freed: std.Io.Condition = .init,
    // Initialized up to `used`: untouched slots cost no resident memory.
    slots: []Slot = &.{},
    used: u32 = 0,
    // Slots under `used` that are free again.
    free: std.ArrayList(u32) = .empty,
    // Slots whose connection started waiting, to add reads for.
    to_read: std.ArrayList(u32) = .empty,
    pending_reads: u32 = 0,
    storage: []std.Io.Operation.Storage = &.{},
    batch: std.Io.Batch = undefined,
    // How much of `storage` is in `batch`'s unused list; like `used`, it grows on demand.
    linked: u32 = 0,
    // Off: workers keep their connections.
    reader_running: bool = false,
    websockets: u32 = 0,
    max_websockets: u32 = 0,
    keepalive: std.Io.Duration = undefined,
    request_timeout: std.Io.Duration = undefined,
    next_sweep: std.Io.Timestamp = .zero,

    // How long a connection that starts waiting can go unread.
    const rearm: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake },
    };
    const sweep_interval: std.Io.Duration = .fromMilliseconds(100);

    const Slot = struct {
        state: enum { free, busy, waiting, reading } = .free,
        conn: *Connection = undefined,
        // When a waiting connection is shut down; null waits on.
        deadline: ?std.Io.Timestamp = null,
        expired: bool = false,
    };

    fn init(self: *Connections, gpa: std.mem.Allocator, options: struct {
        max: u16,
        max_websockets: u16,
        keepalive: std.Io.Duration,
        request_timeout: std.Io.Duration,
    }) !void {
        const n = @max(options.max, 1);
        self.slots = try gpa.alloc(Slot, n);
        errdefer gpa.free(self.slots);
        self.free = try .initCapacity(gpa, n);
        errdefer self.free.deinit(gpa);
        self.to_read = try .initCapacity(gpa, n);
        errdefer self.to_read.deinit(gpa);
        self.storage = try gpa.alloc(std.Io.Operation.Storage, n);
        self.resetBatch();
        self.max_websockets = options.max_websockets;
        self.keepalive = options.keepalive;
        self.request_timeout = options.request_timeout;
    }

    fn deinit(self: *Connections, gpa: std.mem.Allocator) void {
        gpa.free(self.storage);
        self.to_read.deinit(gpa);
        self.free.deinit(gpa);
        gpa.free(self.slots);
        self.* = .{};
    }

    // `Batch.init` without linking all of `storage`, which `link` does as slots are used.
    fn resetBatch(self: *Connections) void {
        self.linked = 0;
        self.batch = .{
            .storage = self.storage,
            .unused = .empty,
            .submitted = .empty,
            .pending = .empty,
            .completed = .empty,
            .userdata = null,
        };
    }

    // Puts `storage` up to and including `index` in the batch's unused list.
    fn link(self: *Connections, index: u32) void {
        while (self.linked <= index) : (self.linked += 1) {
            const added: std.Io.Operation.OptionalIndex = .fromIndex(self.linked);
            const tail = self.batch.unused.tail;
            self.storage[self.linked] = .{ .unused = .{ .prev = tail, .next = .none } };
            if (tail == .none) {
                self.batch.unused.head = added;
            } else {
                self.storage[tail.toIndex()].unused.next = added;
            }
            self.batch.unused.tail = added;
        }
    }

    fn stopReader(self: *Connections, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.reader_running = false;
    }

    // Waits for a free slot; null once `stopping`. The slot stays `.free` until
    // `assign` gives it its connection.
    fn reserve(self: *Connections, io: std.Io, stopping: *const std.atomic.Value(bool)) ?u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!stopping.load(.acquire)) {
            if (self.free.pop()) |i| return i;
            if (self.used < self.slots.len) {
                self.slots[self.used] = .{};
                self.used += 1;
                return self.used - 1;
            }
            self.freed.waitTimeout(io, &self.mutex, poll) catch {};
        }
        return null;
    }

    fn assign(self: *Connections, io: std.Io, slot: u32, conn: *Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.slots[slot] = .{ .state = .busy, .conn = conn };
        conn.slot = slot;
    }

    // Hands back a slot `reserve` gave that never got its connection.
    fn unreserve(self: *Connections, io: std.Io, slot: u32) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.free.appendAssumeCapacity(slot);
        self.freed.signal(io);
    }

    fn release(self: *Connections, io: std.Io, conn: *Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (conn.socket != null) self.websockets -= 1;
        self.slots[conn.slot].state = .free;
        self.free.appendAssumeCapacity(conn.slot);
        self.freed.signal(io);
    }

    fn reserveWebSocket(self: *Connections, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.websockets == self.max_websockets) return false;
        self.websockets += 1;
        return true;
    }

    fn releaseWebSocket(self: *Connections, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.websockets -= 1;
    }

    // Leaves `conn` to the reader, until its request is in or, idle, its keep-alive
    // runs out; false when the reader isn't running.
    fn watch(self: *Connections, io: std.Io, conn: *Connection) bool {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (!self.reader_running) return false;
            const deadline: ?std.Io.Timestamp = if (conn.socket != null)
                null
            else if (conn.head_since) |since|
                since.addDuration(self.request_timeout)
            else
                std.Io.Timestamp.now(io, .awake).addDuration(self.keepalive);
            self.slots[conn.slot] = .{ .state = .waiting, .conn = conn, .deadline = deadline };
            self.to_read.appendAssumeCapacity(conn.slot);
        }
        self.changed.signal(io);
        return true;
    }

    // Adds a read for each connection that started waiting. False, after a wait, when
    // there is nothing to await.
    fn submit(self: *Connections, io: std.Io, stopping: *const std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (stopping.load(.acquire)) return false;
        const now: std.Io.Timestamp = .now(io, .awake);
        if (now.compare(.gte, self.next_sweep)) {
            self.sweep(io, now);
            self.next_sweep = now.addDuration(sweep_interval);
        }
        while (self.to_read.pop()) |i| {
            const slot = &self.slots[i];
            self.link(i);
            self.batch.addAt(i, slot.conn.readOperation());
            slot.state = .reading;
            self.pending_reads += 1;
        }
        if (self.pending_reads > 0) return true;
        // Open connections still need sweeping; without any, `watch` or `shutdownAll` wakes it.
        const idle = self.used == self.free.items.len;
        self.changed.waitTimeout(io, &self.mutex, if (idle) .none else poll) catch {};
        return false;
    }

    // Shuts down connections waiting past their deadline, and those a read or write
    // has stalled on, which ends the read or write.
    fn sweep(self: *Connections, io: std.Io, now: std.Io.Timestamp) void {
        const now_ms = wrappingMs(now);
        const timeout_ms = std.math.lossyCast(i32, self.request_timeout.toMilliseconds());
        for (self.slots[0..self.used]) |*slot| {
            if (slot.state == .free or slot.expired) continue;
            const overdue = if (slot.deadline) |deadline|
                slot.state == .reading and deadline.compare(.lte, now)
            else
                false;
            if (overdue or slot.conn.stalled(now_ms, timeout_ms)) {
                slot.conn.stream.shutdown(io, .both) catch {};
                slot.expired = true;
            }
        }
    }

    fn take(self: *Connections, io: std.Io, index: u32) *Connection {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = &self.slots[index];
        slot.state = .busy;
        self.pending_reads -= 1;
        return slot.conn;
    }

    fn takeWaiting(self: *Connections, io: std.Io) ?*Connection {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.to_read.clearRetainingCapacity();
        for (self.slots[0..self.used]) |*slot| switch (slot.state) {
            .waiting, .reading => {
                if (slot.state == .reading) self.pending_reads -= 1;
                slot.state = .busy;
                return slot.conn;
            },
            .free, .busy => {},
        };
        return null;
    }

    // Ends every connection's reads and writes, so whoever holds it closes it.
    fn shutdownAll(self: *Connections, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.slots[0..self.used]) |slot| {
            if (slot.state != .free) slot.conn.stream.shutdown(io, .both) catch {};
        }
        self.changed.broadcast(io);
    }
};

const WebSocket = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    pinger: *Pipeline.Pinger,
    peer: Pipeline.Pinger.Peer,
    conn: *Connection,
    ws: std.http.Server.WebSocket,
    handlers: Pipeline.RouteHandlers,
    upgrade_data: ?[]const u8,
    write_mutex: std.Io.Mutex = .init,
    subscriber: Pipeline.PubSub.Subscriber = undefined,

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

    fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        pinger: *Pipeline.Pinger,
        conn: *Connection,
        ws: std.http.Server.WebSocket,
        handlers: Pipeline.RouteHandlers,
        upgrade_data: ?[]const u8,
    ) !*WebSocket {
        const self = try gpa.create(WebSocket);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .pinger = pinger,
            .peer = .{ .ctx = self, .ping = &ping, .drop = &drop },
            .conn = conn,
            .ws = ws,
            .handlers = handlers,
            .upgrade_data = if (upgrade_data) |data| try gpa.dupe(u8, data) else null,
        };
        // The handshake key lives in the request's arena.
        self.ws.key = "";
        self.subscriber = try .init(gpa, io, self, writeText);
        return self;
    }

    fn destroy(self: *WebSocket) void {
        self.pinger.remove(self.io, &self.peer);
        // Before the wait below, so the devtool can't start another write.
        if (comptime is_dev) Services.closed(&self.subscriber);
        self.subscriber.unsubscribeAll();
        if (self.upgrade_data) |data| self.gpa.free(data);
        self.gpa.destroy(self);
    }

    fn socket(self: *WebSocket) Pipeline.Socket {
        return .{
            .transport = .{ .userdata = @ptrCast(self), .vtable = &vtable },
            .attached = true,
        };
    }

    // Handles every message received so far. False once closed.
    fn readMessages(self: *WebSocket) bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        while (true) {
            if (self.skipPong() catch return false) {
                if (self.ws.input.bufferedLen() == 0) return true;
                continue;
            }
            const message = self.ws.readSmallMessage() catch |err| {
                switch (err) {
                    // Echoes a normal closure (1000).
                    error.ConnectionClose => self.write(&.{ 0x03, 0xe8 }, .connection_close) catch {},
                    // Past `websocket.max_message_size`: says so (1009) rather than just dropping it.
                    error.MessageOversize => self.write(&.{ 0x03, 0xf1 }, .connection_close) catch {},
                    else => {},
                }
                return false;
            };
            if (message.opcode == .ping) {
                self.write(message.data, .pong) catch return false;
            } else {
                const data: zx.websocket.Message = if (message.opcode == .binary)
                    .{ .binary = message.data }
                else
                    .{ .text = message.data };
                if (comptime is_dev) Services.exchanged(&self.subscriber, .in, data);
                self.handleMessage(&arena, data);
            }
            if (self.ws.input.bufferedLen() == 0) return true;
        }
    }

    // `readSmallMessage` skips it too, but then holds the worker until a message comes.
    fn skipPong(self: *WebSocket) !bool {
        const header = try self.ws.input.peekArray(2);
        const h0: std.http.Server.WebSocket.Header0 = @bitCast(header[0]);
        if (h0.opcode != .pong) return false;
        const len: usize = header[1] & 0x7f;
        if (len > 125) return error.InvalidControlFrame;
        const mask: usize = if (header[1] & 0x80 != 0) 4 else 0;
        try self.ws.input.discardAll(2 + mask + len);
        return true;
    }

    fn ping(ptr: *anyopaque) bool {
        const self = of(ptr);
        // Not behind a write that may be stuck.
        if (!self.write_mutex.tryLock()) return false;
        defer self.write_mutex.unlock(self.io);
        self.ws.writeMessage("", .ping) catch {};
        return true;
    }

    fn drop(ptr: *anyopaque) void {
        const self = of(ptr);
        self.conn.stream.shutdown(self.io, .both) catch {};
    }

    fn handleMessage(self: *WebSocket, arena: *std.heap.ArenaAllocator, message: zx.websocket.Message) void {
        const onMessage = self.handlers.socket orelse return;
        defer _ = arena.reset(.retain_capacity);
        onMessage(
            self.socket(),
            message,
            self.upgrade_data,
            self.gpa,
            arena.allocator(),
            self.io,
        );
    }

    fn write(self: *WebSocket, data: []const u8, opcode: std.http.Server.WebSocket.Opcode) !void {
        if (comptime is_dev) switch (opcode) {
            .text => Services.exchanged(&self.subscriber, .out, .{ .text = data }),
            .binary => Services.exchanged(&self.subscriber, .out, .{ .binary = data }),
            else => {},
        };
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        try self.ws.writeMessage(data, opcode);
    }

    fn of(ptr: ?*anyopaque) *WebSocket {
        return @ptrCast(@alignCast(ptr.?));
    }

    fn send(ptr: ?*anyopaque, message: zx.websocket.Message) anyerror!void {
        switch (message) {
            .text => |data| try of(ptr).write(data, .text),
            .binary => |data| try of(ptr).write(data, .binary),
        }
    }

    fn close(ptr: ?*anyopaque, code: u16) void {
        of(ptr).write(&std.mem.toBytes(std.mem.nativeToBig(u16, code)), .connection_close) catch {};
    }

    fn subscribe(ptr: ?*anyopaque, topic: []const u8) void {
        of(ptr).subscriber.subscribe(topic);
    }

    fn unsubscribe(ptr: ?*anyopaque, topic: []const u8) void {
        of(ptr).subscriber.unsubscribe(topic);
    }

    fn publish(ptr: ?*anyopaque, topic: []const u8, message: []const u8) usize {
        return Pipeline.PubSub.publish(&of(ptr).subscriber, topic, message);
    }

    fn isSubscribed(ptr: ?*anyopaque, topic: []const u8) bool {
        return of(ptr).subscriber.isSubscribed(topic);
    }

    fn setPublishToSelf(ptr: ?*anyopaque, value: bool) void {
        of(ptr).subscriber.publish_to_self = value;
    }

    fn writeText(ptr: *anyopaque, message: []const u8) anyerror!void {
        try of(ptr).write(message, .text);
    }
};

// A chunked body's last chunk and trailers are in, or it is malformed.
fn chunkedComplete(body: []const u8) bool {
    var rest = body;
    while (true) {
        const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse return false;
        const size_hex = std.mem.trim(u8, std.mem.sliceTo(rest[0..line_end], ';'), " \t");
        const size = std.fmt.parseInt(usize, size_hex, 16) catch return true;
        rest = rest[line_end + 2 ..];
        if (size == 0) {
            // No trailers, or all of them.
            return std.mem.startsWith(u8, rest, "\r\n") or
                std.mem.indexOf(u8, rest, "\r\n\r\n") != null;
        }
        if (rest.len < size +| 2) return false;
        rest = rest[size + 2 ..];
    }
}

// The WebSocket frames end on a frame boundary, or one can't fit in `capacity`.
fn framesComplete(bytes: []const u8, capacity: usize) bool {
    var rest = bytes;
    while (rest.len > 0) {
        if (rest.len < 2) return false;
        const len7 = rest[1] & 0x7f;
        const extended: usize = switch (len7) {
            126 => 2,
            127 => 8,
            else => 0,
        };
        if (rest.len < 2 + extended) return false;
        const payload: u64 = switch (len7) {
            126 => std.mem.readInt(u16, rest[2..4], .big),
            127 => std.mem.readInt(u64, rest[2..10], .big),
            else => len7,
        };
        const mask: usize = if (rest[1] & 0x80 != 0) 4 else 0;
        const frame = payload +| (2 + extended + mask);
        if (frame > capacity) return true;
        if (rest.len < frame) return false;
        rest = rest[@intCast(frame)..];
    }
    return true;
}

// Wrapping, to fit a 32-bit atomic: targets such as the ESP32-C3 lack 64-bit ones.
fn wrappingMs(t: std.Io.Timestamp) u32 {
    return @truncate(@as(u64, @bitCast(t.toMilliseconds())));
}

// Unblocks a listener's `accept` by connecting to it.
fn wake(io: std.Io, port: u16) void {
    if (zx.platform.isWasmServer()) return;
    const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return;
    const stream = address.connect(io, .{ .mode = .stream }) catch return;
    stream.close(io);
}

// Pipeline responses in std.http terms.
const response = struct {
    fn headers(arena: std.mem.Allocator, res: *Pipeline.Conn) ![]const std.http.Header {
        const out = try arena.alloc(std.http.Header, res.resp_headers.items.len);
        for (res.resp_headers.items, out) |header, *o| {
            o.* = .{ .name = header.name, .value = header.value };
        }
        return out;
    }

    fn chunk(body: *std.http.BodyWriter, data: []const u8) !void {
        if (data.len == 0) return;
        try body.writer.writeAll(data);
        try body.writer.flush();
        try body.flush();
    }
};
