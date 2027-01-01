/// Configuration options for initializing a Ziex project in your build.zig.
///
/// This struct provides comprehensive control over how Ziex transpiles and builds
/// your website, including CLI configuration, experimental features, and plugin integration.
///
/// ## Usage Example
/// ```zig
/// const ziex_options: ziex.InitOptions = .{
///     .cli = .{
///         .steps = .{
///             .dev = "dev",
///             .serve = "serve",
///         },
///     },
/// };
/// _ = try ziex.init(b, exe, ziex_options);
/// ```
const Options = @This();

const std = @import("std");

const LazyPath = std.Build.LazyPath;

/// Configuration for the Ziex CLI executable and build steps.
pub const CliOptions = struct {
    /// Custom names for Ziex build steps.
    ///
    /// Configure which Zig build steps to create and what names to give them.
    /// Set any step to `null` to disable it.
    pub const Steps = struct {
        /// Step name for development mode with hot-reload (default: null/disabled)
        dev: ?[]const u8 = null,
        /// Step name for running the site in production build without hot-reload (default: "serve")
        serve: ?[]const u8 = null,
        /// Step name for building a static site, runs `zx build --static` (default: null/disabled)
        static: ?[]const u8 = null,
        /// Step name for bundling the website (default: null/disabled)
        bundle: ?[]const u8 = null,

        pub const default: Steps = .{ .dev = "dev", .serve = "serve" };
    };

    /// Path to the Ziex CLI executable.
    ///
    /// - If set: Uses the specified path (overrides PATH lookup and `build`)
    /// - If `null` and `build` is `null`: Prefer a matching `zx` on PATH, else
    ///   build the CLI from the Ziex dependency source
    /// - If `null` and `.build = .enabled`: Always build from source (skip PATH)
    path: ?LazyPath = null,

    /// Build the `zx` CLI from the Ziex dependency source instead of using a
    /// matching `zx` on PATH.
    ///
    /// `null` (default) prefers PATH when the version matches; `.build = .enabled`
    /// always compiles the host CLI (similar to `client.bindings.build`).
    /// Ignored when `path` is set.
    build: ?BuildOptions = null,

    /// Path to the Zig executable passed to the Ziex CLI as `--zig-path`.
    ///
    /// - If `null`: Uses `b.graph.zig_exe`
    /// - Otherwise: Uses the specified path
    zig_path: ?[]const u8 = null,

    /// Configuration for which build steps to create.
    ///
    /// If `null`, only the default "serve" step will be created.
    steps: ?Steps = .default,

    /// Optimize mode for the Ziex CLI executable.
    optimize: ?std.lang.Optimize = .fast,

    /// Log level for the Ziex CLI executable.
    log_level: ?std.log.Level = null,

    pub const BuildOptions = struct {
        pub const enabled: BuildOptions = .{};
    };
};

/// Configuration for the Ziex app directory.
pub const AppOptions = struct {
    pub const Server = struct {
        /// How the server receives requests and sends responses.
        pub const Transport = enum {
            /// `std` for native builds, `bindings` for `wasm32-freestanding`.
            auto,
            /// Native: `std.http.Server` with a fixed worker pool. For another server, such as
            /// `server_httpz` or `server_dusty`, set `app.server` before `app.start()`.
            std,
            /// `wasm32-freestanding`: the host's `__zx` bindings, as the ziex JS runtime provides on Cloudflare,
            /// Vercel and other edge hosts (KV, DB and other platform services included).
            bindings,
            /// `wasm32-wasi`, for any WASI runtime: the request in argv and stdin, the response on
            /// stdout as HTTP/1.1, and `zx.kv` as files in the data dir (`data/` under the
            /// preopened directory).
            stdio,
        };

        /// Defaults to `.auto`.
        transport: Transport = .auto,
    };

    pub const Static = struct {
        /// Builds the static files into the server, for targets without a file system.
        /// Sent straight from the binary, without a copy.
        embed: bool = false,
        /// Compresses static files at build time, for clients that accept it: `name.gz`
        /// beside each file on disk, or the embedded copy when `embed` is set. In order
        /// of preference: a client gets the first one it accepts.
        compress: []const Compression = &.{},

        pub const Compression = enum { gzip };
    };

    pub const FeatureOptions = struct {
        /// Embedded SQLite database, exposed at runtime as `zx.db`. Any `zx.client.Worker` can use
        /// `zx.Db.Sqlite` while this is set; only workers that do link it.
        pub const SqliteOptions = struct {
            pub const SqliteServerOptions = struct {
                pub const enabled: SqliteServerOptions = .{};
            };
            // In the browser, stored at `db/default.db` on the `fs` feature's file system (implied).
            pub const SqliteClientOptions = struct {
                pub const enabled: SqliteClientOptions = .{};
            };
            pub const enabled: SqliteOptions = .{ .server = .enabled };

            server: ?SqliteServerOptions = null,
            client: ?SqliteClientOptions = null,
            /// Link the system's SQLite (3.38 or newer) into the native app instead of building
            /// the bundled one. The machine the app runs on needs it too. Wasm always uses the
            /// bundled one.
            ///
            /// `zig build -fsys=sqlite3` and `-fno-sys=sqlite3` override this.
            system: bool = false,
        };

        /// Enable Postgres database client, available through `zx.Db.Postgres`.
        pub const PostgresOptions = struct {
            pub const PostgresServerOptions = struct {
                pub const enabled: PostgresServerOptions = .{};
            };
            pub const enabled: PostgresOptions = .{ .server = .enabled };

            server: ?PostgresServerOptions = null,
        };

        /// Enable MySQL/MariaDB database client, available through `zx.Db.Mysql`.
        pub const MysqlOptions = struct {
            pub const MysqlServerOptions = struct {
                pub const enabled: MysqlServerOptions = .{};
            };
            pub const enabled: MysqlOptions = .{ .server = .enabled };

            server: ?MysqlServerOptions = null,
        };

        /// Filesystem-backed key/value store, exposed at runtime as `zx.kv`.
        pub const KvOptions = struct {
            pub const KvServerOptions = struct {
                pub const enabled: KvServerOptions = .{};
            };
            pub const KvClientOptions = struct {
                pub const enabled: KvClientOptions = .{};
            };
            pub const enabled: KvOptions = .{ .server = .enabled, .client = .enabled };

            server: ?KvServerOptions = null,
            client: ?KvClientOptions = null,
        };

        // `std.Io.Dir`/`File` in the browser, persisted to OPFS. `Dir.cwd()` is its root.
        pub const FsOptions = struct {
            pub const FsClientOptions = struct {
                pub const enabled: FsClientOptions = .{};
            };
            pub const enabled: FsOptions = .{ .client = .enabled };

            client: ?FsClientOptions = null,
        };

        /// Filesystem-backed cache (used by component-level caching),
        /// exposed at runtime as `zx.cache`.
        pub const CacheOptions = struct {
            pub const CacheServerOptions = struct {
                pub const enabled: CacheServerOptions = .{};
            };
            pub const enabled: CacheOptions = .{ .server = .enabled };

            server: ?CacheServerOptions = null,
        };

        // `zx.ai`. Only the provider is a build option; key and base URL come from
        // env (`OPENAI_API_KEY`, `OPENAI_BASE_URL`, or the `ANTHROPIC_*` equivalents).
        // The model is passed per call.
        pub const AiOptions = struct {
            pub const Provider = enum { openai, anthropic };
            pub const AiServerOptions = struct {
                pub const enabled: AiServerOptions = .{};

                provider: Provider = .openai,
            };
            pub const enabled: AiOptions = .{ .server = .enabled };

            server: ?AiServerOptions = null,
        };

        pub const FlagOptions = struct {
            pub const Provider = enum { ofrep, flagship, kv };
            pub const FlagServerOptions = struct {
                pub const enabled: FlagServerOptions = .{};

                provider: Provider = .ofrep,
            };
            pub const enabled: FlagOptions = .{ .server = .enabled };

            server: ?FlagServerOptions = null,
        };

        pub const EmailOptions = struct {
            pub const Provider = enum { resend, smtp, wasm, memory };
            pub const EmailServerOptions = struct {
                pub const enabled: EmailServerOptions = .{};

                provider: Provider = .resend,
            };
            pub const enabled: EmailOptions = .{ .server = .enabled };

            server: ?EmailServerOptions = null,
        };

        pub const BucketOptions = struct {
            pub const Provider = enum { fs, wasm, s3 };
            pub const BucketServerOptions = struct {
                pub const enabled: BucketServerOptions = .{};

                provider: ?Provider = null,
            };
            pub const enabled: BucketOptions = .{ .server = .enabled };

            server: ?BucketServerOptions = null,
        };

        // `QUEUE_URL` picks where jobs wait.
        pub const QueueOptions = struct {
            pub const QueueServerOptions = struct {
                pub const enabled: QueueServerOptions = .{};
            };
            pub const enabled: QueueOptions = .{ .server = .enabled };

            server: ?QueueServerOptions = null,
        };

        /// Where the spans of `zx.telemetry` can be sent. A transport that is off isn't compiled in.
        pub const TelemetryOptions = struct {
            pub const TelemetryServerOptions = struct {
                pub const enabled: TelemetryServerOptions = .{};

                /// OTLP JSON lines, which the devtool reads. On by default in `zx dev`, else set
                /// `ZIEX_TELEMETRY_FILE`.
                file: bool = true,
                /// OTLP over HTTP, to `OTEL_EXPORTER_OTLP_ENDPOINT`.
                http: bool = false,
            };
            pub const enabled: TelemetryOptions = .{ .server = .enabled };

            server: ?TelemetryServerOptions = null,
        };

        pub const default = FeatureOptions{};

        sqlite: ?SqliteOptions = null,
        postgres: ?PostgresOptions = null,
        mysql: ?MysqlOptions = null,
        kv: ?KvOptions = null,
        cache: ?CacheOptions = null,
        fs: ?FsOptions = null,
        ai: ?AiOptions = null,
        flag: ?FlagOptions = null,
        email: ?EmailOptions = null,
        bucket: ?BucketOptions = null,
        queue: ?QueueOptions = null,
        telemetry: ?TelemetryOptions = .enabled,
    };

    pub const Tls = union(enum) {
        /// Zig's own TLS, without a C library.
        std,
        /// OpenSSL, or a library with its API, like BoringSSL or LibreSSL.
        openssl: OpenSsl,
        /// A module with the backend interface described in Ziex's `pkg/tls/src/tls.zig`,
        /// which it can import as `tls`.
        custom: *std.Build.Module,

        pub const OpenSsl = struct {
            pub const system: OpenSsl = .{};

            /// Directory with the library's `include` and `lib`.
            ///
            /// If `null`, the system's library is used, found with pkg-config if it's installed.
            prefix: ?LazyPath = null,
            /// Which of a shared and a static library to prefer.
            linkage: std.lang.LinkMode = .dynamic,
            /// Link Zig's libc++. A static BoringSSL needs it.
            link_libcpp: bool = false,
        };
    };

    /// Path to the Ziex app source directory.
    ///
    /// This directory should contain your `.zx` template files, layouts,
    /// and other app assets. Defaults to "app" if not specified in Options.
    path: ?LazyPath = null,

    /// Base path for all routes in your app (e.g. if your app is served from "/blog", set this to "/blog").
    ///
    /// This will be used to prefix all route URLs and asset paths in your app.
    /// If `null`, defaults to root path ("/").
    base_path: ?[]const u8 = null,

    /// HTTP server backend configuration.
    server: Server = .{},

    /// How the server sends the static dir (`public/`, `assets/` and the client build).
    static: Static = .{},

    /// Stylesheets of libraries: modules like an app's `style.zig`, with a
    /// `pub const prefix`. Link one with `zx.style.href(name)`.
    ///
    /// The app's own `style.zig` files need no option.
    styles: []const std.Build.Module.Import = &.{},

    /// Features that can be optionally enabled
    features: FeatureOptions = .default,

    /// What encrypts the connections to Postgres and MySQL.
    tls: Tls = .std,

    client: ClientOptions = .default,
};

pub const ClientOptions = struct {
    pub const WasmOptions = struct {
        pub const default: WasmOptions = .{ .link = true };
        pub const disabled: WasmOptions = .{ .link = false };

        /// simd128: Chrome 91, Firefox 89, Safari 16.4.
        pub const default_cpu_features = std.Target.wasm.featureSet(&.{.simd128});

        /// Optimize mode for the client wasm module and executable.
        ///
        /// When `null`, inherits the app executable's optimize mode.
        optimize: ?std.lang.Optimize = null,
        /// CPU of the client and web worker wasm, as in `std.Target.Query`.
        ///
        /// When `null`, the wasm32 default (`generic`).
        cpu_model: ?std.Target.Query.CpuModel = null,
        /// Features added to `cpu_model`, from `std.Target.wasm.featureSet`.
        ///
        /// When `null`, `default_cpu_features`; when set, replaces them.
        cpu_features_add: ?std.Target.Cpu.Feature.Set = null,
        /// Features removed after `cpu_features_add`, e.g.
        /// `std.Target.wasm.featureSet(&.{.simd128})` for browsers without wasm SIMD.
        cpu_features_sub: std.Target.Cpu.Feature.Set = .empty,
        link: bool = true,
    };
    /// Client-side JS bindings (`ziex` / wasm init script).
    pub const BindingsOptions = struct {
        pub const default: BindingsOptions = .{};
        pub const disabled: BindingsOptions = .{ .link = false };

        link: bool = true,

        /// URL for the client JS bindings script.
        ///
        /// When `null`, Ziex installs and injects the default hashed asset
        /// (`/assets/_/app.js` or `/assets/_/app.dev.js`).
        href: ?[]const u8 = null,

        /// Install the JS bindings package under `zig-out/<subdir>`.
        ///
        /// Ziex auto-injects bindings at runtime for normal server deployments,
        /// so this is `null` (no install) by default. Set it for platforms that
        /// need the package on disk (e.g. Vercel).
        install_subdir: ?[]const u8 = null,

        /// Build bindings from TypeScript (`pkg/ziex` via esbuild) instead of
        /// the prebuilt npm package. When set, enabled `AppOptions.features`
        /// are passed as esbuild defines so unused binding code is excluded
        /// from the bundle.
        ///
        /// `null` (default) uses the prebuilt package, except on a prerelease (`-dev`) of ziex will always builds from source
        /// `.build = .enabled` builds from source (`-Dfrom-source=true`). Additional fields
        /// (e.g. optimize) may be added later.
        build: ?BuildOptions = null,

        pub const BuildOptions = struct {
            pub const enabled: BuildOptions = .{};
        };
    };

    pub const default: ClientOptions = .{};
    pub const disabled: ClientOptions = .{ .bindings = .disabled, .wasm = .disabled };

    bindings: BindingsOptions = .default,
    wasm: WasmOptions = .default,
};

/// Experimental features that may change in future versions.
const ExperimentalOptions = struct {};

/// App directory configuration.
///
/// If `null`, defaults to `app` directory in your project root.
/// Override this to use a custom app source directory.
app: ?AppOptions = null,

/// Ziex CLI configuration.
///
/// Controls which Ziex CLI executable to use and which build steps to create.
/// If `null`, uses default configuration with Ziex CLI from dependency source.
cli: CliOptions = .{},

/// Experimental features configuration.
///
/// Enable cutting-edge Ziex features that may have breaking changes in the future.
/// If `null`, all experimental features are disabled.
experimental: ?ExperimentalOptions = null,

/// Build-time output location for compiled assets and public files.
///
/// This controls only where the build *emits* assets. The location the
/// *running app* serves static files and stores data from is controlled at
/// runtime by the `ZIEX_STATIC_DIR` and `ZIEX_DATA_DIR` environment variables.
///
/// If `null`, defaults to `zig-out/static` in your project root.
static_path: ?LazyPath = null,

/// App version, part of the build id that server action and event ids carry.
/// If `null`, the `.version` of the project's `build.zig.zon` is used.
version: ?[]const u8 = null,

/// What must change between deploys for open pages to reload before their next
/// server action or event, instead of calling a handler of another build.
skew: Skew = .source,

pub const Skew = enum {
    /// Any change to the app's sources, Ziex or `version`. In debug builds, the same as `version`.
    source,
    /// Only a change of Ziex or `version`.
    version,
};
