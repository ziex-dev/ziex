const std = @import("std");
const zx = @import("root.zig");
const app_opts = @import("app_opts");

const Allocator = std.mem.Allocator;
const Conn = zx.http.Conn;
const Router = zx.Router;

/// A server to run the same tests against.
pub const Backend = struct {
    name: []const u8,
    /// Null for `wasm`, which has no socket: requests go straight to the router.
    create: ?*const fn (allocator: Allocator, io: std.Io, config: zx.App.Config) anyerror!zx.App.Server = null,

    /// What an app gets without choosing one.
    pub const default: Backend = .of("std", zx.App.Server.Std);
    pub const wasm: Backend = .{ .name = "wasm" };

    /// `Adapter` is `zx.App.Server.Std` or a package such as `server_httpz`.
    pub fn of(comptime name: []const u8, comptime Adapter: type) Backend {
        return .{ .name = name, .create = struct {
            fn create(allocator: Allocator, io: std.Io, config: zx.App.Config) anyerror!zx.App.Server {
                const instance = try Adapter.Backend(void).init(io, allocator, config, {}, {});
                return instance.server();
            }
        }.create };
    }

    pub fn isTcp(self: Backend) bool {
        return self.create != null;
    }
};

var next_harness_port: std.atomic.Value(u16) = .init(19000);

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const FetchOptions = struct {
    method: zx.server.Request.Method = .GET,
    path: []const u8 = "/",
    headers: []const Header = &.{},
    payload: []const u8 = "",
    stream: ?*std.Io.net.Stream = null,
};

pub const FetchResult = struct {
    status: u16,
    body: []const u8,
    raw: []const u8 = "",
    headers: []const Header = &.{},
    arena: Allocator,

    pub fn deinit(self: *FetchResult) void {
        _ = self;
    }

    pub fn header(self: FetchResult, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const Harness = struct {
    backend: Backend,
    io: std.Io,
    allocator: Allocator,
    tcp: ?Tcp = null,
    // `zx.cache` is this harness's, as no `zx.App` set it up.
    owns_cache: bool = false,

    const Tcp = struct {
        server: zx.App.Server,
        thread: std.Thread,
        port: u16,
    };

    pub const StartOptions = struct {
        workers: zx.App.Config.Server.Worker = .{ .count = 1, .min_connections = 1, .max_connections = 8 },
        thread_pool: zx.App.Config.Server.ThreadPool = .{ .count = 1 },
        timeout: zx.App.Config.Server.Timeout = .{ .keepalive = .fromSeconds(2) },
        request: zx.App.Config.Server.Request = .{},
        websocket: zx.App.Config.Server.Websocket = .{},
        static_dir: ?[]const u8 = null,
    };

    pub fn start(backend: Backend, allocator: Allocator, io: std.Io, options: StartOptions) !Harness {
        var harness: Harness = .{
            .backend = backend,
            .io = io,
            .allocator = allocator,
        };
        const create = backend.create orelse return harness;
        if (app_opts.feat_cache_server and zx.cache.memory == null) {
            zx.cache = try .init(allocator, io, null, .{});
            harness.owns_cache = true;
        }
        errdefer harness.dropCache();

        const listen_port = nextFreePort(io);
        const config: zx.App.Config = .{
            .server = .{
                .port = listen_port,
                .address = "127.0.0.1",
                .workers = options.workers,
                .thread_pool = options.thread_pool,
                .timeout = options.timeout,
                .request = options.request,
                .websocket = options.websocket,
            },
            .static_dir = options.static_dir,
        };

        var server = try create(allocator, io, config);
        errdefer server.deinit();
        const thread = try std.Thread.spawn(.{}, struct {
            fn run(s: zx.App.Server) void {
                s.start() catch {};
            }
        }.run, .{server});
        errdefer {
            server.stop();
            thread.join();
        }

        try waitUntilListening(io, listen_port);
        harness.tcp = .{ .server = server, .thread = thread, .port = listen_port };
        return harness;
    }

    pub fn stop(self: *Harness) void {
        if (self.tcp) |*tcp| {
            // httpz can crash when stopped while it still closes connections.
            if (std.mem.eql(u8, self.backend.name, "httpz")) self.io.sleep(.fromMilliseconds(50), .awake) catch {};
            tcp.server.stop();
            tcp.thread.join();
            tcp.server.deinit();
            self.tcp = null;
        }
        self.dropCache();
    }

    fn dropCache(self: *Harness) void {
        if (!self.owns_cache) return;
        zx.cache.deinit();
        zx.cache = .failing;
        self.owns_cache = false;
    }

    pub fn connect(self: *const Harness) !std.Io.net.Stream {
        const tcp = self.tcp orelse return error.NotATcpBackend;
        return connectPort(self.io, tcp.port);
    }

    pub fn fetch(self: *Harness, arena: Allocator, options: FetchOptions) !FetchResult {
        return if (self.backend.isTcp()) self.fetchTcp(arena, options) else fetchWasm(self.io, arena, options);
    }

    fn fetchTcp(self: *Harness, arena: Allocator, options: FetchOptions) !FetchResult {
        const owned = options.stream == null;
        var stream = if (options.stream) |s| s.* else try self.connect();
        defer if (owned) stream.close(self.io);

        var req_buf: std.Io.Writer.Allocating = .init(arena);
        try writeRequest(&req_buf.writer, options);
        var writer = stream.writer(self.io, &.{});
        try writer.interface.writeAll(req_buf.written());
        try writer.interface.flush();

        var raw_buf: std.Io.Writer.Allocating = .init(arena);
        var scratch: [4096]u8 = undefined;
        while (!httpResponseComplete(raw_buf.written(), options.method, owned)) {
            const n = try readChunk(stream, self.io, &scratch);
            if (n == 0) break;
            try raw_buf.writer.writeAll(scratch[0..n]);
        }

        return try parseHttpResponse(arena, raw_buf.written());
    }
};

fn writeRequest(w: *std.Io.Writer, options: FetchOptions) !void {
    var connection: []const u8 = "close";
    var has_content_length = false;
    for (options.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "connection")) connection = h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "content-length")) has_content_length = true;
    }
    try w.print("{s} {s} HTTP/1.1\r\nHost: localhost\r\nConnection: {s}\r\n", .{
        @tagName(options.method),
        options.path,
        connection,
    });
    for (options.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (options.payload.len > 0 and !has_content_length) {
        try w.print("Content-Length: {d}\r\n", .{options.payload.len});
    }
    try w.writeAll("\r\n");
    if (options.payload.len > 0) try w.writeAll(options.payload);
}

fn parseHttpResponse(arena: Allocator, raw: []const u8) !FetchResult {
    const header_end = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.IncompleteResponse;
    const head = raw[0..header_end];
    const body = raw[header_end + 4 ..];

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = lines.next() orelse return error.IncompleteResponse;
    var status_parts = std.mem.tokenizeAny(u8, status_line, " ");
    _ = status_parts.next(); // HTTP/1.x
    const status_str = status_parts.next() orelse return error.InvalidStatus;
    const status = try std.fmt.parseInt(u16, status_str, 10);

    var headers: std.ArrayList(Header) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const sep = std.mem.findScalar(u8, line, ':') orelse continue;
        try headers.append(arena, .{
            .name = line[0..sep],
            .value = std.mem.trim(u8, line[sep + 1 ..], " \t"),
        });
    }

    return .{
        .status = status,
        .body = body,
        .raw = raw,
        .headers = try headers.toOwnedSlice(arena),
        .arena = arena,
    };
}

fn fetchWasm(io: std.Io, arena: Allocator, options: FetchOptions) !FetchResult {
    var conn = Conn.init(arena);
    defer conn.deinit();

    const path_only, const search = splitPath(options.path);
    conn.search = search;
    conn.body = options.payload;

    var header_entries: std.ArrayList(Conn.HeaderEntry) = .empty;
    for (options.headers) |h| {
        try header_entries.append(arena, .{ .name = h.name, .value = h.value });
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) conn.content_type = h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "cookie")) conn.cookie_header = h.value;
    }
    if (options.payload.len > 0 and conn.content_type.len == 0) {
        conn.content_type = "text/plain";
    }
    conn.headers = try header_entries.toOwnedSlice(arena);
    conn.route_match = Router.matchRoute(path_only, .{ .match = .exact });

    const request = conn.request(options.method, path_only, options.path);
    const response = conn.response();
    const http = conn.http();

    const result = try Router.handle(.{ .is_dev = false }, .{
        .http = http,
        .request = request,
        .response = response,
        .pathname = path_only,
        .method = options.method,
        .allocator = arena,
        .arena = arena,
        .io = io,
        .base_path = app_opts.app_base_path,
        .app_ctx = null,
        .socket = .{},
    });

    switch (result.outcome) {
        .response_ready => {},
        .component => |c| {
            var page = c.component;
            var aw: std.Io.Writer.Allocating = .init(arena);
            zx.App.Server.Handler.renderHtmlDocument(io, &aw.writer, &page, app_opts.app_base_path) catch {};
            conn.deferred_body = aw.written();
        },
        .not_found => |nf| {
            conn.status = 404;
            if (nf.component) |cmp| {
                var page = cmp;
                var aw: std.Io.Writer.Allocating = .init(arena);
                zx.App.Server.Handler.renderHtmlDocument(io, &aw.writer, &page, app_opts.app_base_path) catch {};
                conn.deferred_body = aw.written();
            } else {
                conn.deferred_body = "404 Not Found";
            }
        },
        .ws_upgraded => return error.UnexpectedWebsocketUpgrade,
        .aborted => |err| return err,
    }

    var out_headers: std.ArrayList(Header) = .empty;
    for (conn.resp_headers.items) |h| {
        try out_headers.append(arena, .{ .name = h.name, .value = h.value });
    }

    return .{
        .status = conn.status,
        .body = conn.bodySlice(),
        .headers = try out_headers.toOwnedSlice(arena),
        .arena = arena,
    };
}

fn splitPath(path: []const u8) struct { []const u8, []const u8 } {
    if (std.mem.findScalar(u8, path, '?')) |q| {
        return .{ path[0..q], path[q..] };
    }
    return .{ path, "" };
}

// Skips ports another process listens on, which would answer in our server's place.
fn nextFreePort(io: std.Io) u16 {
    while (true) {
        const port = next_harness_port.fetchAdd(1, .monotonic);
        const stream = connectPort(io, port) catch return port;
        stream.close(io);
    }
}

pub fn connectPort(io: std.Io, port: u16) !std.Io.net.Stream {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    return try address.connect(io, .{ .mode = .stream });
}

fn readChunk(stream: std.Io.net.Stream, io: std.Io, buf: []u8) !usize {
    var data: [1][]u8 = .{buf};
    const result = stream.readWithControl(io, &data, &.{}) catch |err| switch (err) {
        error.ConnectionResetByPeer => return 0,
        else => return err,
    };
    return result.data_len;
}

// `owned` connections close after the response, so a body sent to a HEAD request shows up.
fn httpResponseComplete(raw: []const u8, method: zx.server.Request.Method, owned: bool) bool {
    const header_end = std.mem.find(u8, raw, "\r\n\r\n") orelse return false;
    const head = raw[0..header_end];
    const body = raw[header_end + 4 ..];

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    if (method == .HEAD) return !owned;
    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "transfer-encoding:"))
            return std.mem.eql(u8, body, "0\r\n\r\n") or std.mem.endsWith(u8, body, "\r\n0\r\n\r\n");
        if (!std.ascii.startsWithIgnoreCase(line, "content-length:")) continue;
        const v = std.mem.trim(u8, line["content-length:".len..], " \t");
        const n = std.fmt.parseInt(usize, v, 10) catch return false;
        return body.len >= n;
    }
    return true;
}

fn waitUntilListening(io: std.Io, port: u16) !void {
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        if (connectPort(io, port)) |stream| {
            stream.close(io);
            return;
        } else |_| {
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
    return error.ServerDidNotStart;
}
