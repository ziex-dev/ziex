const App = @This();

const std = @import("std");
const builtin = @import("builtin");
const app_opts = @import("app_opts");

const zx = @import("../../root.zig");
const constants = @import("constants.zig");
const sig = @import("../../util/sig.zig");
const Devtool = @import("App/Server/Devtool.zig");

const platform = zx.platform;

pub const mode = std.meta.stringToEnum(Mode, app_opts.cli_command) orelse .@"--";
pub const base_path = app_opts.app_base_path;

pub const Config = @import("App/Config.zig");
pub const Router = @import("App/Router.zig");
pub const Server = @import("App/Server.zig");
pub const Client = @import("App/Client.zig");
pub const Wasm = Server.Wasm;

server: Server = .failing,
alloc: std.mem.Allocator = undefined,
config: Config = .{},
// `config.io`, else `zx.io.of(inita)`.
io: ?std.Io = null,

default_create: ?*const fn (userdata: ?*anyopaque) anyerror!Server = null,
default_destroy: ?*const fn (userdata: ?*anyopaque, alloc: std.mem.Allocator) void = null,
default_userdata: ?*anyopaque = null,

pub fn init(inita: zx.Init, alloc: std.mem.Allocator, config: Config, app_ctx: anytype) !App {
    const H = @TypeOf(app_ctx);
    const io = config.io orelse zx.io.of(inita);
    zx.io.setDefault(io);
    const cfg = try resolveOptions(alloc, inita, io, config);

    switch (zx.platform.role) {
        .client => return .{
            .server = Client.server(),
            .alloc = alloc,
            .config = cfg,
            .io = io,
        },
        .server => switch (zx.platform.isWasmServer()) {
            true => return .{
                .server = Wasm.server(inita),
                .alloc = alloc,
                .config = cfg,
                .io = io,
            },
            false => {
                const State = struct {
                    io: std.Io,
                    config: Config,
                    app_ctx: H,
                    inita: zx.Init,
                    alloc: std.mem.Allocator,

                    fn create(userdata: ?*anyopaque) anyerror!Server {
                        const self: *@This() = @ptrCast(@alignCast(userdata.?));
                        const std_server = try Server.Std.Backend(H).init(self.io, self.alloc, self.config, self.app_ctx, self.inita);
                        return std_server.server();
                    }

                    fn destroy(userdata: ?*anyopaque, gpa: std.mem.Allocator) void {
                        const self: *@This() = @ptrCast(@alignCast(userdata.?));
                        gpa.destroy(self);
                    }
                };

                const state = try alloc.create(State);
                state.* = .{
                    .io = io,
                    .config = cfg,
                    .app_ctx = app_ctx,
                    .inita = inita,
                    .alloc = alloc,
                };

                return .{
                    .server = .failing,
                    .alloc = alloc,
                    .config = cfg,
                    .io = io,
                    .default_create = &State.create,
                    .default_destroy = &State.destroy,
                    .default_userdata = state,
                };
            },
        },
    }
}

pub fn start(self: *App) !void {
    try self.ensureServer();
    if (comptime zx.platform.role == .server and !zx.platform.isWasmServer() and mode != .static) self.server.info();
    self.startJobs();
    defer stopJobs();

    const arm_signals = comptime builtin.optimize == .debug and
        zx.platform.os != .freestanding and
        zx.platform.os != .wasi;
    if (arm_signals) {
        armSignal(self, struct {
            fn call(ctx: *anyopaque) void {
                const app: *App = @ptrCast(@alignCast(ctx));
                app.server.stop();
            }
        }.call, self.io);
        defer disarmSignal();
        try self.server.start();
        return;
    }

    try self.server.start();
}

pub fn stop(self: App) void {
    self.server.stop();
}

pub fn deinit(self: *App) void {
    self.clearDefaultFactory();
    self.server.deinit();
    release(self.alloc);
    assertNoLeaks();
}

pub fn info(self: App) void {
    self.server.info();
}

fn ensureServer(self: *App) !void {
    // Set by the app to another backend, such as `server_httpz`.
    if (self.server.vtable != &Server.failing_vtable) {
        self.clearDefaultFactory();
        return;
    }
    const create = self.default_create orelse return error.AppUnavailable;
    const userdata = self.default_userdata;
    self.server = try create(userdata);
    self.clearDefaultFactory();
}

fn clearDefaultFactory(self: *App) void {
    if (self.default_destroy) |destroy| {
        if (self.default_userdata) |userdata| {
            destroy(userdata, self.alloc);
        }
    }
    self.default_create = null;
    self.default_destroy = null;
    self.default_userdata = null;
}

pub fn armSignal(instance: *anyopaque, on_stop: *const fn (ctx: *anyopaque) void, io: ?std.Io) void {
    stop_ctx = instance;
    stop_fn = on_stop;
    stopping.store(false, .release);
    sig.install(onSignal) catch {};
    if (!zx.platform.isWasmServer() and stop_on_eof) if (io) |i| {
        eof_watch = .{ .io = i, .future = i.concurrent(stopOnStdinEof, .{i}) catch return };
    };
}

/// `zx dev` closes our stdin to stop us: unlike signals, that works on Windows.
fn stopOnStdinEof(io: std.Io) void {
    var buf: [256]u8 = undefined;
    while (true) _ = std.Io.File.stdin().readStreaming(io, &.{&buf}) catch |err| {
        if (err == error.Canceled) return;
        break;
    };
    onSignal(.TERM);
}

pub fn disarmSignal() void {
    // Cancel before `release` tears the `Io` down.
    if (eof_watch) |*w| {
        w.future.cancel(w.io);
        eof_watch = null;
    }
    sig.uninstall();
    stop_ctx = null;
    stop_fn = null;
}

pub fn release(alloc: std.mem.Allocator) void {
    freeResolved(alloc);
    @import("io.zig").deinitDefault();
}

pub fn assertNoLeaks() void {
    if (comptime zx.platform.os == .wasi or zx.platform.os == .freestanding) return;
    if (builtin.optimize != .debug) return;
    const leaked = debug_allocator.deinit() != 0;
    // `zx dev` shows the leak report; a panic trace would bury it.
    if (mode != .dev) std.debug.assert(!leaked);
}

var stop_on_eof = false;
var eof_watch: ?struct { io: std.Io, future: std.Io.Future(void) } = null;
var stopping: std.atomic.Value(bool) = .init(false);
var stop_ctx: ?*anyopaque = null;
var stop_fn: ?*const fn (ctx: *anyopaque) void = null;

fn onSignal(_: std.posix.SIG) void {
    if (stopping.swap(true, .acq_rel)) return;
    if (stop_fn) |f| if (stop_ctx) |ctx| {
        if (App.mode != .dev and App.mode != .static) std.debug.print("\nShutting down...\n", .{});
        f(ctx);
    };
}

var debug_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 100 });

// Debug client: DebugAllocator over SafeAllocator, since `detectLeaks` must not tear
// it down (the client never deinits).
var client_debug_allocator: std.heap.DebugAllocator(.{ .backing_allocator_zeroes = false, .enable_memory_limit = true }) = .{ .backing_allocator = std.heap.wasm_allocator };

/// Debug client: logs live allocations (no stack traces on wasm); returns their count.
pub fn detectLeaks() usize {
    return client_debug_allocator.detectLeaks();
}

/// Debug client: bytes currently allocated.
pub fn liveBytes() usize {
    return client_debug_allocator.total_requested_bytes;
}

/// The client's allocator, and the one to pass to `App.init` on a server that has an
/// OS heap. Without one (bare metal), `App.init` takes the board's.
pub const allocator = switch (zx.platform.role) {
    .client => if (builtin.optimize == .debug)
        client_debug_allocator.allocator()
    else
        std.heap.wasm_allocator,
    .server => if (zx.platform.isWasm())
        std.heap.wasm_allocator
    else if (zx.platform.isBareMetal())
        @compileError("no OS heap on this target: pass an allocator to App.init")
    else switch (builtin.optimize) {
        .debug => debug_allocator.allocator(),
        .fast, .safe, .small => std.heap.smp_allocator,
    },
};

var kv: zx.Kv = undefined;
var cache: zx.Cache = undefined;
var db: zx.Db = undefined;

var kv_fs: zx.Kv.Fs = undefined;
var cache_fs: zx.Kv.Fs = undefined;
var cache_ready = false;

const AiProvider = if (app_opts.feat_ai_server) std.meta.stringToEnum(zx.Ai.Provider, app_opts.ai_provider).?.Type() else void;
var ai_provider: AiProvider = undefined;

const FlagProvider = if (app_opts.feat_flag_server) std.meta.stringToEnum(zx.Flag.Provider, app_opts.flag_provider).?.Type() else void;
var flag_provider: FlagProvider = undefined;
var flag_env: if (app_opts.feat_flag_server) std.heap.ArenaAllocator else void = undefined;

const EmailBackend = if (app_opts.feat_email_server) switch (std.meta.stringToEnum(zx.Email.Provider, app_opts.email_provider).?) {
    .resend => zx.Email.Resend,
    .smtp => if (wasm_server) zx.Email.Memory else zx.Email.Smtp,
    .wasm => if (wasm_server) zx.Email.Wasm else zx.Email.Memory,
    .memory => zx.Email.Memory,
} else void;
var email_backend: EmailBackend = undefined;
var email_env: if (app_opts.feat_email_server) std.heap.ArenaAllocator else void = undefined;

const BucketBackend = if (app_opts.feat_bucket_server) switch (@as(zx.Bucket.Provider, if (app_opts.bucket_provider) |p|
    std.meta.stringToEnum(zx.Bucket.Provider, p).?
else if (wasm_server) .wasm else .fs)) {
    .s3 => zx.Bucket.S3,
    .wasm, .fs => if (wasm_server) zx.Bucket.Wasm else zx.Bucket.Fs,
} else void;
var bucket_backend: BucketBackend = undefined;
var bucket_env: if (app_opts.feat_bucket_server) std.heap.ArenaAllocator else void = undefined;

// Ours to close, even if the app replaces `zx.queue`.
var opened_queue: ?zx.Queue = null;
var queue_runner: if (app_opts.feat_queue_server and !wasm_server) ?zx.Queue.Runner else void = if (app_opts.feat_queue_server and !wasm_server) null else {};

const wasm_server = zx.platform.isWasmServer();
var secrets_env: ?zx.Secrets.Env = null;
var secrets_wasm: if (wasm_server) zx.Secrets.Wasm else void = if (wasm_server) .{} else {};
var secrets_stores: if (wasm_server) [2]zx.Secrets else void = undefined;
var secrets_chain: if (wasm_server) zx.Secrets.Chain else void = undefined;

const Resolved = struct {
    data_dir: ?[]const u8 = null,
    static_dir: ?[]const u8 = null,
    db_url: ?[]const u8 = null,
    kv_subdir: ?[]const u8 = null,
    cache_subdir: ?[]const u8 = null,
    host: ?[]const u8 = null,
    ai_api_key: ?[]const u8 = null,
    ai_base_url: ?[]const u8 = null,
};

var resolved: Resolved = .{};
// Feature ==> zx.telemetry
const Tel = struct {
    var console: zx.Telemetry.Console = .{};
    var otlp_http: ?*zx.Telemetry.Otlp = null;
    var otlp_file: ?*zx.Telemetry.Otlp = null;
    var default_file: ?[]const u8 = null;
    var exporters: [3]zx.Telemetry = undefined;
    var fanout: zx.Telemetry.Fanout = .{ .exporters = &.{} };
    // Env values the exporters borrow.
    var env: [4]?[]const u8 = @splat(null);
};

fn resolveOptions(alloc: std.mem.Allocator, inita: zx.Init, io: std.Io, config: Config) !Config {
    var cfg = config;

    // Feature ==> zx.secrets; first, so `.env` files feed every `envVar` below.
    if (comptime zx.platform.role == .server) try initSecrets(alloc, inita, io);

    if (app_opts.server_port) |p| cfg.server.port = p;
    if (app_opts.server_address) |a| cfg.server.address = a;

    const rootdir_env = envVar(alloc, "ZIEX_ROOT_DIR");
    const data_dir_env = envVar(alloc, "ZIEX_DATA_DIR");
    const static_dir_env = envVar(alloc, "ZIEX_STATIC_DIR");
    const port_env = envVar(alloc, "PORT");
    const host_env = envVar(alloc, "HOST");
    if (envVar(alloc, "ZIEX_STOP_ON_EOF")) |s| {
        alloc.free(s);
        stop_on_eof = true;
    }

    defer if (rootdir_env) |s| alloc.free(s);
    defer if (data_dir_env) |s| alloc.free(s);
    defer if (static_dir_env) |s| alloc.free(s);
    defer if (port_env) |s| alloc.free(s);

    const rootdir = rootdir_env orelse constants.default_rootdir;
    const data_dir = try std.Io.Dir.path.join(alloc, &.{ rootdir, data_dir_env orelse constants.default_data_dir });
    const static_dir = try std.Io.Dir.path.join(alloc, &.{ rootdir, static_dir_env orelse constants.default_static_dir });
    const port = if (port_env) |pe| std.fmt.parseInt(u16, pe, 10) catch return error.InvalidPort else cfg.server.port;

    cfg.data_dir = data_dir;
    cfg.static_dir = static_dir;
    cfg.server.port = port;
    if (host_env) |h| {
        cfg.server.address = h;
        resolved.host = h;
    }

    // Feature ==> zx.telemetry; before anything that records spans.
    if (comptime zx.platform.role == .server) initTelemetry(alloc, io, cfg, data_dir);

    if (comptime zx.platform.isWasm()) {
        const wasm_kv_enabled = if (wasm_server) app_opts.feat_kv_server else app_opts.feat_kv_client;

        // Feature ==> zx.db (host binding, server-side only)
        if (comptime app_opts.feat_sqlite_server) {
            if (wasm_server) try initDb(alloc, io, null);
        }

        // Feature ==> zx.kv: files in the data dir on plain WASI, else the host's binding.
        if (comptime wasm_kv_enabled and wasm_server and Wasm.Host.stdio) {
            const kv_subdir = try std.Io.Dir.path.join(alloc, &.{ data_dir, "kv" });
            kv_fs = .{ .io = io, .subdir = kv_subdir };
            kv = kv_fs.kv();
            zx.kv = kv;
            resolved.kv_subdir = kv_subdir;
        } else if (comptime wasm_kv_enabled) {
            var kv_wasm = zx.Kv.Wasm{};
            zx.kv = kv_wasm.kv();
        }

        // Feature ==> zx.cache (`@caching`): memory in front of `zx.kv`.
        if (comptime app_opts.feat_cache_server and wasm_server and wasm_kv_enabled) if (cfg.cache.max_size > 0) {
            cache = try zx.Cache.init(alloc, io, zx.kv, .{ .max_size = cfg.cache.max_size });
            zx.cache = cache;
            cache_ready = true;
        };

        // Feature ==> zx.ai
        if (comptime app_opts.feat_ai_server) {
            if (wasm_server) initAi(alloc, io);
        }

        // Feature ==> zx.flag
        if (comptime app_opts.feat_flag_server) {
            if (wasm_server) initFlag(alloc, io);
        }

        // Feature ==> zx.email
        if (comptime app_opts.feat_email_server) {
            if (wasm_server) initEmail(alloc, io);
        }

        // Feature ==> zx.bucket
        if (comptime app_opts.feat_bucket_server) {
            if (wasm_server) try initBucket(alloc, io, data_dir);
        }

        // Feature ==> zx.queue
        if (comptime app_opts.feat_queue_server) {
            if (wasm_server) try initQueue(alloc, io, cfg);
        }

        if (comptime wasm_server) initDevtoolStorage();

        return cfg;
    }

    // Native target is always server-side from here on.

    // Feature ==> zx.kv (filesystem backend)
    if (comptime app_opts.feat_kv_server) {
        const kv_subdir = try std.Io.Dir.path.join(alloc, &.{ data_dir, "kv" });
        kv_fs = .{ .io = io, .subdir = kv_subdir };
        kv = kv_fs.kv();
        zx.kv = kv;
        resolved.kv_subdir = kv_subdir;
    }

    // Feature ==> zx.cache: memory, in front of the filesystem with `persist`
    if (comptime app_opts.feat_cache_server) if (cfg.cache.max_size > 0) {
        if (cfg.cache.persist) {
            const cache_subdir = try std.Io.Dir.path.join(alloc, &.{ data_dir, "cache" });
            cache_fs = .{ .io = io, .subdir = cache_subdir };
            resolved.cache_subdir = cache_subdir;
        }
        cache = try zx.Cache.init(alloc, io, if (cfg.cache.persist) cache_fs.kv() else null, .{ .max_size = cfg.cache.max_size });
        zx.cache = cache;
        cache_ready = true;
    };

    // Feature ==> zx.db (sqlite, postgres or mysql backend)
    if (comptime app_opts.feat_sqlite_server or app_opts.feat_pg_server or app_opts.feat_mysql_server) {
        try initDb(alloc, io, data_dir);
    }

    // Feature ==> zx.ai
    if (comptime app_opts.feat_ai_server) initAi(alloc, io);

    // Feature ==> zx.flag
    if (comptime app_opts.feat_flag_server) initFlag(alloc, io);

    // Feature ==> zx.email
    if (comptime app_opts.feat_email_server) initEmail(alloc, io);

    // Feature ==> zx.bucket
    if (comptime app_opts.feat_bucket_server) try initBucket(alloc, io, data_dir);

    // Feature ==> zx.queue
    if (comptime app_opts.feat_queue_server) try initQueue(alloc, io, cfg);

    resolved.data_dir = data_dir;
    resolved.static_dir = static_dir;
    initDevtoolStorage();
    // Last, over the services set up above. Edge servers don't answer the devtool, so they keep theirs.
    if (comptime mode == .dev) Devtool.Services.start(io, .{
        .data_dir = data_dir,
        .email = app_opts.feat_email_server,
        .flag = app_opts.feat_flag_server,
    });

    if (cfg.server.thread_pool.count == null) {
        const cpus = if (comptime zx.platform.os == .freestanding)
            1
        else
            std.Thread.getCpuCount() catch 1;
        cfg.server.thread_pool.count = @intCast(@max(cpus, 1));
    }

    return cfg;
}

fn initSecrets(alloc: std.mem.Allocator, inita: zx.Init, io: std.Io) !void {
    if (comptime zx.platform.isWasmServer() and !Wasm.Host.stdio) {
        secrets_env = try .fromHost(alloc);
    } else {
        const minimal: std.process.Init.Minimal = if (@TypeOf(inita) == std.process.Init) inita.minimal else inita;
        secrets_env = try .fromEnviron(alloc, minimal.environ);
    }
    const env = &secrets_env.?;

    if (comptime wasm_server) {
        secrets_stores = .{ env.secrets(), secrets_wasm.secrets() };
        secrets_chain = .{ .stores = &secrets_stores };
        zx.secrets = secrets_chain.secrets();
        return;
    }

    // `.env` files live in the project (cwd), not `ZIEX_ROOT_DIR`, which the CLI points at `zig-out`.
    const env_mode = env.map.get("ZIEX_ENV") orelse if (App.mode == .dev) "development" else "production";
    try env.load(io, .{ .mode = env_mode });
    zx.secrets = env.secrets();
}

fn initAi(alloc: std.mem.Allocator, io: std.Io) void {
    resolved.ai_api_key = envVar(alloc, AiProvider.Env.api_key.key());
    resolved.ai_base_url = envVar(alloc, AiProvider.Env.base_url.key());
    ai_provider = .{
        .io = io,
        .api_key = resolved.ai_api_key,
        .base_url = resolved.ai_base_url orelse AiProvider.default_base_url,
    };
    zx.ai = ai_provider.ai().traced(zx.telemetry.trace(io));
}

fn initFlag(alloc: std.mem.Allocator, io: std.Io) void {
    flag_env = .init(alloc);
    const env = flag_env.allocator();
    flag_provider = switch (FlagProvider) {
        zx.Flag.Ofrep => .{
            .io = io,
            .base_url = envVar(env, zx.Flag.Ofrep.Env.url.key()) orelse "",
            .api_key = envVar(env, zx.Flag.Ofrep.Env.api_key.key()),
        },
        zx.Flag.Flagship => .{
            .io = io,
            .binding = envVar(env, zx.Flag.Flagship.Env.binding.key()) orelse zx.Flag.Flagship.default_binding,
            .base_url = envVar(env, zx.Flag.Flagship.Env.base_url.key()) orelse zx.Flag.Flagship.default_base_url,
            .account_id = envVar(env, zx.Flag.Flagship.Env.account_id.key()),
            .app_id = envVar(env, zx.Flag.Flagship.Env.app_id.key()),
            .api_token = envVar(env, zx.Flag.Flagship.Env.api_token.key()),
        },
        zx.Flag.Kv => if (app_opts.feat_kv_server) .{ .store = zx.kv } else @compileError("the .kv flag provider needs the .kv server feature"),
        else => unreachable,
    };
    zx.flag = flag_provider.flag();
}

fn initEmail(alloc: std.mem.Allocator, io: std.Io) void {
    email_env = .init(alloc);
    const env = email_env.allocator();

    if (comptime EmailBackend == zx.Email.Resend) {
        email_backend = .{
            .io = io,
            .api_key = envVar(env, zx.Email.Resend.Env.api_key.key()),
            .base_url = envVar(env, zx.Email.Resend.Env.base_url.key()) orelse zx.Email.Resend.default_base_url,
        };
    } else if (comptime EmailBackend == zx.Email.Smtp) {
        const tls_name = envVar(env, zx.Email.Smtp.Env.tls.key());
        email_backend = .{
            .io = io,
            .host = envVar(env, zx.Email.Smtp.Env.host.key()) orelse "",
            .port = parsePort(envVar(env, zx.Email.Smtp.Env.port.key())) orelse zx.Email.Smtp.default_port,
            .username = envVar(env, zx.Email.Smtp.Env.username.key()),
            .password = envVar(env, zx.Email.Smtp.Env.password.key()),
            .tls_mode = if (tls_name) |n| zx.Email.Smtp.parseTls(n) orelse .starttls else .starttls,
        };
    } else if (comptime EmailBackend == zx.Email.Wasm) {
        email_backend = .{ .binding = envVar(env, zx.Email.Wasm.Env.binding.key()) orelse "default" };
    } else if (comptime EmailBackend == zx.Email.Memory) {
        email_backend = .init(alloc, io);
        email_backend.log = true;
    } else unreachable;

    zx.email = email_backend.email();
}

fn initBucket(alloc: std.mem.Allocator, io: std.Io, data_dir: []const u8) !void {
    bucket_env = .init(alloc);
    const env = bucket_env.allocator();

    if (comptime BucketBackend == zx.Bucket.S3) {
        bucket_backend = .{
            .io = io,
            .access_key_id = s3EnvVar(env, .access_key_id) orelse "",
            .secret_access_key = s3EnvVar(env, .secret_access_key) orelse "",
            .session_token = s3EnvVar(env, .session_token) orelse "",
            .region = s3EnvVar(env, .region) orelse "",
            .endpoint = s3EnvVar(env, .endpoint) orelse "",
            .bucket_name = s3EnvVar(env, .bucket_name) orelse "",
        };
    } else if (comptime BucketBackend == zx.Bucket.Wasm) {
        bucket_backend = .{ .binding = envVar(env, zx.Bucket.Wasm.Env.binding.key()) orelse "default" };
    } else if (comptime BucketBackend == zx.Bucket.Fs) {
        const root = try std.Io.Dir.path.join(env, &.{ data_dir, "bucket" });
        bucket_backend = .{ .io = io, .root = root };
    } else unreachable;

    zx.bucket = bucket_backend.bucket();
}

// QUEUE_URL, else memory (or only the bindings that queue files name, on a wasm server).
fn initQueue(alloc: std.mem.Allocator, io: std.Io, cfg: Config) !void {
    const url = envVar(alloc, "QUEUE_URL");
    defer if (url) |s| alloc.free(s);
    if (comptime wasm_server) if (url == null) {
        if (comptime !zx.Queue.jobs.allNameBinding(zx.Queue.jobs.registered())) {
            std.log.warn("zx.queue: QUEUE_URL is not set; expected binding://<name>", .{});
        }
        zx.queue = zx.Queue.Wasm.unbound;
        return;
    };

    // Not the URL itself in logs: it may hold a password.
    const uri = std.Uri.parse(url orelse "memory:") catch return invalidQueueUrl(error.InvalidUrl);
    zx.queue = zx.Queue.open(alloc, io, uri, cfg.queue.drivers) catch |err| return invalidQueueUrl(err);
    opened_queue = zx.queue;
}

fn invalidQueueUrl(err: anyerror) anyerror {
    const expected = if (wasm_server) "binding://<name>" else "memory: or db:<table>";
    std.log.err("zx.queue: invalid QUEUE_URL ({t}); expected " ++ expected ++ ", or the scheme of a driver in `.queue.drivers`", .{err});
    return err;
}

fn startJobs(self: *App) void {
    if (comptime !app_opts.feat_queue_server or wasm_server or mode == .static) return;
    queue_runner = .{
        .gpa = self.alloc,
        .io = self.io orelse return,
        .queue = &zx.queue,
        .execute = &zx.Queue.jobs.executeRegistered,
    };
    queue_runner.?.start();
}

fn stopJobs() void {
    if (comptime !app_opts.feat_queue_server or wasm_server) return;
    if (queue_runner) |*runner| runner.stop();
    queue_runner = null;
}

fn initTelemetry(alloc: std.mem.Allocator, io: std.Io, cfg: Config, data_dir: ?[]const u8) void {
    const t = cfg.telemetry;
    if (t.exporter) |e| {
        zx.telemetry = e;
        return;
    }
    var n: usize = 0;

    // `zx dev` logs a wasm server's requests, from its host's telemetry.
    Tel.console.options = t.console orelse .{ .http = mode == .dev and !wasm_server };
    Tel.exporters[n] = Tel.console.telemetry();
    n += 1;

    const service_name = telemetryEnv(alloc, 1, "OTEL_SERVICE_NAME") orelse "ziex";
    const http_options: ?zx.Telemetry.Otlp.Options = t.otlp orelse blk: {
        const endpoint = telemetryEnv(alloc, 0, "OTEL_EXPORTER_OTLP_ENDPOINT") orelse break :blk null;
        break :blk .{
            .target = .{ .http = endpoint },
            .service_name = service_name,
            .headers = telemetryEnv(alloc, 2, "OTEL_EXPORTER_OTLP_HEADERS") orelse "",
        };
    };
    if (http_options) |o| if (zx.Telemetry.Otlp.init(alloc, io, o)) |otlp| {
        Tel.otlp_http = otlp;
        Tel.exporters[n] = otlp.telemetry();
        n += 1;
    } else |err| warnTelemetry(o.target, err);

    const file_path: ?[]const u8 = t.file orelse telemetryEnv(alloc, 3, "ZIEX_TELEMETRY_FILE") orelse blk: {
        if (mode != .dev or wasm_server or !app_opts.feat_telemetry_file) break :blk null;
        const dir = data_dir orelse break :blk null;
        Tel.default_file = std.Io.Dir.path.join(alloc, &.{ dir, "telemetry", "traces.jsonl" }) catch null;
        break :blk Tel.default_file;
    };
    if (file_path) |path| {
        // Short interval: the devtool reads the file while you browse.
        if (zx.Telemetry.Otlp.init(alloc, io, .{ .target = .{ .file = path }, .service_name = service_name, .interval = .fromMilliseconds(200) })) |otlp| {
            Tel.otlp_file = otlp;
            Tel.exporters[n] = otlp.telemetry();
            n += 1;
            Devtool.telemetry_file = path;
        } else |err| warnTelemetry(.{ .file = path }, err);
    }

    if (n == 1) {
        zx.telemetry = Tel.exporters[0];
        return;
    }
    Tel.fanout = .{ .exporters = Tel.exporters[0..n] };
    zx.telemetry = Tel.fanout.telemetry();
}

// What the devtool's Storage panel can't tell from `zx.db`, `zx.kv` and `zx.cache` themselves.
fn initDevtoolStorage() void {
    if (mode != .dev) return;
    Devtool.Storage.env = .{
        .data_dir = resolved.data_dir,
        .kv_dir = resolved.kv_subdir,
        .cache_dir = resolved.cache_subdir,
        .engine = if (resolved.db_url) |url| engine: {
            const uri = std.Uri.parse(url) catch break :engine null;
            break :engine switch (zx.Db.Backend.fromScheme(uri.scheme) orelse break :engine null) {
                .sqlite => .sqlite,
                .postgres => .postgres,
                .mysql => .mysql,
                .binding => .d1,
            };
        } else null,
    };
}

fn warnTelemetry(target: zx.Telemetry.Otlp.Target, err: anyerror) void {
    const to = switch (target) {
        inline else => |to| to,
    };
    if (err == error.TransportDisabled) {
        std.log.warn("zx.telemetry: exporting to {s} needs `.features.telemetry.server.{t}` in build.zig", .{ to, target });
    } else {
        std.log.warn("zx.telemetry: not exporting to {s} ({t})", .{ to, err });
    }
}

fn telemetryEnv(alloc: std.mem.Allocator, slot: usize, name: []const u8) ?[]const u8 {
    const v = envVar(alloc, name) orelse return null;
    if (v.len == 0) {
        alloc.free(v);
        return null;
    }
    Tel.env[slot] = v;
    return v;
}

fn deinitTelemetry(alloc: std.mem.Allocator) void {
    zx.telemetry = .none;
    Devtool.telemetry_file = null;
    if (Tel.otlp_http) |o| o.deinit();
    Tel.otlp_http = null;
    if (Tel.otlp_file) |o| o.deinit();
    Tel.otlp_file = null;
    if (Tel.default_file) |p| alloc.free(p);
    Tel.default_file = null;
    for (&Tel.env) |*v| if (v.*) |s| {
        alloc.free(s);
        v.* = null;
    };
}

// DATABASE_URL, else sqlite at `<data_dir>/db/default.db` (or none on a wasm server).
// Sqlite and wasm connect on first use; postgres/mysql connect here.
fn initDb(alloc: std.mem.Allocator, io: std.Io, data_dir: ?[]const u8) !void {
    const db_url = envVar(alloc, "DATABASE_URL") orelse blk: {
        if (comptime wasm_server) {
            std.log.warn("zx.db: DATABASE_URL is not set; expected binding://<name>", .{});
            return;
        }
        if (comptime !app_opts.feat_sqlite_server) {
            std.log.err("zx.db: DATABASE_URL is not set", .{});
            return error.MissingDatabaseUrl;
        }
        const db_path = try std.Io.Dir.path.join(alloc, &.{ data_dir.?, "db", "default.db" });
        defer alloc.free(db_path);
        break :blk try alloc.print("sqlite:{f}", .{std.fmt.alt(std.Uri.Component{ .raw = db_path }, .formatPath)});
    };
    errdefer alloc.free(db_url);

    // Not the URL itself in logs: it may hold a password.
    const uri = std.Uri.parse(db_url) catch return invalidDbUrl(error.InvalidUrl);
    zx.Db.check(alloc, uri) catch |err| return invalidDbUrl(err);
    zx.db = try zx.Db.open(alloc, io, uri, .{ .telemetry = zx.telemetry });
    resolved.db_url = db_url;
}

fn invalidDbUrl(err: anyerror) anyerror {
    std.log.err("zx.db: invalid DATABASE_URL ({s}); expected sqlite:<path>, sqlite::memory:, postgres://..., mysql://... or binding://<name>", .{@errorName(err)});
    return err;
}

fn s3EnvVar(alloc: std.mem.Allocator, name: zx.Bucket.S3.Env) ?[]const u8 {
    return envVar(alloc, name.key()) orelse envVar(alloc, name.fallbackKey());
}

fn freeResolved(alloc: std.mem.Allocator) void {
    if (resolved.host) |s| alloc.free(s);
    resolved.host = null;

    // Feature ==> zx.telemetry
    if (comptime zx.platform.role == .server) deinitTelemetry(alloc);

    // Feature ==> zx.secrets
    if (secrets_env) |*env| {
        zx.secrets = .failing;
        env.deinit();
        secrets_env = null;
    }

    Devtool.Storage.env = .{};
    if (comptime mode == .dev and !wasm_server) Devtool.Services.stop();

    // Feature ==> zx.queue; before the database it may use.
    if (comptime app_opts.feat_queue_server) {
        zx.queue = .failing;
        if (opened_queue) |q| q.deinit();
        opened_queue = null;
    }

    if (resolved.data_dir == null) return;

    // Feature ==> zx.db (sqlite, postgres or mysql backend)
    if (comptime app_opts.feat_sqlite_server or app_opts.feat_pg_server or app_opts.feat_mysql_server) {
        if (resolved.db_url) |s| {
            zx.db.deinit();
            alloc.free(s);
        }
    }

    // Feature ==> zx.cache
    if (comptime app_opts.feat_cache_server) {
        if (cache_ready) {
            zx.cache.deinit();
            zx.cache = .failing;
            cache_ready = false;
        }
        if (resolved.cache_subdir) |s| alloc.free(s);
    }

    // Feature ==> zx.kv
    if (comptime app_opts.feat_kv_server) {
        if (resolved.kv_subdir) |s| alloc.free(s);
    }

    // Feature ==> zx.ai
    if (comptime app_opts.feat_ai_server) {
        zx.ai = .failing;
        if (resolved.ai_api_key) |s| alloc.free(s);
        if (resolved.ai_base_url) |s| alloc.free(s);
    }

    // Feature ==> zx.flag
    if (comptime app_opts.feat_flag_server) {
        zx.flag = .failing;
        flag_env.deinit();
    }

    // Feature ==> zx.email
    if (comptime app_opts.feat_email_server) {
        zx.email = .failing;
        if (comptime EmailBackend == zx.Email.Memory) email_backend.deinit();
        email_env.deinit();
    }

    // Feature ==> zx.bucket
    if (comptime app_opts.feat_bucket_server) {
        zx.bucket = .failing;
        bucket_env.deinit();
    }

    if (resolved.static_dir) |s| alloc.free(s);
    if (resolved.data_dir) |s| alloc.free(s);
    resolved = .{};
}

fn envVar(alloc: std.mem.Allocator, name: []const u8) ?[]const u8 {
    return zx.secrets.get(alloc, name) catch null;
}

fn parsePort(text: ?[]const u8) ?u16 {
    return std.fmt.parseInt(u16, text orelse return null, 10) catch null;
}

pub const Route = struct {
    path: []const u8,
    page: ?type = null,
    layout: ?type = null,
    notfound: ?type = null,
    @"error": ?type = null,
    route: ?type = null,
    proxy: ?type = null,
};

pub const Mode = enum { dev, serve, static, @"--" };
