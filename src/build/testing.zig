const std = @import("std");
const Role = @import("app_opts.zig").Role;

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    role: Role = .server,
    app: std.Build.LazyPath,
    manifest: std.Build.LazyPath,
    // `zx.cache` and the page cache.
    cache: bool = false,
    // `zx.db`, without a SQLite backend.
    db: bool = false,
    // `zx.queue`.
    queue: bool = false,
    // OTLP over HTTP.
    telemetry_http: bool = false,
    cli_command: []const u8 = "serve",
    base_path: ?[]const u8 = null,
    server_port: ?u16 = null,
    server_address: ?[]const u8 = null,
};

pub fn configure(b: *std.Build, zx_mod: *std.Build.Module, options: Options) *std.Build.Module {
    const app_opts = b.addOptions();
    app_opts.addOption(Role, "role", options.role);
    app_opts.addOption(?[]const u8, "app_base_path", options.base_path);
    app_opts.addOption(?u16, "server_port", options.server_port);
    app_opts.addOption(?[]const u8, "server_address", options.server_address);
    app_opts.addOption([]const u8, "cli_command", options.cli_command);
    app_opts.addOption(bool, "omit_prerendered", false);
    app_opts.addOption(bool, "server_wasi_stdio", false);
    app_opts.addOption(bool, "feat_sqlite_server", options.db);
    app_opts.addOption(bool, "feat_sqlite_client", false);
    app_opts.addOption(bool, "feat_pg_server", false);
    app_opts.addOption(bool, "feat_mysql_server", false);
    app_opts.addOption(bool, "feat_kv_server", false);
    app_opts.addOption(bool, "feat_kv_client", false);
    app_opts.addOption(bool, "feat_cache_server", options.cache);
    app_opts.addOption(bool, "feat_ai_server", false);
    app_opts.addOption([]const u8, "ai_provider", "openai");
    app_opts.addOption(bool, "feat_flag_server", false);
    app_opts.addOption([]const u8, "flag_provider", "ofrep");
    app_opts.addOption(bool, "feat_email_server", false);
    app_opts.addOption([]const u8, "email_provider", "resend");
    app_opts.addOption(bool, "feat_bucket_server", false);
    app_opts.addOption(?[]const u8, "bucket_provider", null);
    app_opts.addOption(bool, "feat_queue_server", options.queue);
    app_opts.addOption(bool, "feat_telemetry_file", true);
    app_opts.addOption(bool, "feat_telemetry_http", options.telemetry_http);
    zx_mod.addOptions("app_opts", app_opts);

    const app_mod = b.createModule(.{
        .root_source_file = options.app,
        .imports = &.{
            .{ .name = "zx", .module = zx_mod },
        },
    });
    app_mod.addImport("app", app_mod);
    zx_mod.addImport("app", app_mod);

    zx_mod.addImport("manifest", b.createModule(.{
        .root_source_file = options.manifest,
    }));
    zx_mod.addImport("zx_static", b.createModule(.{
        .root_source_file = b.addWriteFiles().add("static.zig", @import("static.zig").stub(b.allocator, &.{})),
    }));

    zx_mod.addImport("zx_worker_assets", b.createModule(.{
        .root_source_file = b.addWriteFiles().add("worker_assets.zig",
            \\pub const built = true;
            \\pub fn href(comptime _: []const u8) []const u8 {
            \\    return "/worker.wasm";
            \\}
            \\
        ),
    }));

    return app_mod;
}
