const Config = @This();

const std = @import("std");
const zx = @import("../../../root.zig");

server: Server = .{},
cache: Cache = .{},
telemetry: Telemetry = .{},
queue: Queue = .{},

/// The app's `Io`, in place of `zx.io.of(init)`, e.g. another event loop's.
io: ?std.Io = null,

data_dir: ?[]const u8 = null,
static_dir: ?[]const u8 = null,

pub const Telemetry = struct {
    // Where spans go (`zx.telemetry`), replacing everything below.
    exporter: ?zx.Telemetry = null,
    // Null: access log in dev only, no query logging.
    console: ?zx.Telemetry.Console.Options = null,
    // OTLP export, e.g. `.{ .target = .{ .http = "http://localhost:4318" } }`; null reads
    // OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_SERVICE_NAME and OTEL_EXPORTER_OTLP_HEADERS.
    otlp: ?zx.Telemetry.Otlp.Options = null,
    // OTLP JSON-lines file the devtool reads; null reads ZIEX_TELEMETRY_FILE, else
    // `<data_dir>/telemetry/traces.jsonl` in dev.
    file: ?[]const u8 = null,
};

pub const Queue = struct {
    /// Stores of your own, each for the `QUEUE_URL` scheme it names.
    drivers: []const zx.Queue.Driver = &.{},
};

pub const Cache = struct {
    /// Entries kept in memory, of `zx.cache`, components and pages together; 0 turns caching off.
    max_size: u32 = 1000,
    /// Also keep entries in the data dir, across restarts. On edge they are always in `zx.kv`.
    persist: bool = false,
    default_ttl: std.Io.Duration = .fromSeconds(10),
};

pub const Server = struct {
    /// Deprecated: This needs to be configured via the `PORT` env variable. Will be removed in a future release.
    port: ?u16 = null,
    /// Deprecated: This needs to be configured via the `HOST` env variable. Will be removed in a future release.
    address: ?[]const u8 = null,
    /// `server_httpz` only.
    unix_path: ?[]const u8 = null,
    workers: Worker = .{},
    request: Request = .{},
    response: Response = .{},
    timeout: Timeout = .{},
    thread_pool: ThreadPool = .{},
    websocket: Websocket = .{},

    pub const ThreadPool = struct {
        /// `null` resolves to `std.Thread.getCpuCount()` at App init
        count: ?u16 = null,
        /// Pending jobs before accept/enqueue applies backpressure. On std, connections
        /// waiting to be accepted.
        backlog: u32 = 500,
        /// Each worker's buffer, where request arenas start before using the heap.
        buffer_size: usize = 2 * 1024 * 1024,
    };

    pub const Worker = struct {
        count: u16 = 1,
        max_connections: u16 = 8_192,
        min_connections: u16 = 64,
        large_buffer_count: u16 = 16,
        large_buffer_size: u32 = 65536,
        retain_allocated_bytes: usize = 8192,
    };

    pub const Request = struct {
        lazy_read_size: ?usize = null,
        max_body_size: usize = 1_048_576,
        buffer_size: ?usize = null,
        max_header_count: usize = 32,
        max_param_count: usize = 10,
        max_query_count: usize = 32,
        max_form_count: usize = 20,
        max_multiform_count: usize = 20,
    };

    pub const Response = struct {
        max_header_count: usize = 16,
        /// std only: the connection's write buffer and each streamed page's chunk.
        /// Null: 8 KiB and 16 KiB.
        buffer_size: ?usize = null,
    };

    pub const Timeout = struct {
        /// How long a request may take to arrive, and the longest wait on one read or
        /// write of a connection. Null on std: 10 s.
        request: ?std.Io.Duration = null,
        /// On std, idle keep-alive connections are closed after this long. Null on std: 10 s.
        keepalive: ?std.Io.Duration = null,
        request_count: ?usize = null,
    };

    pub const Websocket = struct {
        /// std only: WebSockets open at once, within `workers.max_connections`; more get 503.
        /// Null: `workers.max_connections`.
        max_connections: ?u16 = null,
        /// How often to ping each socket. One that sent nothing since the last ping is closed.
        /// Null: 45 s; zero turns it off.
        ping_interval: ?std.Io.Duration = null,
        max_message_size: ?usize = null,
        small_buffer_size: ?usize = null,
        small_buffer_pool: ?usize = null,
        large_buffer_size: ?usize = null,
        large_buffer_pool: ?u16 = null,
        /// `server_httpz` only: accept compressed messages. Sent ones are never compressed.
        compression: bool = false,
        compression_retain_writer: bool = true,
        compression_write_threshold: ?usize = null,
    };
};
