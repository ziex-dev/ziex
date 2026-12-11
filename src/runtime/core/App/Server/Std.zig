/// App.Server.Std - experimental server backend using std.http.Server.
const Std = @This();

const std = @import("std");
const builtin = @import("builtin");
const app_opts = @import("app_opts");

const zx = @import("../../../../root.zig");
const Server = @import("../Server.zig");
const Pipeline = @import("Pipeline.zig");

pub const token = "ziex/std";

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
        io: std.Io,
        config: Pipeline.Config,
        app_ctx: H,
        app_ctx_ptr: *Ctx,
        address: std.Io.net.IpAddress,
        tcp: ?std.Io.net.Server = null,
        shutting_down: std.atomic.Value(bool) = .init(false),
        port: u16,
        inner_port: ?u16 = null,
        outer_port: ?u16 = null,

        worker_count: u32 = 0,
        queue_cap: u32 = 0,
        queue_buf: []*Connection = &.{},
        queue_head: u32 = 0,
        queue_len: u32 = 0,
        queue_mu: std.Io.Mutex = .init,
        queue_not_empty: std.Io.Condition = .init,
        queue_not_full: std.Io.Condition = .init,
        workers: std.Io.Group = .init,
        // No concurrency available: connections are served on the accept loop.
        serve_inline: bool = false,
        connections: Connections = .{},

        pub fn init(io: std.Io, allocator: std.mem.Allocator, config: Pipeline.Config, app_ctx: H, inita: anytype) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const port: u16 = config.server.port orelse app_opts.server_port orelse Pipeline.defaults.port;
            const address_str = config.server.address orelse app_opts.server_address orelse Pipeline.defaults.address;

            const worker_count: u32 = @max(@as(u32, config.server.thread_pool.count orelse 1), 1);

            self.* = .{
                .allocator = allocator,
                .io = io,
                .config = config,
                .app_ctx = app_ctx,
                .app_ctx_ptr = if (H == void) undefined else if (@typeInfo(H) == .pointer) app_ctx else &self.app_ctx,
                .address = Pipeline.net.address(address_str, port),
                .port = port,
                .inner_port = Pipeline.net.port(allocator, inita, .inner),
                .outer_port = Pipeline.net.port(allocator, inita, .outer),
                .worker_count = worker_count,
            };

            return self;
        }

        pub fn deinit(self: *Self) void {
            self.stop();
            self.allocator.destroy(self);
        }

        pub fn stop(self: *Self) void {
            if (self.shutting_down.swap(true, .acq_rel)) return;
            if (self.tcp) |*tcp| {
                if (comptime builtin.os.tag == .windows) {
                    http.wake(self.io, self.inner_port orelse self.port);
                } else {
                    const listener: std.Io.net.Stream = .{ .socket = tcp.socket };
                    listener.shutdown(self.io, .both) catch {
                        http.wake(self.io, self.inner_port orelse self.port);
                    };
                }
            }
            self.connections.shutdownAll(self.io);
            self.wakeQueueWaiters();
        }

        pub fn start(self: *Self) !void {
            self.shutting_down.store(false, .release);
            var bind_address = self.address;
            if (self.inner_port) |inner_port| {
                bind_address = std.Io.net.IpAddress.parse("127.0.0.1", inner_port) catch bind_address;
            }

            self.tcp = bind_address.listen(self.io, .{
                .reuse_address = true,
                // Connections past `workers.max_conn` wait to be accepted, up to this many.
                .kernel_backlog = @intCast(@min(self.config.server.thread_pool.backlog, std.Io.net.default_kernel_backlog)),
            }) catch |err| switch (err) {
                error.AddressInUse => {
                    Pipeline.net.busy(bind_address.getPort());
                    return err;
                },
                else => return err,
            };
            defer {
                if (self.tcp) |*s| {
                    s.deinit(self.io);
                    self.tcp = null;
                }
            }

            const work = try self.startWorkers();
            defer self.shutdownWorkers();
            if (work) self.workerMain() else self.acceptConnections();
        }

        fn acceptConnections(self: *Self) void {
            const tcp = &self.tcp.?;
            while (!self.shutting_down.load(.acquire)) {
                const stream = tcp.accept(self.io) catch continue;
                // Waits for a free slot; refused only when out of memory.
                const conn = self.open(stream) orelse continue;
                if (self.serve_inline) {
                    self.serveHttp(conn, &.{});
                } else {
                    self.enqueue(conn) catch {
                        self.closeConnection(conn);
                        return;
                    };
                }
            }
        }

        fn open(self: *Self, stream: std.Io.net.Stream) ?*Connection {
            if (self.shutting_down.load(.acquire)) {
                stream.close(self.io);
                return null;
            }
            const conn = Connection.create(self.allocator, self.io, stream, .{
                .recv = self.config.server.request.buffer_size orelse 8192,
                .send = self.config.server.response.buffer_size orelse 8192,
            }) catch {
                stream.close(self.io);
                return null;
            };
            if (!self.connections.reserve(self.io, conn, &self.shutting_down)) {
                conn.destroy(self.allocator, self.io);
                return null;
            }
            return conn;
        }

        fn closeConnection(self: *Self, conn: *Connection) void {
            self.connections.release(self.io, conn);
            if (conn.socket) |socket| {
                if (socket.handlers.socket_close) |close_fn| {
                    close_fn(socket.socket(), socket.upgrade_data, self.allocator, self.io);
                }
                socket.destroy();
            }
            conn.destroy(self.allocator, self.io);
        }

        // True when the caller is to run a worker: its stack is the one the app sizes
        // itself, so it takes the heaviest task and the rest can run on small stacks.
        fn startWorkers(self: *Self) !bool {
            try self.connections.init(self.allocator, .{
                .max = @min(self.config.server.workers.max_conn, Connections.max_slots),
                .max_websockets = self.config.server.websocket.max_connections orelse 64,
                .keepalive = self.config.server.timeout.keepalive,
            });
            errdefer self.connections.deinit(self.allocator);
            // Room for every open connection, so queueing one never waits.
            self.queue_cap = @intCast(self.connections.slots.len);
            self.queue_buf = try self.allocator.alloc(*Connection, self.queue_cap);
            self.queue_head = 0;
            self.queue_len = 0;

            self.workers = .init;
            var spawned: u32 = 0;
            while (spawned + 1 < self.worker_count) : (spawned += 1) {
                self.workers.concurrent(self.io, workerMain, .{self}) catch break;
            }
            // Set before any connection is accepted; without the reader, workers keep their connections.
            self.connections.running = true;
            self.workers.concurrent(self.io, readConnections, .{self}) catch {
                self.connections.running = false;
            };
            if (self.workers.concurrent(self.io, acceptConnections, .{self})) |_| return true else |_| {}

            // No task to accept on: the caller accepts, and serves too if no worker started.
            self.serve_inline = spawned == 0;
            if (self.serve_inline) self.connections.running = false;
            return false;
        }

        fn shutdownWorkers(self: *Self) void {
            self.shutting_down.store(true, .release);
            self.connections.shutdownAll(self.io);
            self.wakeQueueWaiters();
            self.workers.await(self.io) catch {};

            // Close whatever is still queued.
            while (true) {
                self.queue_mu.lockUncancelable(self.io);
                const conn = self.pop();
                self.queue_mu.unlock(self.io);
                self.closeConnection(conn orelse break);
            }

            self.connections.deinit(self.allocator);
            if (self.queue_buf.len != 0) {
                self.allocator.free(self.queue_buf);
                self.queue_buf = &.{};
            }
        }

        fn wakeQueueWaiters(self: *Self) void {
            self.queue_mu.lockUncancelable(self.io);
            self.queue_not_empty.broadcast(self.io);
            self.queue_not_full.broadcast(self.io);
            self.queue_mu.unlock(self.io);
        }

        fn enqueue(self: *Self, conn: *Connection) error{ShuttingDown}!void {
            self.queue_mu.lockUncancelable(self.io);
            defer self.queue_mu.unlock(self.io);

            while (self.queue_len >= self.queue_cap) {
                if (self.shutting_down.load(.acquire)) return error.ShuttingDown;
                self.queue_not_full.waitTimeout(self.io, &self.queue_mu, .{
                    .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
                }) catch {};
            }
            if (self.shutting_down.load(.acquire)) return error.ShuttingDown;

            const idx = (self.queue_head + self.queue_len) % self.queue_cap;
            self.queue_buf[idx] = conn;
            self.queue_len += 1;
            self.queue_not_empty.signal(self.io);
        }

        fn dequeue(self: *Self) ?*Connection {
            self.queue_mu.lockUncancelable(self.io);
            defer self.queue_mu.unlock(self.io);

            while (self.queue_len == 0) {
                if (self.shutting_down.load(.acquire)) return null;
                self.queue_not_empty.waitTimeout(self.io, &self.queue_mu, .{
                    .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
                }) catch |err| if (err == error.Canceled) return null;
            }
            return self.pop();
        }

        // Caller holds `queue_mu`.
        fn pop(self: *Self) ?*Connection {
            if (self.queue_len == 0) return null;
            const conn = self.queue_buf[self.queue_head];
            self.queue_head = (self.queue_head + 1) % self.queue_cap;
            self.queue_len -= 1;
            self.queue_not_full.signal(self.io);
            return conn;
        }

        fn workerMain(self: *Self) void {
            // Where each request's arena starts, so rendering a page doesn't wait on (or
            // fragment) the shared heap.
            const reserved: []u8 = self.allocator.alloc(u8, self.config.server.thread_pool.buffer_size) catch &.{};
            defer self.allocator.free(reserved);
            while (self.dequeue()) |conn| {
                if (conn.socket) |socket| self.serveSocket(socket) else self.serveHttp(conn, reserved);
            }
        }

        // The shared reader: awaits every idle connection at once and hands each one
        // that receives data (or closes) to a worker.
        fn readConnections(self: *Self) void {
            const connections = &self.connections;
            while (!self.shutting_down.load(.acquire)) {
                if (!connections.submit(self.io)) continue;
                connections.batch.awaitConcurrent(self.io, .{
                    .duration = .{ .raw = .fromMilliseconds(Connections.rearm_ms), .clock = .awake },
                }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => break,
                    error.ConcurrencyUnavailable => {
                        std.log.warn("this std.Io can't await many reads: each connection keeps a worker", .{});
                        break;
                    },
                };
                while (connections.batch.next()) |done| self.dispatch(connections.take(self.io, done.index), done.result.net_read);
            }

            // From here on, workers wait on their connections themselves, or close them when stopping.
            connections.stop(self.io);
            connections.batch.cancel(self.io);
            while (connections.batch.next()) |done| self.dispatch(connections.take(self.io, done.index), done.result.net_read);
            while (connections.takeWaiting(self.io)) |conn| self.dispatch(conn, null);
        }

        fn dispatch(self: *Self, conn: *Connection, read: ?std.Io.Operation.NetRead.Result) void {
            if (read) |result| conn.received(result);
            self.enqueue(conn) catch self.closeConnection(conn);
        }

        // Serves requests until the connection closes, upgrades, or goes idle, when it
        // waits in the reader for the next one.
        fn serveHttp(self: *Self, conn: *Connection, reserved: []u8) void {
            while (!conn.closed and !self.shutting_down.load(.acquire)) {
                var request = conn.http.receiveHead() catch break;
                const persistent = request.head.keep_alive;
                switch (self.serveRequest(&request, conn, reserved) catch break) {
                    .upgraded => return self.serveSocket(conn.socket.?),
                    .keep_alive => if (!persistent) break,
                    .close => break,
                }
                if (conn.reader.interface.bufferedLen() == 0 and self.connections.watch(self.io, conn)) return;
            }
            self.closeConnection(conn);
        }

        // Handles what `socket` has received, then leaves it to the reader until more arrives.
        fn serveSocket(self: *Self, socket: *WebSocket) void {
            const conn = socket.conn;
            while (!conn.closed and !self.shutting_down.load(.acquire)) {
                if (conn.reader.interface.bufferedLen() == 0 and self.connections.watch(self.io, conn)) return;
                if (!socket.readMessages()) break;
            }
            self.closeConnection(conn);
        }

        /// Print the server info to the console: Ziex - v{version} | http://localhost:{port}
        pub fn info(self: *Self) void {
            const display_port = self.outer_port orelse self.port;
            Pipeline.net.banner(display_port, "");
        }

        pub fn server(self: *Self) Server {
            return .{ .userdata = self, .vtable = &vtable };
        }

        const vtable = Server.bind(Self);

        fn serveRequest(self: *Self, request: *std.http.Server.Request, conn: *Connection, reserved: []u8) !enum { keep_alive, close, upgraded } {
            // The worker's reserve first, then an arena of its own that starts small. An
            // arena over the reserve would grow past it in one block as big as the
            // reserve, which a fragmented heap may not have.
            var overflow = std.heap.ArenaAllocator.init(self.allocator);
            defer overflow.deinit();
            var reserved_first: ReservedFirst = .{ .reserved = .init(reserved), .backing = overflow.allocator() };
            const arena = reserved_first.allocator();

            const target = try arena.dupe(u8, request.head.target);
            const method = request.head.method;
            const upgrade = request.upgradeRequested();
            const ws_key: ?[]const u8 = switch (upgrade) {
                .websocket => |k| if (k) |key| try arena.dupe(u8, key) else null,
                else => null,
            };

            var header_entries: std.ArrayList(Pipeline.HeaderEntry) = .empty;
            var header_iter = request.iterateHeaders();
            while (header_iter.next()) |h| {
                header_entries.append(arena, .{
                    .name = try arena.dupe(u8, h.name),
                    .value = try arena.dupe(u8, h.value),
                }) catch {};
            }

            // A request without Content-Length or Transfer-Encoding has no body (RFC 9112 §6.3);
            // std.http would otherwise read the connection until EOF and stall.
            const has_body = request.head.content_length != null or request.head.transfer_encoding != .none;
            if (!has_body and ws_key == null) request.server.reader.state = .ready;

            const body: []const u8 = if (ws_key != null or !has_body)
                ""
            else if (request.readerExpectContinue(try arena.alloc(u8, self.config.server.request.buffer_size orelse 8192))) |body_reader|
                body_reader.allocRemaining(arena, .unlimited) catch ""
            else |_|
                "";

            var ctx: Request = .{
                .server = self,
                .request = request,
                .conn = conn,
                .arena = arena,
                .ws_key = ws_key,
            };

            const result = try Pipeline.serve(
                Pipeline.opts,
                Pipeline.context(Pipeline.opts, arena, self.allocator, self.io, self.config.server, @ptrCast(self.app_ctx_ptr)),
                method,
                target,
                header_entries.items,
                body,
                ctx.transport(),
                token,
            );

            if (ctx.upgraded) return .upgraded;
            return if (result.keep_http) .keep_alive else .close;
        }

        const Request = struct {
            server: *Self,
            request: *std.http.Server.Request,
            conn: *Connection,
            arena: std.mem.Allocator,
            ws_key: ?[]const u8,
            upgraded: bool = false,

            fn transport(self: *Request) Pipeline.Transport {
                return .{
                    .ptr = self,
                    .flush = &flush,
                    .write = &write,
                    .html = &html,
                    .ssr = &ssr,
                    .static = &static,
                    .upgrade = &upgrade,
                };
            }

            fn of(ptr: *anyopaque) *Request {
                return @ptrCast(@alignCast(ptr));
            }

            fn flush(ptr: *anyopaque, backend: *Pipeline.Conn) anyerror!void {
                const ctx = of(ptr);
                try respondBody(ctx.arena, ctx.request, backend, backend.bodySlice());
            }

            fn write(ptr: *anyopaque, backend: *Pipeline.Conn, body: []const u8) anyerror!void {
                const ctx = of(ptr);
                try respondBody(ctx.arena, ctx.request, backend, body);
            }

            fn html(ptr: *anyopaque, backend: *Pipeline.Conn, component: *Pipeline.Component) anyerror!void {
                const ctx = of(ptr);
                const headers = try http.headers(ctx.arena, backend);
                var body = try ctx.request.respondStreaming(try chunkBuffer(ctx), .{
                    .respond_options = .{
                        .status = http.status(backend.status),
                        .extra_headers = headers,
                    },
                });
                Pipeline.renderHtml(ctx.server.io, &body.writer, component, Pipeline.opts.base_path) catch {
                    try body.end();
                    return;
                };
                try body.end();
            }

            fn ssr(
                ptr: *anyopaque,
                backend: *Pipeline.Conn,
                shell: []const u8,
                async_components: []Pipeline.AsyncComponent,
            ) anyerror!void {
                const ctx = of(ptr);
                const headers = try http.headers(ctx.arena, backend);
                var body = try ctx.request.respondStreaming(try chunkBuffer(ctx), .{
                    .respond_options = .{
                        .status = http.status(backend.status),
                        .extra_headers = headers,
                    },
                });
                try http.chunk(&body, "<!DOCTYPE html>\n");
                try http.chunk(&body, shell);
                if (async_components.len > 0) {
                    try http.chunk(&body, Pipeline.ssr_bootstrap);
                    Pipeline.streamAsync(ctx.server.io, ctx.server.allocator, async_components, &body, http.chunk);
                }
                try body.end();
            }

            fn static(ptr: *anyopaque, pathname: []const u8, accept_encoding: []const u8) anyerror!bool {
                const ctx = of(ptr);
                const staticdir = ctx.server.config.staticdir orelse Pipeline.defaults.staticdir;
                const file = try Pipeline.Static.find(ctx.server.io, ctx.arena, staticdir, pathname, accept_encoding) orelse return false;
                var headers: [5]std.http.Header = undefined;
                var n: usize = 0;
                headers[n] = .{ .name = "Server", .value = token };
                n += 1;
                headers[n] = .{ .name = "Content-Type", .value = Pipeline.web.mime(pathname) };
                n += 1;
                if (file.gzip) {
                    headers[n] = .{ .name = "Content-Encoding", .value = "gzip" };
                    n += 1;
                }
                if (file.varies) {
                    headers[n] = .{ .name = "Vary", .value = "Accept-Encoding" };
                    n += 1;
                }
                if (file.immutable) {
                    headers[n] = .{ .name = "Cache-Control", .value = Pipeline.Static.cache_forever };
                    n += 1;
                }
                try ctx.request.respond(file.data, .{ .status = .ok, .extra_headers = headers[0..n] });
                return true;
            }

            fn upgrade(ptr: *anyopaque, handlers: Pipeline.RouteHandlers, upgrade_data: ?[]const u8) anyerror!void {
                const ctx = of(ptr);
                const key = ctx.ws_key orelse {
                    ctx.request.respond("Invalid WebSocket handshake", .{ .status = .bad_request }) catch {};
                    return;
                };

                const self = ctx.server;
                if (!self.connections.reserveWebSocket(self.io)) {
                    ctx.request.respond("Too many WebSocket connections", .{ .status = .service_unavailable }) catch {};
                    return;
                }
                errdefer self.connections.releaseWebSocket(self.io);

                var ws = try ctx.request.respondWebSocket(.{ .key = key });
                try ws.flush();
                const socket = try WebSocket.create(self.allocator, self.io, ctx.conn, ws, handlers, upgrade_data);
                ctx.conn.socket = socket;
                ctx.upgraded = true;

                if (handlers.socket_open) |open_fn| {
                    open_fn(socket.socket(), socket.upgrade_data, self.allocator, ctx.arena, self.io) catch {};
                }
            }
        };

        fn chunkBuffer(ctx: *Request) ![]u8 {
            return ctx.arena.alloc(u8, ctx.server.config.server.response.buffer_size orelse 16 * 1024);
        }

        fn respondBody(arena: std.mem.Allocator, request: *std.http.Server.Request, backend: *Pipeline.Conn, body: []const u8) !void {
            const headers = try http.headers(arena, backend);
            try request.respond(body, .{
                .status = http.status(backend.status),
                .extra_headers = headers,
            });
        }
    };
}

// Allocates from a reserved buffer, then from `backing` once it is used up.
const ReservedFirst = struct {
    reserved: std.heap.FixedBufferAllocator,
    backing: std.mem.Allocator,

    fn allocator(self: *ReservedFirst) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(ctx: *anyopaque) *ReservedFirst {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self = of(ctx);
        return std.heap.FixedBufferAllocator.alloc(&self.reserved, len, alignment, ret_addr) orelse
            self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self = of(ctx);
        if (self.reserved.ownsSlice(memory)) return std.heap.FixedBufferAllocator.resize(&self.reserved, memory, alignment, new_len, ret_addr);
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self = of(ctx);
        if (self.reserved.ownsSlice(memory)) return std.heap.FixedBufferAllocator.remap(&self.reserved, memory, alignment, new_len, ret_addr);
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self = of(ctx);
        if (self.reserved.ownsSlice(memory)) return std.heap.FixedBufferAllocator.free(&self.reserved, memory, alignment, ret_addr);
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

// An accepted connection. It lives on the heap so it can wait in `Connections`
// between requests or WebSocket messages instead of on a worker.
const Connection = struct {
    stream: std.Io.net.Stream,
    buffer: []u8,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    http: std.http.Server,
    // Set once upgraded.
    socket: ?*WebSocket = null,
    // Its place in `Connections`.
    slot: u32 = undefined,
    // The reader found it closed.
    closed: bool = false,
    // Where the reader's read lands: the read buffer, empty while waiting.
    read_vec: [1][]u8 = undefined,

    fn create(gpa: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, len: struct { recv: usize, send: usize }) !*Connection {
        const conn = try gpa.create(Connection);
        errdefer gpa.destroy(conn);
        const buffer = try gpa.alloc(u8, len.recv + len.send);
        conn.* = .{
            .stream = stream,
            .buffer = buffer,
            .reader = stream.reader(io, buffer[0..len.recv]),
            .writer = stream.writer(io, buffer[len.recv..]),
            .http = undefined,
        };
        conn.http = .init(&conn.reader.interface, &conn.writer.interface);
        return conn;
    }

    fn destroy(conn: *Connection, gpa: std.mem.Allocator, io: std.Io) void {
        conn.stream.close(io);
        gpa.free(conn.buffer);
        gpa.destroy(conn);
    }

    fn readOperation(conn: *Connection) std.Io.Operation {
        const r = &conn.reader.interface;
        std.debug.assert(r.bufferedLen() == 0);
        r.seek = 0;
        r.end = 0;
        conn.read_vec = .{r.buffer};
        return .{ .net_read = .{ .socket_handle = conn.stream.socket.handle, .data = &conn.read_vec } };
    }

    fn received(conn: *Connection, result: std.Io.Operation.NetRead.Result) void {
        const n = if (result) |r| r.data_len else |_| 0;
        if (n == 0) conn.closed = true else conn.reader.interface.end = n;
    }
};

const WebSocket = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    conn: *Connection,
    ws: std.http.Server.WebSocket,
    handlers: Pipeline.RouteHandlers,
    upgrade_data: ?[]const u8,
    write_mu: std.Io.Mutex = .init,
    subscriber: Pipeline.PubSub.Subscriber = undefined,

    fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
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
            .conn = conn,
            .ws = ws,
            .handlers = handlers,
            .upgrade_data = if (upgrade_data) |data| try gpa.dupe(u8, data) else null,
        };
        // The handshake key lives in the request's arena.
        self.ws.key = "";
        self.subscriber = .initFramed(gpa, io, self, onPublishFramed, onPublish);
        return self;
    }

    fn destroy(self: *WebSocket) void {
        self.subscriber.unsubscribeAll();
        if (self.upgrade_data) |data| self.gpa.free(data);
        self.gpa.destroy(self);
    }

    fn socket(self: *WebSocket) Pipeline.Socket {
        return .{ .transport = .{ .userdata = @ptrCast(self), .vtable = &vtable }, .attached = true };
    }

    // Handles every message received so far, blocking only for the rest of one that
    // has partly arrived, or for the next when none has. False once closed.
    fn readMessages(self: *WebSocket) bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        while (true) {
            const msg = self.ws.readSmallMessage() catch |err| {
                if (err == error.ConnectionClose) self.writeRaw(&.{ 0x03, 0xe8 }, .connection_close) catch {};
                return false;
            };
            if (msg.opcode == .ping) {
                self.writeRaw(msg.data, .pong) catch return false;
            } else if (self.handlers.socket) |socket_fn| {
                const message: zx.websocket.Message = if (msg.opcode == .binary) .{ .binary = msg.data } else .{ .text = msg.data };
                socket_fn(self.socket(), message, self.upgrade_data, self.gpa, arena.allocator(), self.io) catch {};
                _ = arena.reset(.retain_capacity);
            }
            if (self.ws.input.bufferedLen() == 0) return true;
        }
    }

    fn writeRaw(self: *WebSocket, data: []const u8, op: std.http.Server.WebSocket.Opcode) !void {
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        try self.ws.writeMessage(data, op);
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

    fn of(userdata: ?*anyopaque) *WebSocket {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn send(userdata: ?*anyopaque, message: zx.websocket.Message) anyerror!void {
        switch (message) {
            .text => |data| try of(userdata).writeRaw(data, .text),
            .binary => |data| try of(userdata).writeRaw(data, .binary),
        }
    }

    fn close(userdata: ?*anyopaque) void {
        of(userdata).writeRaw("", .connection_close) catch {};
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

    fn onPublishFramed(ctx: *anyopaque, framed: []const u8) anyerror!void {
        const self = of(ctx);
        self.write_mu.lockUncancelable(self.io);
        defer self.write_mu.unlock(self.io);
        try self.ws.output.writeAll(framed);
        try self.ws.output.flush();
    }

    fn onPublish(ctx: *anyopaque, message: []const u8) anyerror!void {
        try of(ctx).writeRaw(message, .text);
    }
};

// Every open connection, at most `workers.max_conn`. Idle ones each have a read in
// `batch`, all awaited at once by the reader task.
const Connections = struct {
    mu: std.Io.Mutex = .init,
    // Signaled when a connection starts waiting.
    changed: std.Io.Condition = .init,
    // Signaled when a slot frees up.
    freed: std.Io.Condition = .init,
    slots: []Slot = &.{},
    storage: []std.Io.Operation.Storage = &.{},
    batch: std.Io.Batch = undefined,
    // Not running: workers keep their connections.
    running: bool = false,
    websockets: u32 = 0,
    max_websockets: u32 = 0,
    // Idle HTTP connections are closed after this long.
    keepalive: ?std.Io.Duration = null,

    const max_slots = 1024;
    // How long a connection that starts waiting can go unread.
    const rearm_ms = 10;

    const Slot = struct {
        state: enum { free, busy, waiting, reading } = .free,
        conn: *Connection = undefined,
        // When it started waiting.
        since: std.Io.Timestamp = undefined,
        expired: bool = false,
    };

    fn init(self: *Connections, gpa: std.mem.Allocator, options: struct {
        max: u16,
        max_websockets: u16,
        keepalive: ?std.Io.Duration,
    }) !void {
        const n = @max(options.max, 1);
        self.slots = try gpa.alloc(Slot, n);
        errdefer gpa.free(self.slots);
        @memset(self.slots, .{});
        self.storage = try gpa.alloc(std.Io.Operation.Storage, n);
        self.batch = .init(self.storage);
        self.max_websockets = options.max_websockets;
        self.keepalive = options.keepalive;
    }

    fn deinit(self: *Connections, gpa: std.mem.Allocator) void {
        gpa.free(self.storage);
        gpa.free(self.slots);
        self.* = .{};
    }

    fn stop(self: *Connections, io: std.Io) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.running = false;
    }

    // Waits for a free slot; false once `stopping`.
    fn reserve(self: *Connections, io: std.Io, conn: *Connection, stopping: *const std.atomic.Value(bool)) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (!stopping.load(.acquire)) {
            for (self.slots, 0..) |*slot, i| if (slot.state == .free) {
                slot.* = .{ .state = .busy, .conn = conn };
                conn.slot = @intCast(i);
                return true;
            };
            self.freed.waitTimeout(io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
            }) catch {};
        }
        return false;
    }

    fn release(self: *Connections, io: std.Io, conn: *Connection) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (conn.socket != null) self.websockets -= 1;
        self.slots[conn.slot].state = .free;
        self.freed.signal(io);
    }

    fn reserveWebSocket(self: *Connections, io: std.Io) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.websockets == self.max_websockets) return false;
        self.websockets += 1;
        return true;
    }

    fn releaseWebSocket(self: *Connections, io: std.Io) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.websockets -= 1;
    }

    // Leaves `conn` to the reader; false when it isn't running.
    fn watch(self: *Connections, io: std.Io, conn: *Connection) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (!self.running) return false;
        self.slots[conn.slot] = .{ .state = .waiting, .conn = conn, .since = .now(io, .awake) };
        self.changed.signal(io);
        return true;
    }

    // Adds a read for each connection that started waiting, and shuts down HTTP ones
    // idle past `keepalive`, which ends their reads. False, after a short wait, when
    // there is nothing to await.
    fn submit(self: *Connections, io: std.Io) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const now: std.Io.Timestamp = .now(io, .awake);
        var reading = false;
        for (self.slots, 0..) |*slot, i| switch (slot.state) {
            .waiting => {
                self.batch.addAt(@intCast(i), slot.conn.readOperation());
                slot.state = .reading;
                reading = true;
            },
            .reading => {
                reading = true;
                const keepalive = self.keepalive orelse continue;
                if (slot.conn.socket != null or slot.expired) continue;
                if (slot.since.addDuration(keepalive).compare(.lte, now)) {
                    slot.conn.stream.shutdown(io, .both) catch {};
                    slot.expired = true;
                }
            },
            .free, .busy => {},
        };
        if (!reading) self.changed.waitTimeout(io, &self.mu, .{
            .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
        }) catch {};
        return reading;
    }

    fn take(self: *Connections, io: std.Io, index: u32) *Connection {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const slot = &self.slots[index];
        slot.state = .busy;
        return slot.conn;
    }

    fn takeWaiting(self: *Connections, io: std.Io) ?*Connection {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.slots) |*slot| switch (slot.state) {
            .waiting, .reading => {
                slot.state = .busy;
                return slot.conn;
            },
            .free, .busy => {},
        };
        return null;
    }

    // Ends every connection's reads and writes, so whoever holds it closes it.
    fn shutdownAll(self: *Connections, io: std.Io) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.slots) |slot| if (slot.state != .free) slot.conn.stream.shutdown(io, .both) catch {};
    }
};

/// std.http response bridging.
const http = struct {
    fn headers(arena: std.mem.Allocator, backend: *Pipeline.Conn) ![]const std.http.Header {
        const out = try arena.alloc(std.http.Header, backend.resp_headers.items.len);
        for (backend.resp_headers.items, 0..) |h, i| out[i] = .{ .name = h.name, .value = h.value };
        return out;
    }

    fn chunk(body: *std.http.BodyWriter, data: []const u8) !void {
        if (data.len == 0) return;
        try body.writer.writeAll(data);
        try body.writer.flush();
        try body.flush();
    }

    fn status(code: u16) std.http.Status {
        return @fromBackingInt(@intCast(@as(u10, @intCast(code))));
    }

    fn wake(io: std.Io, port: u16) void {
        if (comptime builtin.os.tag == .wasi) return;
        const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return;
        if (addr.connect(io, .{ .mode = .stream })) |s| {
            s.close(io);
        } else |_| {}
    }
};
