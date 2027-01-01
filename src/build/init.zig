const std = @import("std");
const html_util = @import("../util/html.zig");
const build_zig = @import("../../build.zig");
const wasm_libc = build_zig.wasm_libc;
const CliConstant = @import("../cli/shared/constant.zig");
const WorkerName = @import("../runtime/client/Worker/name.zig");
const static_tool = @import("static.zig");
pub const Options = @import("init/Options.zig");
pub const Config = @import("init/Config.zig");
const Role = @import("app_opts.zig").Role;
const package = @import("package.zig");

const LazyPath = std.Build.LazyPath;
const AddElementOptions = @import("../Build.zig").AddElementOptions;

pub fn init(b: *std.Build, exe: *std.Build.Step.Compile, options: Options) !Build {
    const target = exe.root_module.resolved_target;
    const optimize = exe.root_module.optimize;
    const ziex_lsp = b.option(bool, "ziex-lsp", "Enable `zig build zx -- lsp`, used by code editors whenz `zx` cli is not in PATH") orelse false;
    const zig_path = options.cli.zig_path orelse b.graph.zig_exe;

    const transport = if (options.app) |app| app.server.transport else .auto;
    const is_wasm = isWasmTarget(target);
    // The app runs on the ziex JS host.
    const on_bindings = is_wasm and target.?.result.os.tag == .freestanding;
    switch (transport) {
        .std => if (is_wasm) std.debug.panic("ziex: server transport .{t} needs a native target", .{transport}),
        .bindings => if (!on_bindings) std.debug.panic("ziex: server transport .{t} needs a wasm32-freestanding target", .{transport}),
        .stdio => if (!is_wasm or on_bindings) std.debug.panic("ziex: server transport .{t} needs a wasm32-wasi target", .{transport}),
        .auto => if (is_wasm and !on_bindings)
            @panic("ziex: Cloudflare, Vercel and other edge builds now target wasm32-freestanding. For a WASI runtime, set `.app.server.transport = .stdio`"),
    }

    const zx_dep = package.dependencyFromBuildZig(b.createNamespace(), build_zig, .{
        .optimize = optimize,
        .target = target,

        // Edge databases are host bindings; without a libc, SQLite's C can't even be linked.
        .@"feature-sqlite" = if (options.app != null and options.app.?.features.sqlite != null and !on_bindings) true else null,
        .@"sqlite-system" = if (options.app != null and options.app.?.features.sqlite != null and options.app.?.features.sqlite.?.system) true else null,
        .@"feature-postgres" = if (options.app != null and options.app.?.features.postgres != null) true else null,
        .@"feature-mysql" = if (options.app != null and options.app.?.features.mysql != null) true else null,

        .lsp = false,
    });
    if (options.app) |app| setTls(zx_dep.module("zx"), app.tls, target);
    const build_zon = @import("../../build.zig.zon");
    const ziex_version = try std.SemanticVersion.parse(build_zon.version);
    const is_pre_release = ziex_version.pre != null;

    const client = if (options.app) |app| app.client else Options.ClientOptions.default;
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = client.wasm.cpu_model orelse .determined_by_arch_os,
        .cpu_features_add = client.wasm.cpu_features_add orelse Options.ClientOptions.WasmOptions.default_cpu_features,
        .cpu_features_sub = client.wasm.cpu_features_sub,
    });
    const features = if (options.app) |app| app.features else Options.AppOptions.FeatureOptions.default;

    // Prefer a matching `zx` on PATH so we don't compile the CLI from source on
    // every app build. `.cli.build = .enabled` (or no usable PATH `zx`) forces a
    // from-source host CLI, as does a pre-release ziex (a PATH `zx` may lag the
    // source). Explicit `.cli.path` always wins.
    const build_cli_from_source = options.cli.build != null or is_pre_release;
    const cli_path: ?LazyPath = options.cli.path orelse if (!build_cli_from_source) blk: {
        if (findZxInPath(b, ziex_version)) |zx_path| break :blk .{ .cwd_relative = zx_path };
        break :blk null;
    } else null;

    // Host CLI artifact is only needed when we must build `zx` from source.
    const zx_host_dep = if (cli_path == null) package.dependencyFromBuildZig(b.createNamespace(), build_zig, .{
        .optimize = options.cli.optimize,
        .lsp = ziex_lsp,
        .@"cli-log-level" = options.cli.log_level,
    }) else null;
    const zx_cli: ?*std.Build.Step.Compile = if (zx_host_dep) |dep| dep.artifact("zx") else null;

    const build_client_wasm = client.wasm.link;
    const wasm_optimize = client.wasm.optimize orelse optimize;

    const zx_module = zx_dep.module("zx");
    const zx_wasm_module: ?*std.Build.Module = if (build_client_wasm)
        zxWasmModule(b, wasm_target, wasm_optimize, if (features.sqlite) |s| s.client != null else false)
    else
        null;

    const ziex_js_root: LazyPath = blk: {
        const from_source = client.bindings.build != null or is_pre_release;
        const ziex_js_dep = package.builderOf(zx_dep).dependency("ziex_js", .{
            .optimize = optimize,
            .target = target,
            .@"from-source" = from_source,
            .@"type-decl" = false,
            .@"feature-kv-client" = if (features.kv) |k| k.client != null else false,
            .@"feature-kv-server" = if (features.kv) |k| k.server != null else false,
            .@"feature-fs-client" = (if (features.fs) |f| f.client != null else false) or
                (if (features.sqlite) |s| s.client != null else false),
            .@"feature-sqlite" = if (features.sqlite) |s| s.server != null else false,
            .@"feature-wasm-client" = build_client_wasm,
        });
        break :blk ziex_js_dep.namedWriteFiles("ziex_js").getDirectory();
    };

    var opts: Resolved = .{
        .base_path = null,
        .site_path = b.path("app"),
        .cli_path = cli_path,
        .steps = .default,
        .client = client,
        .static_path = options.static_path,
        .ziex_js_root = ziex_js_root,
        .zig_path = zig_path,
        .zx_module_path = blk: {
            const dep_root = zx_dep.package.root.root_dir.path orelse ".";
            const joined = if (std.Io.Dir.path.isAbsolute(dep_root))
                b.pathJoin(&.{ dep_root, "src", "root.zig" })
            else
                std.Io.Dir.path.resolveAlloc(b.allocator, &.{
                    b.root().root_dir.path orelse ".",
                    dep_root,
                    "src",
                    "root.zig",
                }) catch b.pathJoin(&.{ dep_root, "src", "root.zig" });
            break :blk std.Io.Dir.path.resolveAlloc(b.allocator, &.{joined}) catch joined;
        },
    };

    if (options.app) |site_opts| {
        opts.site_path = site_opts.path orelse opts.site_path;
        opts.base_path = site_opts.base_path;
        opts.features = site_opts.features;
    }

    if (options.cli.steps) |cli_steps| {
        opts.steps = cli_steps;
    }

    // --- Ziex Options --- //
    const config = buildConfig(b);
    const cli_command: []const u8 = if (config.command) |c| @tagName(c) else "--";
    const is_dev_build = config.command == .dev;
    const incremental = config.incremental;

    // An edge build with `--prerender` gets its prerendered routes from the
    // static dir, so the worker never runs them and needn't contain them.
    const app_opts = addAppOpts(b, .{
        .base_path = opts.base_path,
        .server_port = config.port,
        .server_address = config.address,
        .cli_command = cli_command,
        .features = opts.features,
        .omit_prerendered = isWasmTarget(target) and config.prerender and config.command == null,
        .role = .server,
        .server_wasi_stdio = transport == .stdio,
    });
    zx_module.addOptions("app_opts", app_opts);

    // --- Dirs Setup --- //
    const static_lazypath = b.graph.path(.install_prefix, "static");
    const assetsdir = static_lazypath.path(b, "assets");

    // --- ZX Transpilation ---
    const transpile_store = transpileStore(b, opts.site_path, is_dev_build);
    const transpile_cmd = cliRun(b, zx_cli, opts);
    transpile_cmd.setName("translate-zx");
    transpile_cmd.addArg("transpile");
    transpile_cmd.addDirectoryArg2(opts.site_path, .{});
    // transpile_cmd.addArg("--verbose");
    transpile_cmd.addArg("--outdir");
    transpile_cmd.addDirectoryArg2(transpile_store, .{});
    transpile_cmd.addArg("--dep-file");
    _ = transpile_cmd.addDepFileOutputArg2("transpile.d", .{});
    // Always generate inlined position maps so dev mode can remap errors to .zx files
    transpile_cmd.addArgs(&.{ "--map", "inline" });
    transpile_cmd.addArg("--prune");
    transpile_cmd.expectExitCode(0);
    // The store holds the last run's output, so a cache hit on older inputs would leave it stale.
    transpile_cmd.has_side_effects = true;
    // Imports are tracked by the dep file; the route list covers added/removed routes.
    transpile_cmd.addArg("--roots");
    transpile_cmd.addFileArg(b.addWriteFiles().add("routes", routeRoots(b, opts.site_path)));
    // Server action and event ids carry the build, so a page from another deploy reloads.
    const app_version = options.version orelse projectVersion(b);
    const build_seed = std.hash.Fnv1a_32.hash(b.fmt("{s}:{s}", .{ build_zon.version, app_version }));
    transpile_cmd.addArgs(&.{ "--build-id", b.fmt("{x:0>8}", .{build_seed}) });
    // In debug builds any edit would then rebuild the client too, and `zx dev` reloads pages anyway.
    if (options.skew == .source and optimize != .debug) transpile_cmd.addArg("--hash-sources");

    const uses_local_bindings = opts.client.bindings.href == null;
    const use_stable_assets = is_dev_build or optimize == .debug;
    const client_asset_stem = if (is_dev_build) "app.dev" else "app";
    const client_asset_href_stem = html_util.prefixPathWithBasePath(
        b.allocator,
        opts.base_path,
        if (is_dev_build) "/assets/_/app.dev" else "/assets/_/app",
    );
    // --- Static Directory Setup --- //
    var static_install_steps: [2]?*std.Build.Step = .{ null, null };
    {
        const site_sub_path = opts.site_path.src_path.sub_path;
        if (b.root().access(b.graph.io, site_sub_path, .{})) |_| {
            b.dependOnDirectoryContents(opts.site_path);
        } else |_| {
            b.dependOnDirectoryContents(b.path(std.Io.Dir.path.dirname(site_sub_path) orelse ""));
        }

        const public_dir = opts.site_path.path(b, "public");
        if (b.root().access(b.graph.io, public_dir.src_path.sub_path, .{})) |_| {
            const install_static = b.addInstallDirectory(.{
                .source_dir = public_dir,
                .install_dir = .prefix,
                .install_subdir = "static",
            });
            install_static.step.name = "install public/";
            exe.step.dependOn(&install_static.step);
            static_install_steps[0] = &install_static.step;
        } else |_| {}

        const assets_dir = opts.site_path.path(b, "assets");
        if (b.root().access(b.graph.io, assets_dir.src_path.sub_path, .{})) |_| {
            const install_assets = b.addInstallDirectory(.{
                .source_dir = assets_dir,
                .install_dir = .prefix,
                .install_subdir = "static/assets",
            });
            install_assets.step.name = "install assets/";
            exe.step.dependOn(&install_assets.step);
            static_install_steps[1] = &install_assets.step;
        } else |_| {}
    }

    const link_client_bindings = opts.client.bindings.link;

    // --- JS Bindings Package Install --- //
    if (opts.client.bindings.install_subdir) |subdir| {
        const install_pkg = b.addInstallDirectory(.{
            .source_dir = opts.ziex_js_root,
            .install_dir = .prefix,
            .include_extensions = &.{ ".js", ".ts" },
            .install_subdir = subdir,
        });
        install_pkg.step.name = "install js bindings package";
        b.getInstallStep().dependOn(&install_pkg.step);
    }

    // --- Ziex Injections --- //
    const injections = try b.allocator.create(Injections);
    injections.* = .{};
    for (opts.element_injections) |inj| {
        injections.add(b, inj);
    }
    if (link_client_bindings) {
        if (opts.client.bindings.href) |bindings_href| {
            const href = if (std.mem.startsWith(u8, bindings_href, "http://") or std.mem.startsWith(u8, bindings_href, "https://"))
                bindings_href
            else
                html_util.prefixPathWithBasePath(b.allocator, opts.base_path, bindings_href);
            injections.add(b, try AddElementOptions.managed(b.allocator, .app_js, href));
        } else if (use_stable_assets and build_client_wasm) {
            injections.add(b, try AddElementOptions.managed(b.allocator, .app_js, b.fmt("{s}.js", .{client_asset_href_stem})));
        }
    }

    // The `.segment` client router, installed like app.js; a hashed name is only
    // known once installed, so release builds add it to the manifest then.
    const router_src = opts.ziex_js_root.path(b, "navigation/segment.js");
    const router_stem = if (is_dev_build) "router.dev" else "router";
    const router_href_stem = html_util.prefixPathWithBasePath(b.allocator, opts.base_path, b.fmt("/assets/_/{s}", .{router_stem}));
    if (link_client_bindings and use_stable_assets) {
        injections.add(b, try AddElementOptions.managed(b.allocator, .router, b.fmt("{s}.js", .{router_href_stem})));
        installAsset(b, router_src, "_", b.fmt("{s}.js", .{router_stem}));
    }

    const zx_styles = b.createModule(.{ .root_source_file = zx_dep.path("src/style/host.zig") });
    const styles_stem = if (is_dev_build) "styles.dev" else "styles";
    const styles_href_stem = html_util.prefixPathWithBasePath(b.allocator, opts.base_path, b.fmt("/assets/_/{s}", .{styles_stem}));
    const app_styles_css: ?LazyPath = if (hasStyles(b, opts.site_path)) addStylesheet(b, zx_dep, zx_styles, "app", b.createModule(.{
        .root_source_file = transpile_store.path(b, CliConstant.styles_filename),
        .imports = &.{.{ .name = "zx", .module = zx_styles }},
    }), &transpile_cmd.step) else null;
    if (use_stable_assets) if (app_styles_css) |css| {
        injections.add(b, try AddElementOptions.managed(b.allocator, .styles, b.fmt("{s}.css", .{styles_href_stem})));
        installAsset(b, css, "_", b.fmt("{s}.css", .{styles_stem}));
    };

    if (build_client_wasm and use_stable_assets) {
        injections.add(b, try AddElementOptions.managed(b.allocator, .app_wasm, b.fmt("{s}.wasm", .{client_asset_href_stem})));
    }

    const manifest_seed = try injections.seedBuildInjections(b);
    transpile_cmd.addArg("--build-injections");
    transpile_cmd.addFileArg(manifest_seed);

    transpile_cmd.addArg("--manifest");
    const base_manifest_path = transpile_cmd.addOutputFileArg2("app.zon", .{});
    transpile_cmd.addArgs(&.{"--exe-path"});
    transpile_cmd.addArg(b.fmt("bin/{s}", .{exe.out_filename}));
    exe.step.dependOn(&transpile_cmd.step);

    // --- Ziex Site Main Executable --- //
    var user_imports: std.ArrayList(std.Build.Module.Import) = .empty;
    var import_it = exe.root_module.import_table.iterator();
    while (import_it.next()) |entry| {
        try user_imports.append(b.allocator, .{ .name = entry.key_ptr.*, .module = entry.value_ptr.* });
    }

    var imports: std.ArrayList(std.Build.Module.Import) = .empty;
    for (user_imports.items) |import| {
        try imports.append(b.allocator, import);
    }

    // Copy all imports from the original zx_module
    var zx_import_it = zx_module.import_table.iterator();
    while (zx_import_it.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "app")) {
            try imports.append(b.allocator, .{ .name = entry.key_ptr.*, .module = entry.value_ptr.* });
        }
    }

    // Build imports for the "app" module (`__$app.zig` needs access to zx and all other imports)
    var meta_imports: std.ArrayList(std.Build.Module.Import) = .empty;
    for (imports.items) |import| {
        try meta_imports.append(b.allocator, import);
    }
    try meta_imports.append(b.allocator, .{ .name = "zx", .module = zx_module });

    // Inject the real generated app module into zx and directly into the user's root module
    const app_module = b.createModule(.{
        .root_source_file = transpile_store.path(b, CliConstant.app_filename),
        .imports = meta_imports.items,
    });
    app_module.addImport("app", app_module);
    zx_module.addImport("app", app_module);
    exe.root_module.addImport("app", app_module);
    exe.root_module.addImport("zx", zx_module);
    if (on_bindings) exportBindings(b, exe);
    // The client compiles the app's main.zig too, so keep its path.
    const main_source = exe.root_module.root_source_file;
    const server_main = if (on_bindings) bindingsRoot(b, exe) else exe.root_module;

    exe.step.dependOn(&transpile_cmd.step);
    if (incremental) exe.incremental = true;
    b.installArtifact(exe);

    // --- Ziex WASM Main Executable --- //
    // Client sqlite stores its database on the browser file system.
    const fs_client = (if (opts.features.fs) |f| f.client != null else false) or
        (if (opts.features.sqlite) |s| s.client != null else false);
    var client_root: ?*std.Build.Module = null;
    var client_zx: ?*std.Build.Module = null;
    const clients: ?*Clients = if (build_client_wasm) try b.allocator.create(Clients) else null;
    var platforms: std.ArrayList(Build.Platform) = .empty;
    try platforms.append(b.allocator, .{
        .kind = .server,
        .build = b,
        .target = target orelse b.graph.host,
        .optimize = optimize orelse .debug,
        .modules = try b.allocator.dupe(*std.Build.Module, &.{ server_main, app_module }),
        .retarget = null,
        .libc = if (on_bindings) wasmLibc(zx_dep, target.?, optimize) else null,
    });
    const assets_manifest_path: LazyPath = if (build_client_wasm) blk: {
        // main.zig is not the root: the generated one sets the browser's std options,
        // and with libc linked std would export a C entry for its `pub fn main`.
        const app_main = b.createModule(.{
            .root_source_file = main_source,
            .target = wasm_target,
            .optimize = wasm_optimize,
        });
        const wasm_exe = b.addExecutable(.{
            .name = b.fmt("main", .{}),
            .root_module = b.createModule(.{
                .root_source_file = b.addWriteFiles().add("client_root.zig", client_root_source),
                .target = wasm_target,
                .optimize = wasm_optimize,
            }),
        });
        wasm_exe.root_module.addImport("__zx_app_main", app_main);
        if (fs_client) withFdHandles(b, wasm_exe);

        wasm_exe.entry = .disabled;
        wasm_exe.export_memory = true;
        wasm_exe.rdynamic = true;
        wasm_exe.root_module.strip = !is_dev_build;
        if (incremental) wasm_exe.incremental = true;

        // The client gets only what `Build.addImport` / `Platform.addImport` give it;
        // imports put on `exe` before `init` stay on the server.
        var wasm_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        var wasm_import_it = zx_wasm_module.?.import_table.iterator();
        while (wasm_import_it.next()) |entry| {
            try wasm_imports.append(b.allocator, .{ .name = entry.key_ptr.*, .module = entry.value_ptr.* });
        }

        const wasm_app_module = b.createModule(.{
            .root_source_file = zx_wasm_module.?.root_source_file,
            .target = wasm_target,
            .optimize = zx_wasm_module.?.optimize,
            .imports = wasm_imports.items,
        });

        // Build imports for wasm app
        var wasm_app_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        for (wasm_imports.items) |import| {
            try wasm_app_imports.append(b.allocator, import);
        }
        try wasm_app_imports.append(b.allocator, .{ .name = "zx", .module = wasm_app_module });

        const wasm_meta_module = b.createModule(.{
            .root_source_file = transpile_store.path(b, CliConstant.client_app_filename),
            .imports = wasm_app_imports.items,
        });
        wasm_app_module.addImport("app", wasm_meta_module);
        const zons = b.addWriteFiles();
        transpile_cmd.addArg("--client-dir");
        transpile_cmd.addDirectoryArg2(zons.getDirectory(), .{});
        const client_retarget = Retarget.create(b, zx_module, wasm_app_module, wasm_target, wasm_optimize);
        clients.?.* = .{
            .b = b,
            .zons = zons,
            .app = app_module,
            .wasm_app = wasm_meta_module,
            .retarget = client_retarget,
        };
        try platforms.append(b.allocator, .{
            .kind = .client,
            .build = b,
            .target = wasm_target,
            .optimize = wasm_optimize orelse .debug,
            .modules = try b.allocator.dupe(*std.Build.Module, &.{ app_main, wasm_meta_module, wasm_app_module }),
            .retarget = client_retarget,
            .libc = wasmLibc(zx_dep, wasm_target, wasm_optimize),
        });
        const wasm_app_opts = addAppOpts(b, .{
            .base_path = opts.base_path,
            .server_port = config.port,
            .server_address = config.address,
            .cli_command = cli_command,
            .features = opts.features,
            .role = .client,
        });
        wasm_app_module.addOptions("app_opts", wasm_app_opts);

        app_main.addImport("zx", wasm_app_module);
        wasm_exe.root_module.addImport("zx", wasm_app_module);
        wasm_exe.step.dependOn(&transpile_cmd.step);
        client_root = wasm_exe.root_module;
        client_zx = wasm_app_module;

        // Each worker is its own platform, with its own zx and an app module that imports only
        // that worker, so editing a page rebuilds no worker that doesn't import it.
        // Their URLs reach `zx.client.Worker.of` in the page's wasm through `zx_worker_assets`.
        const worker_paths = workerPaths(b, opts.site_path);
        const worker_assets = b.addWriteFiles();
        var worker_entries: std.ArrayList(u8) = .empty;
        if (worker_paths.len > 0) {
            const worker_libc = wasmLibc(zx_dep, wasm_target, wasm_optimize);
            // Any worker can use `zx.Db.Sqlite`; it's a static library, so only those that do link it.
            const sqlite = features.sqlite != null;
            const zx_worker = zxWasmModule(b, wasm_target, wasm_optimize, sqlite);
            for (worker_paths, 0..) |rel, i| {
                var worker_imports: std.ArrayList(std.Build.Module.Import) = .empty;
                var it = zx_worker.import_table.iterator();
                while (it.next()) |entry| try worker_imports.append(b.allocator, .{ .name = entry.key_ptr.*, .module = entry.value_ptr.* });
                const worker_zx = b.createModule(.{
                    .root_source_file = zx_worker.root_source_file,
                    .target = wasm_target,
                    .optimize = zx_worker.optimize,
                    .imports = worker_imports.items,
                });
                const type_name = WorkerName.typeNameFromPath(b.allocator.alloc(u8, rel.len) catch @panic("OOM"), rel);
                const asset = WorkerName.asset(b.allocator.alloc(u8, type_name.len) catch @panic("OOM"), type_name);
                const worker_app = b.createModule(.{
                    .root_source_file = transpile_store.path(b, try WorkerName.appFile(b.allocator, asset)),
                    .imports = &.{.{ .name = "zx", .module = worker_zx }},
                });
                worker_zx.addImport("app", worker_app);
                worker_zx.addOptions("app_opts", wasm_app_opts);
                try platforms.append(b.allocator, .{
                    .kind = .worker,
                    .name = workerDir(rel),
                    .build = b,
                    .target = wasm_target,
                    .optimize = wasm_optimize orelse .debug,
                    .modules = try b.allocator.dupe(*std.Build.Module, &.{ worker_app, worker_zx }),
                    .retarget = Retarget.create(b, zx_module, worker_zx, wasm_target, wasm_optimize),
                    .libc = worker_libc,
                });

                const worker = addWorker(b, type_name, asset, wasm_target, wasm_optimize, worker_zx, worker_app);
                worker.root_module.strip = !is_dev_build;
                worker.step.dependOn(&transpile_cmd.step);
                const href = addWorkerAsset(b, zx_cli, opts, worker, rel, is_dev_build, use_stable_assets);
                _ = worker_assets.addCopyFile(href, b.fmt("{d}.href", .{i}));
                worker_entries.print(b.allocator, "    .{{ \"{s}\", @embedFile(\"{d}.href\") }},\n", .{ type_name, i }) catch @panic("OOM");
            }
        }
        const worker_assets_mod = b.createModule(.{
            .root_source_file = worker_assets.add("worker_assets.zig", b.fmt(
                \\pub const built = true;
                \\
                \\// `worker.zig` type name -> URL of its wasm.
                \\pub fn href(comptime type_name: []const u8) []const u8 {{
                \\    inline for (entries) |entry| {{
                \\        if (comptime @import("std").mem.eql(u8, entry[0], type_name)) return entry[1];
                \\    }}
                \\    @compileError("zx.client.Worker: " ++ type_name ++ " is not a worker.zig");
                \\}}
                \\
                \\const entries = .{{
                \\{s}}};
                \\
            , .{worker_entries.items})),
        });
        wasm_app_module.addImport("zx_worker_assets", worker_assets_mod);
        // For `zx.client.Worker.preload` in the server's HTML.
        zx_module.addImport("zx_worker_assets", worker_assets_mod);

        const wasm_binpath = wasm_exe.getEmittedBin();
        const zxjs_path = opts.ziex_js_root.path(b, if (is_dev_build) "wasm/init.dev.js" else "wasm/init.js");

        if (use_stable_assets) {
            const wasm_name = b.fmt("{s}.wasm", .{client_asset_stem});
            var installed_wasm = wasm_binpath;
            if (uses_local_bindings and link_client_bindings) {
                const js_name = b.fmt("{s}.js", .{client_asset_stem});
                const bindings = addAsset(b, zx_cli, opts, zxjs_path, client_asset_stem, ".js");
                bindings.run.addArgs(&.{ "--no-hash", "--wasm" });
                bindings.run.addFileArg(wasm_binpath);
                bindings.run.setName("generate client bindings");
                installAsset(b, bindings.dir.path(b, js_name), "_", js_name);
                if (is_dev_build) {
                    const mapped = addAsset(b, zx_cli, opts, wasm_binpath, client_asset_stem, ".wasm");
                    mapped.run.addArg("--no-hash");
                    mapped.run.setName("map client debug info");
                    mapDebugInfo(b, mapped.run, opts);
                    installed_wasm = mapped.dir.path(b, wasm_name);
                }
            } else {
                // Bindings from elsewhere load the wasm's own part of them from beside it.
                const glue_name = b.fmt("{s}.web.js", .{client_asset_stem});
                const glue = addAsset(b, zx_cli, opts, wasm_binpath, client_asset_stem, ".wasm");
                glue.run.addArg("--no-hash");
                if (is_dev_build) {
                    mapDebugInfo(b, glue.run, opts);
                    installed_wasm = glue.dir.path(b, wasm_name);
                }
                glue.run.setName("generate client bindings");
                installAsset(b, glue.dir.path(b, glue_name), "_", glue_name);
            }
            installAsset(b, installed_wasm, "_", wasm_name);

            break :blk base_manifest_path;
        }

        var wasm_manifest_in = base_manifest_path;
        var js_run: ?*std.Build.Step.Run = null;
        if (uses_local_bindings and link_client_bindings) {
            const js_asset = addStaticAssetRun(b, zx_cli, opts, base_manifest_path, zxjs_path, client_asset_href_stem, client_asset_stem, ".js", .app_js);
            js_asset.run.addArg("--wasm");
            js_asset.run.addFileArg(wasm_binpath);
            js_asset.run.setName("generate client bindings");
            js_run = js_asset.run;
            wasm_manifest_in = js_asset.manifest_out;
        }

        const wasm_asset_run = addStaticAssetRun(
            b,
            zx_cli,
            opts,
            wasm_manifest_in,
            wasm_binpath,
            client_asset_href_stem,
            client_asset_stem,
            ".wasm",
            .app_wasm,
        );
        wasm_asset_run.run.setName("hash client wasm");
        wasm_asset_run.run.step.dependOn(&wasm_exe.step);
        if (js_run) |js| wasm_asset_run.run.step.dependOn(&js.step);
        exe.step.dependOn(&wasm_asset_run.run.step);

        break :blk wasm_asset_run.manifest_out;
    } else blk: {
        zx_module.addImport("zx_worker_assets", b.createModule(.{
            .root_source_file = b.addWriteFiles().add("worker_assets.zig", "pub const built = false;\n"),
        }));
        break :blk base_manifest_path;
    };

    const router_manifest_path = if (link_client_bindings and !use_stable_assets) blk: {
        const router = addStaticAssetRun(b, zx_cli, opts, assets_manifest_path, router_src, router_href_stem, router_stem, ".js", .router);
        router.run.setName("hash client router");
        exe.step.dependOn(&router.run.step);
        break :blk router.manifest_out;
    } else assets_manifest_path;

    const manifest_path = if (app_styles_css != null and !use_stable_assets) blk: {
        const styles = addStaticAssetRun(b, zx_cli, opts, router_manifest_path, app_styles_css.?, styles_href_stem, styles_stem, ".css", .styles);
        styles.run.setName("hash styles");
        exe.step.dependOn(&styles.run.step);
        break :blk styles.manifest_out;
    } else router_manifest_path;

    const style_assets = b.createModule(.{ .root_source_file = libraryStyles(b, zx_dep, zx_cli, opts, zx_styles, if (options.app) |app| app.styles else &.{}, is_dev_build, use_stable_assets) });
    zx_module.addImport("zx_styles", style_assets);
    if (client_zx) |zx| zx.addImport("zx_styles", style_assets);

    // Without hashed assets the transpiler's manifest is final; the store's copy keeps its time while it is the same.
    const final_manifest = if (use_stable_assets) transpile_store.path(b, CliConstant.manifest_filename) else manifest_path;
    const manifest_mod = b.createModule(.{ .root_source_file = final_manifest });
    zx_module.addImport("manifest", manifest_mod);

    const install_manifest = b.addInstallFileWithDir(final_manifest, .prefix, "manifest/app.zon");
    install_manifest.step.dependOn(&transpile_cmd.step);
    install_manifest.step.name = "install app manifest";
    b.package.default_step.dependOn(&install_manifest.step);

    // --- Prerender --- //
    // Pre-renders static pages from a host build of the app into the same static dir
    // the edge host serves, so prerendered routes skip the worker entirely.
    if (config.prerender and config.command == null) {
        const prerender_cmd = appRun(b, zx_cli, opts);
        prerender_cmd.setName("prerender");
        prerender_cmd.setCwd(b.path("."));
        prerender_cmd.addArgs(&.{ "build", "--static", "--prerendered-only", "--zig-path", opts.zig_path });
        if (optimize) |mode| prerender_cmd.addArgs(&.{ "--build-args", b.fmt("-Doptimize={s}", .{@tagName(mode)}) });
        prerender_cmd.addArg("--outdir");
        prerender_cmd.addDirectoryArg2(static_lazypath, .{});
        prerender_cmd.has_side_effects = true;

        // Run after every other write into static/ so prerendered output lands last.
        prerender_cmd.step.dependOn(&transpile_cmd.step);
        for (static_install_steps) |step| if (step) |st| prerender_cmd.step.dependOn(st);
        for (b.getInstallStep().dependencies.items) |dep| prerender_cmd.step.dependOn(dep);
        b.getInstallStep().dependOn(&prerender_cmd.step);
    }

    // --- Steps: zx (Root of the Ziex CLI) --- //
    {
        const zx_step = b.step(
            "zx",
            b.fmt("Ziex CLI - \x1b[2m{s}\x1b[0m", .{"zig build zx -- <args>"}),
        );
        const zx_cmd = cliRun(b, zx_cli, opts);
        zx_step.dependOn(&zx_cmd.step);
        zx_cmd.addPassthruArgs();
    }

    // --- Steps: zx-lsp (module graph for ZLS, never built) --- //
    // The app module's root is the transpiled copy, so ZLS can't reach source `.zig`
    // files from it; root a module at each one so `@import("zx")` resolves there.
    {
        const lsp_root = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("zx_lsp.zig", ""),
            .target = target,
            .optimize = optimize,
        });
        var file_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        try file_imports.appendSlice(b.allocator, meta_imports.items);
        try file_imports.append(b.allocator, .{ .name = "app", .module = app_module });
        for (sourceZigFiles(b, opts.site_path), 0..) |path, i| {
            lsp_root.addImport(b.fmt("src{d}", .{i}), b.createModule(.{
                .root_source_file = path,
                .imports = file_imports.items,
            }));
        }
        const lsp_obj = b.addObject(.{ .name = "zx-lsp", .root_module = lsp_root });
        lsp_obj.step.dependOn(&b.addFail("zx-lsp only describes modules to ZLS; it is not meant to be built").step);
        b.step("zx-lsp", "Module graph for ZLS (not meant to be run)").dependOn(&lsp_obj.step);
    }

    // --- `zx build --check`: type-check server and client without emitting binaries --- //
    // Only defined in check mode, where it replaces the default step.
    if (config.command == .check) {
        const check_step = b.step("check", "Type-check the app without emitting binaries");
        const server_check = b.addExecutable(.{ .name = "check-server", .root_module = exe.root_module });
        server_check.step.dependOn(&transpile_cmd.step);
        check_step.dependOn(&server_check.step);
        if (client_root) |root| {
            const client_check = b.addExecutable(.{ .name = "check-client", .root_module = root });
            client_check.entry = .disabled;
            client_check.rdynamic = true;
            if (fs_client) withFdHandles(b, client_check);
            client_check.step.dependOn(&transpile_cmd.step);
            check_step.dependOn(&client_check.step);
        }
        b.setDefaultStep(check_step);
    }

    // --- Steps: Serve --- //
    if (opts.steps.serve) |serve_step_name| {
        const serve_cmd = appRun(b, zx_cli, opts);
        serve_cmd.addArg("serve");
        serve_cmd.addArgs(&.{ "--zig-path", opts.zig_path });
        addDefineArgs(b, serve_cmd);
        const serve_step = b.step(serve_step_name, "Run the Ziex app with production behavior");
        serve_step.dependOn(&serve_cmd.step);
        serve_cmd.addPassthruArgs();
    }

    // --- Steps: Dev --- //
    if (opts.steps.dev) |dev_step_name| {
        const dev_cmd = appRun(b, zx_cli, opts);
        dev_cmd.addArg("dev");
        dev_cmd.addArgs(&.{ "--zig-path", opts.zig_path });
        addDefineArgs(b, dev_cmd);
        // The manifest naming it may not be installed yet (first or failed build).
        dev_cmd.addArg("--transpile-dir");
        dev_cmd.addDirectoryArg2(transpileStore(b, opts.site_path, true), .{});
        const dev_step = b.step(dev_step_name, "Run the Ziex app in development mode");
        dev_step.dependOn(&dev_cmd.step);
        dev_cmd.addPassthruArgs();
    }

    // --- Steps: Static --- //
    if (opts.steps.static) |static_step_name| {
        const static_cmd = appRun(b, zx_cli, opts);
        static_cmd.addArgs(&.{ "build", "--static" });
        static_cmd.addArgs(&.{ "--zig-path", opts.zig_path });
        addDefineArgs(b, static_cmd);
        const static_step = b.step(static_step_name, "Build the Ziex app as a static site");
        static_step.dependOn(&static_cmd.step);
        static_cmd.addPassthruArgs();
    }

    // --- Steps: Bundle --- //
    if (opts.steps.bundle) |bundle_step_name| {
        const bundle_cmd = appRun(b, zx_cli, opts);
        bundle_cmd.addArgs(&.{ "bundle", "--zig-path", opts.zig_path });
        const bundle_step = b.step(bundle_step_name, "Bundle the Ziex app for production deployment");
        bundle_step.dependOn(&bundle_cmd.step);
        bundle_cmd.addPassthruArgs();
    }

    addStatic(b, zx_dep, exe, zx_module, if (options.app) |app| app.static else .{});

    return .{
        .build = b,
        .zx_module = zx_module,
        .app = .{ .exe = exe, .module = app_module },
        .cmd = .{
            .transpile = transpile_cmd,
        },
        .outdir = transpile_store,
        .assetsdir = assetsdir,
        .cli = .{
            .exe = zx_cli,
            .path = cli_path,
            .zig_path = zig_path,
        },
        .transformer = .{ .b = b, .userdata = injections },
        .clients = clients,
        .platforms = platforms.items,
    };
}

// Gives the server `zx_static`: the static dir built in, or a stub naming the encodings
// whose `name.gz`-style files sit beside it. The tool reads what the static installs
// read, so it reruns only when one of those files changes.
fn addStatic(
    b: *std.Build,
    zx_dep: *std.Build.Dependency,
    exe: *std.Build.Step.Compile,
    zx_module: *std.Build.Module,
    o: Options.AppOptions.Static,
) void {
    const stub = b.addWriteFiles();
    var names: std.ArrayList([]const u8) = .empty;
    for (o.compress) |c| names.append(b.allocator, @tagName(c)) catch @panic("OOM");
    if (!o.embed and o.compress.len == 0) {
        zx_module.addImport("zx_static", b.createModule(.{ .root_source_file = stub.add("static.zig", static_tool.stub(b.allocator, &.{})) }));
        return;
    }
    const tool = b.addExecutable(.{ .name = "zx-static", .root_module = b.createModule(.{
        .root_source_file = zx_dep.path("src/build/static.zig"),
        .target = b.graph.host,
        .optimize = .fast,
    }) });
    const run = b.addRunArtifact(tool);
    run.setName("zx-static");
    for (names.items) |name| run.addArgs(&.{ "--compress", name });
    if (o.embed) run.addArg("--embed");
    const out = run.addOutputDirectoryArg("static");
    for ([_][]const *std.Build.Step{ b.getInstallStep().dependencies.items, exe.step.dependencies.items }) |deps| {
        for (deps) |step| {
            if (step.cast(std.Build.Step.InstallDir)) |install| addStaticInput(b, run, install);
            if (step.cast(std.Build.Step.InstallFile)) |install| {
                if (install.dir != .custom or !std.mem.eql(u8, install.dir.custom, "static")) continue;
                run.addArgs(&.{ "--file", install.dest_rel_path });
                run.addFileArg(install.source);
            }
        }
    }
    if (o.embed) {
        zx_module.addImport("zx_static", b.createModule(.{ .root_source_file = out.path(b, "static.zig") }));
    } else {
        zx_module.addImport("zx_static", b.createModule(.{ .root_source_file = stub.add("static.zig", static_tool.stub(b.allocator, names.items)) }));
        const install = b.addInstallDirectory(.{ .source_dir = out, .install_dir = .prefix, .install_subdir = "static" });
        install.step.name = "install compressed static";
        b.getInstallStep().dependOn(&install.step);
    }
}

// What `install` puts under static/, by path within it. A generated dir's path changes
// with its contents; a source dir's files are passed one by one, so each is hashed.
fn addStaticInput(b: *std.Build, run: *std.Build.Step.Run, install: *std.Build.Step.InstallDir) void {
    const base = switch (install.options.install_dir) {
        .custom => |c| c,
        .prefix => "",
        else => return,
    };
    const full = std.Io.Dir.path.join(b.allocator, &.{ base, install.options.install_subdir }) catch @panic("OOM");
    if (!std.mem.startsWith(u8, full, "static")) return;
    const dest = std.mem.trimStart(u8, full["static".len..], "/");
    const src = install.options.source_dir;
    const sp = switch (src) {
        .src_path => |sp| sp,
        else => {
            run.addArgs(&.{ "--dir", dest });
            run.addDirectoryArg(src);
            return;
        },
    };
    var dir = sp.owner.root().openDir(b.graph.io, sp.sub_path, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    var walker = dir.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit(b.graph.io);
    while (walker.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        run.addArgs(&.{ "--file", b.fmt("{s}/{s}", .{ dest, entry.path }) });
        run.addFileArg(src.path(b, entry.path));
    }
}

/// Registers `.zx` component modules with the client so their client components hydrate.
const Clients = struct {
    const Module = std.Build.Module;

    b: *std.Build,
    zons: *std.Build.Step.WriteFile,
    app: *Module,
    wasm_app: *Module,
    retarget: *Retarget,
    added: std.AutoHashMapUnmanaged(*Module, void) = .empty,

    fn add(self: *Clients, mod: *Module) void {
        const b = self.b;
        if (self.added.contains(mod)) return;
        const root = mod.root_source_file orelse return;
        if (root != .generated or !self.retarget.usesZx(mod)) return;

        const name = b.fmt("__zx_client_module_{d}", .{self.added.count()});
        self.added.put(b.allocator, mod, {}) catch @panic("OOM");
        self.app.addImport(name, mod);
        self.wasm_app.addImport(name, self.retarget.get(mod));
        _ = self.zons.addCopyFile(root.dirname().path(b, "__$app.client.zon"), b.fmt("{s}.zon", .{name}));
    }
};

/// Maps server modules to a wasm platform's. Modules that reach the server `zx` are
/// cloned with that platform's `zx` in its place; all others are shared as they are.
const Retarget = struct {
    const Module = std.Build.Module;

    b: *std.Build,
    zx: *Module,
    to_zx: *Module,
    target: std.Build.ResolvedTarget,
    optimize: ?std.lang.Optimize,
    map: std.AutoHashMapUnmanaged(*Module, *Module) = .empty,
    clones: std.ArrayList(struct { src: *Module, dst: *Module }) = .empty,

    fn create(b: *std.Build, zx: *Module, to_zx: *Module, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize) *Retarget {
        const self = b.allocator.create(Retarget) catch @panic("OOM");
        self.* = .{ .b = b, .zx = zx, .to_zx = to_zx, .target = target, .optimize = optimize };
        return self;
    }

    fn get(self: *Retarget, mod: *Module) *Module {
        self.syncAll();
        return self.map1(mod);
    }

    fn map1(self: *Retarget, mod: *Module) *Module {
        const b = self.b;
        if (mod == self.zx) return self.to_zx;
        if (self.map.get(mod)) |m| return m;
        if (!self.usesZx(mod)) {
            self.map.put(b.allocator, mod, mod) catch @panic("OOM");
            return mod;
        }
        const m = b.createModule(.{
            .root_source_file = mod.root_source_file,
            .target = self.target,
            .optimize = self.optimize,
        });
        self.map.put(b.allocator, mod, m) catch @panic("OOM");
        self.clones.append(b.allocator, .{ .src = mod, .dst = m }) catch @panic("OOM");
        self.sync(mod, m);
        return m;
    }

    fn sync(self: *Retarget, src: *Module, dst: *Module) void {
        var it = src.import_table.iterator();
        while (it.next()) |e| {
            if (dst.import_table.contains(e.key_ptr.*)) continue;
            dst.addImport(e.key_ptr.*, self.map1(e.value_ptr.*));
        }
    }

    fn syncAll(self: *Retarget) void {
        var i: usize = 0;
        while (i < self.clones.items.len) : (i += 1) {
            self.sync(self.clones.items[i].src, self.clones.items[i].dst);
        }
    }

    fn usesZx(self: *Retarget, mod: *Module) bool {
        var seen: std.AutoHashMapUnmanaged(*Module, void) = .empty;
        defer seen.deinit(self.b.allocator);
        return self.reaches(mod, &seen);
    }

    fn reaches(self: *Retarget, mod: *Module, seen: *std.AutoHashMapUnmanaged(*Module, void)) bool {
        if (mod == self.zx) return true;
        if ((seen.getOrPut(self.b.allocator, mod) catch @panic("OOM")).found_existing) return false;
        var it = mod.import_table.iterator();
        while (it.next()) |e| {
            if (self.reaches(e.value_ptr.*, seen)) return true;
        }
        return false;
    }
};

/// `pkg/wasm-libc`, the libc and libc++ `Platform.linkLibc` gives C and C++ code.
fn wasmLibc(zx_dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize) *std.Build.Dependency {
    return package.builderOf(zx_dep).dependency("wasm_libc", .{ .target = target, .optimize = optimize orelse .debug });
}

/// What the ziex JS host calls on a server wasm, besides `_start` and `memory`
/// (see `pkg/ziex/src/runtime`). `__stack_pointer` is added under LLD: it lets the
/// suspend gate give each suspended call its own shadow stack.
const bindings_exports = [_][]const u8{ "__zx_serve", "__zx_ws_event", "__zx_job", "__zx_cb", "__zx_alloc", "__zx_free" };

/// Replaces the default TLS backend of the enabled database drivers. Edge databases are host
/// bindings, so there it has no effect.
fn setTls(zx_module: *std.Build.Module, tls: Options.AppOptions.Tls, target: ?std.Build.ResolvedTarget) void {
    if (tls == .std) return;
    if (target) |t| if (t.result.cpu.arch.isWasm()) return;
    for ([_][]const u8{ "db_postgres", "db_mysql" }) |name| {
        const driver = zx_module.import_table.get(name) orelse continue;
        const module = driver.import_table.get("tls").?;
        const backend = switch (tls) {
            .std => unreachable,
            .openssl => module.owner.package.modules.get("openssl").?,
            .custom => |custom| custom,
        };
        // The drivers share the module.
        if (module.import_table.get("tls_backend") == backend) continue;
        module.addImport("tls_backend", backend);
        switch (tls) {
            .std => unreachable,
            .openssl => |openssl| linkOpenSsl(backend, openssl),
            .custom => backend.addImport("tls", module),
        }
    }
}

fn linkOpenSsl(module: *std.Build.Module, options: Options.AppOptions.Tls.OpenSsl) void {
    const b = module.owner;
    if (options.prefix) |prefix| {
        const lib = prefix.path(b, "lib");
        module.addIncludePath(prefix.path(b, "include"));
        module.addLibraryPath(lib);
        if (options.linkage == .dynamic) module.addRPath(lib);
    }
    for ([_][]const u8{ "ssl", "crypto" }) |name| module.linkSystemLibrary(name, .{
        .use_pkg_config = if (options.prefix == null) .yes else .no,
        .preferred_link_mode = options.linkage,
    });
    if (options.link_libcpp) module.link_libcpp = true;
}

fn isWasmTarget(target: ?std.Build.ResolvedTarget) bool {
    return if (target) |t| t.result.cpu.arch.isWasm() else false;
}

/// Puts a generated root above the app's main.zig, whose module it returns: `std.debug`
/// and the cwd go through `zx.io.Web`, as there is no OS.
pub fn bindingsRoot(b: *std.Build, exe: *std.Build.Step.Compile) *std.Build.Module {
    const root = exe.root_module;
    const app_main = b.createModule(.{
        .root_source_file = root.root_source_file,
        .target = root.resolved_target,
        .optimize = root.optimize,
    });
    var it = root.import_table.iterator();
    while (it.next()) |entry| app_main.addImport(entry.key_ptr.*, entry.value_ptr.*);
    root.root_source_file = b.addWriteFiles().add("bindings_root.zig", bindings_root_source);
    root.addImport("__zx_app_main", app_main);
    return app_main;
}

const bindings_root_source =
    \\const std = @import("std");
    \\const app = @import("__zx_app_main");
    \\
    \\pub const main = app.main;
    \\pub const std_options: std.Options = if (@hasDecl(app, "std_options")) app.std_options else .{};
    \\pub const panic = if (@hasDecl(app, "panic")) app.panic else std.debug.FullPanic(std.debug.defaultPanic);
    \\pub const std_options_cwd = @import("zx").io.Web.cwd;
    \\pub const std_options_debug_io = @import("zx").io.Web.io();
    \\
;

pub fn exportBindings(b: *std.Build, exe: *std.Build.Step.Compile) void {
    // Export only what the host calls, not every symbol (as rdynamic would):
    // smaller binaries, and the linker can drop unreachable code. Names set on the
    // exe before `init` are kept; set `exe.rdynamic = true` to export everything.
    // Zig's own wasm linker (`use_lld = false`) can't export `__stack_pointer`.
    const lld = exe.use_lld != false and exe.use_llvm != false;
    exe.root_module.export_symbol_names = std.mem.concat(b.allocator, []const u8, &.{
        &bindings_exports,
        if (lld) &.{"__stack_pointer"} else &.{},
        exe.root_module.export_symbol_names,
    }) catch @panic("OOM");
    exe.export_memory = true;
    // Edge runtimes instantiate a fresh memory per request, so the 16 MiB default stack is paid every time.
    if (exe.stack_size == null) exe.stack_size = 2 << 20;
}

/// Resolved init state passed to CLI/asset helpers.
const Resolved = struct {
    site_path: LazyPath,
    base_path: ?[]const u8,
    cli_path: ?LazyPath,
    steps: Options.CliOptions.Steps,
    features: Options.AppOptions.FeatureOptions = .default,
    client: Options.ClientOptions,
    static_path: ?LazyPath,
    /// Root of the JS bindings package (`pkg/ziex` prebuilt or esbuild output when `bindings.build` is set).
    ziex_js_root: LazyPath,
    element_injections: []const AddElementOptions = &.{},
    zig_path: []const u8,
    /// Absolute/cwd-relative path to the ziex `src/root.zig` module for LSP.
    zx_module_path: []const u8,
};

const AppOptsParams = struct {
    role: Role,
    base_path: ?[]const u8,
    server_port: ?u16,
    server_address: ?[]const u8,
    cli_command: []const u8,
    features: Options.AppOptions.FeatureOptions,
    omit_prerendered: bool = false,
    server_wasi_stdio: bool = false,
};

/// Reads `-Dziex-config`, which the zx CLI sets; a plain `zig build` uses the defaults.
fn buildConfig(b: *std.Build) Config {
    const source = b.option([]const u8, Config.option_name, "Ziex settings as ZON, set by the zx CLI (`zig build zx -- <command>`)") orelse return .{};
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return Config.parse(b.allocator, source, &diagnostics) catch |err| {
        switch (err) {
            error.ParseZon => diagnostics.log("-D" ++ Config.option_name),
            else => std.log.err("-D" ++ Config.option_name ++ ": {t}", .{err}),
        }
        std.process.exit(1);
    };
}

fn addAppOpts(b: *std.Build, params: AppOptsParams) *std.Build.Step.Options {
    const app_opts = b.addOptions();
    app_opts.addOption(Role, "role", params.role);
    app_opts.addOption(?[]const u8, "app_base_path", params.base_path);
    app_opts.addOption(?u16, "server_port", params.server_port);
    app_opts.addOption(?[]const u8, "server_address", params.server_address);
    app_opts.addOption([]const u8, "cli_command", params.cli_command);
    app_opts.addOption(bool, "omit_prerendered", params.omit_prerendered);
    app_opts.addOption(bool, "server_wasi_stdio", params.server_wasi_stdio);
    app_opts.addOption(bool, "feat_sqlite_server", if (params.features.sqlite) |s| s.server != null else false);
    app_opts.addOption(bool, "feat_sqlite_client", if (params.features.sqlite) |s| s.client != null else false);
    app_opts.addOption(bool, "feat_pg_server", if (params.features.postgres) |s| s.server != null else false);
    app_opts.addOption(bool, "feat_mysql_server", if (params.features.mysql) |s| s.server != null else false);
    app_opts.addOption(bool, "feat_kv_server", if (params.features.kv) |k| k.server != null else false);
    app_opts.addOption(bool, "feat_kv_client", if (params.features.kv) |k| k.client != null else false);
    app_opts.addOption(bool, "feat_cache_server", if (params.features.cache) |c| c.server != null else false);
    const ai: Options.AppOptions.FeatureOptions.AiOptions.AiServerOptions = if (params.features.ai) |a| a.server orelse .{} else .{};
    app_opts.addOption(bool, "feat_ai_server", if (params.features.ai) |a| a.server != null else false);
    app_opts.addOption([]const u8, "ai_provider", @tagName(ai.provider));
    const flag: Options.AppOptions.FeatureOptions.FlagOptions.FlagServerOptions = if (params.features.flag) |f| f.server orelse .{} else .{};
    app_opts.addOption(bool, "feat_flag_server", if (params.features.flag) |f| f.server != null else false);
    app_opts.addOption([]const u8, "flag_provider", @tagName(flag.provider));
    const email: Options.AppOptions.FeatureOptions.EmailOptions.EmailServerOptions = if (params.features.email) |e| e.server orelse .{} else .{};
    app_opts.addOption(bool, "feat_email_server", if (params.features.email) |e| e.server != null else false);
    app_opts.addOption([]const u8, "email_provider", @tagName(email.provider));
    const bucket: Options.AppOptions.FeatureOptions.BucketOptions.BucketServerOptions = if (params.features.bucket) |o| o.server orelse .{} else .{};
    app_opts.addOption(bool, "feat_bucket_server", if (params.features.bucket) |o| o.server != null else false);
    app_opts.addOption(?[]const u8, "bucket_provider", if (bucket.provider) |p| @tagName(p) else null);
    app_opts.addOption(bool, "feat_queue_server", if (params.features.queue) |q| q.server != null else false);
    const telemetry = if (params.features.telemetry) |t| t.server else null;
    app_opts.addOption(bool, "feat_telemetry_file", if (telemetry) |t| t.file else false);
    app_opts.addOption(bool, "feat_telemetry_http", if (telemetry) |t| t.http else false);
    return app_opts;
}

fn cliRun(b: *std.Build, zx_exe: ?*std.Build.Step.Compile, opts: Resolved) *std.Build.Step.Run {
    const run = appRun(b, zx_exe, opts);
    run.setEnvironmentVariable("ZIEX_MODULE_PATH", opts.zx_module_path);
    run.setEnvironmentVariable("ZIEX_ZIG_PATH", opts.zig_path);
    sortEnv(run);
    return run;
}

// A step that sets a variable copies the whole environment, and the cache hashes it in
// order; that order can change between runs (asdf's shim re-exports), missing every time.
fn sortEnv(run: *std.Build.Step.Run) void {
    const map = &run.getEnvMap().array_hash_map;
    const ByName = struct {
        keys: []const []const u8,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, ctx.keys[a], ctx.keys[b]);
        }
    };
    map.sort(ByName{ .keys = map.keys() });
}

// Sets no env: a step's env map is frozen at configure time and replaces the
// caller's, so the app would miss vars exported later (e.g. API keys).
// Hands this build's `-D` options to the `zig build` the CLI runs.
fn addDefineArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    for (b.package.user_input_options.keys(), b.package.user_input_options.values()) |name, value| switch (value) {
        .flag => run.addArgs(&.{ "--define", b.fmt("-D{s}", .{name}) }),
        .scalar => |s| run.addArgs(&.{ "--define", b.fmt("-D{s}={s}", .{ name, s }) }),
        .list => |list| for (list.items) |s| run.addArgs(&.{ "--define", b.fmt("-D{s}={s}", .{ name, s }) }),
        else => {},
    };
}

fn appRun(b: *std.Build, zx_exe: ?*std.Build.Step.Compile, opts: Resolved) *std.Build.Step.Run {
    return zxRun(b, zx_exe, opts.cli_path);
}

fn zxRun(b: *std.Build, zx_exe: ?*std.Build.Step.Compile, cli_path: ?LazyPath) *std.Build.Step.Run {
    if (cli_path) |path| {
        const r = std.Build.Step.Run.create(b, "run zx");
        r.addFileArg(path);
        return r;
    }
    return b.addRunArtifact(zx_exe orelse @panic("ziex: no zx on PATH and no host CLI artifact"));
}

/// Newline-separated route files under `site_path`, relative to it. Every route
/// directory is a configure dependency, so the list stays current under `--watch`.
// `worker.zig` files under the route dirs, relative to the app root (`pages/foo/worker.zig`).
/// Every `.zig` file under `site_path`.
fn sourceZigFiles(b: *std.Build, site_path: std.Build.LazyPath) []const std.Build.LazyPath {
    const io = b.graph.io;
    const owner = site_path.src_path.owner;
    const root = site_path.src_path.sub_path;
    var paths: std.ArrayList(std.Build.LazyPath) = .empty;
    var dir = owner.root().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var walker = dir.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit(io);
    while (walker.next(io) catch |err| std.debug.panic("unable to walk {s}: {t}", .{ root, err })) |entry| switch (entry.kind) {
        .directory => b.dependOnDirectoryContents(owner.path(b.pathJoin(&.{ root, entry.path }))),
        .file, .sym_link => if (std.mem.eql(u8, std.Io.Dir.path.extension(entry.basename), ".zig")) {
            paths.append(b.allocator, owner.path(b.pathJoin(&.{ root, entry.path }))) catch @panic("OOM");
        },
        else => {},
    };
    return paths.items;
}

fn hasStyles(b: *std.Build, site_path: std.Build.LazyPath) bool {
    for (sourceZigFiles(b, site_path)) |path| {
        const sub_path = path.src_path.sub_path;
        if (!std.mem.eql(u8, std.Io.Dir.path.basename(sub_path), "style.zig")) continue;
        b.dependOnFileContents(path);
        const root = path.src_path.owner.root();
        const source = root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ root.sub_path, sub_path }), b.allocator, .unlimited) catch continue;
        if (CliConstant.isStylesheet(source)) return true;
    }
    return false;
}

fn workerPaths(b: *std.Build, site_path: std.Build.LazyPath) []const []const u8 {
    const io = b.graph.io;
    const owner = site_path.src_path.owner;
    var rels: std.ArrayList([]const u8) = .empty;
    for (CliConstant.route_dirnames) |dirname| {
        const sub = b.pathJoin(&.{ site_path.src_path.sub_path, dirname });
        var dir = owner.root().openDir(io, sub, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = dir.walk(b.allocator) catch @panic("OOM");
        defer walker.deinit(io);
        while (walker.next(io) catch |err| std.debug.panic("unable to walk {s}: {t}", .{ sub, err })) |entry| {
            if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "worker.zig")) continue;
            const rel = b.pathJoin(&.{ dirname, entry.path });
            std.mem.replaceScalar(u8, rel, '\\', '/');
            rels.append(b.allocator, rel) catch @panic("OOM");
        }
    }
    return rels.items;
}

// `pages/notes/worker.zig` -> `pages/notes`, the name `Build.worker` takes.
fn workerDir(rel: []const u8) []const u8 {
    return std.Io.Dir.path.dirname(rel) orelse "";
}

fn zxWasmModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize, sqlite: bool) *std.Build.Module {
    return package.dependencyFromBuildZig(b.createNamespace(), build_zig, .{
        .optimize = optimize,
        .target = target,

        .lsp = false,
        .@"is-client" = true,
        .@"feature-sqlite" = sqlite,
    }).module("zx");
}

// One wasm per `worker.zig`, at `assets/_/workers/<name>.wasm` where `zx.client.Worker.of` looks for it.
fn addWorker(
    b: *std.Build,
    type_name: []const u8,
    asset: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: ?std.lang.Optimize,
    zx_module: *std.Build.Module,
    app_module: *std.Build.Module,
) *std.Build.Step.Compile {
    const root = b.addWriteFiles().add("worker_root.zig", b.fmt(
        \\const zx = @import("zx");
        \\const app = @import("app");
        \\
        \\pub const zx_worker = true;
        \\pub const std_options = zx.std_options;
        \\pub const std_options_cwd = zx.io.Web.cwd;
        \\pub const std_options_debug_io = zx.io.web_debug;
        \\
        \\comptime {{
        \\    zx.client.Worker.serve(app.workers.@"{s}");
        \\}}
        \\
    , .{type_name}));
    const exe = b.addExecutable(.{
        .name = b.fmt("worker-{s}", .{asset}),
        .root_module = b.createModule(.{
            .root_source_file = root,
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zx", .module = zx_module },
                .{ .name = "app", .module = app_module },
            },
        }),
    });
    exe.entry = .disabled;
    exe.export_memory = true;
    exe.rdynamic = true;
    // Workers always get files: OPFS sync access handles.
    withFdHandles(b, exe);
    return exe;
}

// Installs a worker's wasm like the app's: `assets/_/<route>/worker.dev.wasm` in dev,
// `worker.<hash>.wasm` otherwise. Returns a file holding its URL.
// The program that writes the CSS of the `style.zig` files in `styles`.
fn addStylesheet(
    b: *std.Build,
    zx_dep: *std.Build.Dependency,
    zx: *std.Build.Module,
    name: []const u8,
    styles: *std.Build.Module,
    after: ?*std.Build.Step,
) LazyPath {
    const exe = b.addExecutable(.{ .name = "styles", .root_module = b.createModule(.{
        .root_source_file = zx_dep.path("src/build/styles.zig"),
        .target = b.graph.host,
        .optimize = .debug,
        .imports = &.{ .{ .name = "zx", .module = zx }, .{ .name = "styles", .module = styles } },
    }) });
    if (after) |step| exe.step.dependOn(step);
    const run = b.addRunArtifact(exe);
    run.setName(b.fmt("write {s} styles", .{name}));
    return run.addOutputFileArg("styles.css");
}

// Installs each library's stylesheet and returns the `zx_styles` module that names their URLs.
fn libraryStyles(
    b: *std.Build,
    zx_dep: *std.Build.Dependency,
    zx_cli: ?*std.Build.Step.Compile,
    opts: Resolved,
    zx: *std.Build.Module,
    libraries: []const std.Build.Module.Import,
    is_dev_build: bool,
    stable: bool,
) LazyPath {
    const assets = b.addWriteFiles();
    var entries: std.ArrayList(u8) = .empty;
    for (libraries) |library| {
        library.module.addImport("zx", zx);
        const css = addStylesheet(b, zx_dep, zx, library.name, b.createModule(.{
            .root_source_file = b.addWriteFiles().add("styles.zig",
                \\pub const files = .{@import("style")};
                \\comptime {
                \\    if (!@hasDecl(files[0], "prefix")) @compileError("a library's styles need a `pub const prefix`");
                \\}
                \\
            ),
            .imports = &.{.{ .name = "style", .module = library.module }},
        }), null);

        const stem = if (is_dev_build) b.fmt("{s}.dev", .{library.name}) else library.name;
        const href_stem = html_util.prefixPathWithBasePath(b.allocator, opts.base_path, b.fmt("/assets/_/{s}", .{stem}));
        const href = if (stable) href: {
            installAsset(b, css, "_", b.fmt("{s}.css", .{stem}));
            break :href b.addWriteFiles().add("href", b.fmt("{s}.css", .{href_stem}));
        } else href: {
            const asset = addAsset(b, zx_cli, opts, css, stem, ".css");
            asset.run.setName(b.fmt("hash {s} styles", .{library.name}));
            installAssets(b, asset.dir, "_");
            asset.run.addArgs(&.{ "--href-stem", href_stem, "--href-out" });
            break :href asset.run.addOutputFileArg2("href", .{});
        };
        _ = assets.addCopyFile(href, b.fmt("{s}.href", .{library.name}));
        entries.print(b.allocator, "    .{{ \"{0s}\", @embedFile(\"{0s}.href\") }},\n", .{library.name}) catch @panic("OOM");
    }
    return assets.add("styles.zig", b.fmt(
        \\pub fn href(comptime name: []const u8) []const u8 {{
        \\    inline for (entries) |entry| {{
        \\        if (comptime @import("std").mem.eql(u8, entry[0], name)) return entry[1];
        \\    }}
        \\    @compileError("zx.style.href: " ++ name ++ " is not in the build's `app.styles`");
        \\}}
        \\
        \\const entries = .{{
        \\{s}}};
        \\
    , .{entries.items}));
}

fn addWorkerAsset(
    b: *std.Build,
    zx_cli: ?*std.Build.Step.Compile,
    opts: Resolved,
    exe: *std.Build.Step.Compile,
    rel: []const u8,
    is_dev_build: bool,
    stable: bool,
) LazyPath {
    // `pages/examples/worker/worker.zig` -> `examples/worker`.
    const dir = std.Io.Dir.path.dirname(rel) orelse "";
    const route = if (std.mem.findScalar(u8, dir, '/')) |i| dir[i + 1 ..] else "";
    const sub = if (route.len == 0) "_" else b.fmt("_/{s}", .{route});
    const stem = if (is_dev_build) "worker.dev" else "worker";

    const href_stem = html_util.prefixPathWithBasePath(b.allocator, opts.base_path, b.fmt("/assets/{s}/{s}", .{ sub, stem }));

    const asset = addAsset(b, zx_cli, opts, exe.getEmittedBin(), stem, ".wasm");
    asset.run.setName(b.fmt("generate {s} bindings", .{rel}));
    if (is_dev_build) mapDebugInfo(b, asset.run, opts);
    if (stable) {
        asset.run.addArg("--no-hash");
        // Written here, the URL keeps its path when the worker changes, so modules that embed it stay cached.
        for ([_][]const u8{ "wasm", "web.js" }) |ext| {
            const name = b.fmt("{s}.{s}", .{ stem, ext });
            installAsset(b, asset.dir.path(b, name), sub, name);
        }
        return b.addWriteFiles().add("href", b.fmt("{s}.wasm", .{href_stem}));
    }
    installAssets(b, asset.dir, sub);
    asset.run.addArgs(&.{ "--href-stem", href_stem, "--href-out" });
    return asset.run.addOutputFileArg2("href", .{});
}

// Keyed by app dir: the local cache may be shared across projects.
// Dev has its own: its manifest names other assets, and a build may run beside `zx dev`.
fn transpileStore(b: *std.Build, site_path: std.Build.LazyPath, dev: bool) std.Build.LazyPath {
    return b.graph.path(.local_cache, CliConstant.ziex_cache_dirname)
        .path(b, appCacheKey(b, site_path, dev))
        .path(b, CliConstant.transpile_store_dirname);
}

fn appCacheKey(b: *std.Build, site_path: std.Build.LazyPath, dev: bool) []const u8 {
    const arena = b.graph.arena;
    const root, const sub = switch (site_path) {
        .src_path => |sp| .{ sp.owner.root(), sp.sub_path },
        else => .{ b.root(), "" },
    };
    const rel = std.Io.Dir.path.join(arena, &.{ if (root.sub_path.len == 0) "." else root.sub_path, sub }) catch @panic("OOM");
    const abs = root.root_dir.handle.realPathFileAlloc(b.graph.io, rel, arena) catch rel;
    return b.fmt("{x}", .{std.hash.Wyhash.hash(@intFromBool(dev), abs)});
}

fn routeRoots(b: *std.Build, site_path: std.Build.LazyPath) []const u8 {
    const io = b.graph.io;
    const owner = site_path.src_path.owner;
    var rels: std.ArrayList([]const u8) = .empty;
    for (CliConstant.route_dirnames) |dirname| {
        const sub = b.pathJoin(&.{ site_path.src_path.sub_path, dirname });
        var dir = owner.root().openDir(io, sub, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        b.dependOnDirectoryContents(owner.path(sub));

        var walker = dir.walk(b.allocator) catch @panic("OOM");
        defer walker.deinit(io);
        while (walker.next(io) catch |err| std.debug.panic("unable to walk {s}: {t}", .{ sub, err })) |entry| switch (entry.kind) {
            .directory => b.dependOnDirectoryContents(owner.path(b.pathJoin(&.{ sub, entry.path }))),
            .file, .sym_link => if (CliConstant.isRouteRoot(entry.basename)) {
                rels.append(b.allocator, b.pathJoin(&.{ dirname, entry.path })) catch @panic("OOM");
            },
            else => {},
        };
    }
    std.mem.sort([]const u8, rels.items, {}, struct {
        fn less(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.order(u8, a, c) == .lt;
        }
    }.less);

    var out: std.ArrayList(u8) = .empty;
    for (rels.items) |rel| {
        out.appendSlice(b.allocator, rel) catch @panic("OOM");
        out.append(b.allocator, '\n') catch @panic("OOM");
    }
    return out.items;
}

// Forwards the root decls std reads from the app's main.zig.
const client_root_source =
    \\const std = @import("std");
    \\const app = @import("__zx_app_main");
    \\
    \\// Analyzing `main` reaches the client's `@export`s; it is never called.
    \\comptime {
    \\    if (@hasDecl(app, "main")) _ = &app.main;
    \\}
    \\
    \\pub const std_options: std.Options = if (@hasDecl(app, "std_options")) app.std_options else .{};
    \\pub const panic = if (@hasDecl(app, "panic")) app.panic else std.debug.FullPanic(std.debug.defaultPanic);
    \\pub const std_options_cwd = @import("zx").io.Web.cwd;
    \\pub const std_options_debug_io = @import("zx").io.web_debug;
    \\
;

// Freestanding `fd_t` is `void`; with libc std uses `std.c`'s i32. Nothing from the empty libc is linked.
fn withFdHandles(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.link_libc = true;
    compile.setLibCFile(wasm_libc.noLibc(b));
}

/// `.version` of the project's `build.zig.zon`, or "" without one.
fn projectVersion(b: *std.Build) []const u8 {
    const path = b.root().joinString(b.allocator, "build.zig.zon") catch @panic("OOM");
    const source = std.Io.Dir.cwd().readFileAllocOptions(b.graph.io, path, b.allocator, .limited(1 << 20), .of(u8), 0) catch return "";
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const zon = std.zon.parse.fromSlice(struct { version: []const u8 = "" }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch return "";
    return zon.version;
}

fn findZxInPath(b: *std.Build, expected_version: std.SemanticVersion) ?[]const u8 {
    const zx_path = b.findProgram(.{ .names = &.{"zx"} }) orelse return null;
    const stdout = switch (b.runFallible(&.{ zx_path, "version" }, .{ .stderr_behavior = .ignore })) {
        .success => |out| out,
        else => return null,
    };
    const trimmed = std.mem.trim(u8, stdout, &std.ascii.whitespace);
    const version = std.SemanticVersion.parse(trimmed) catch return null;
    if (version.order(expected_version) != .eq) return null;
    return zx_path;
}

// Runs `zx app asset` on `src`; `dir` gets `<stem><ext>`, or `<stem>.<hash><ext>` without `--no-hash`.
fn addAsset(
    b: *std.Build,
    zx_exe: ?*std.Build.Step.Compile,
    opts: Resolved,
    src: LazyPath,
    stem: []const u8,
    ext: []const u8,
) struct { run: *std.Build.Step.Run, dir: LazyPath } {
    const run = cliRun(b, zx_exe, opts);
    run.addArgs(&.{ "app", "asset" });
    run.addFileArg(src);
    run.addArg("--outdir");
    const dir = run.addOutputDirectoryArg2("asset", .{});
    run.addArgs(&.{ "--file-stem", stem, "--ext", ext, "--clean" });
    run.expectExitCode(0);
    return .{ .run = run, .dir = dir };
}

// Browsers then show the app's own sources of a wasm asset, not their transpiled copies.
fn mapDebugInfo(b: *std.Build, run: *std.Build.Step.Run, opts: Resolved) void {
    run.addArgs(&.{ "--map-debug", "--generated-dir" });
    run.addDirectoryArg2(transpileStore(b, opts.site_path, true), .{ .make_absolute = true });
    run.addArg("--source-dir");
    run.addDirectoryArg2(opts.site_path, .{ .make_absolute = true });
    run.addArg("--dep-file");
    _ = run.addDepFileOutputArg2("asset.d", .{});
}

fn installAsset(b: *std.Build, src: LazyPath, subdir: []const u8, name: []const u8) void {
    const install = b.addInstallFileWithDir(src, .{ .custom = "static" }, b.fmt("assets/{s}/{s}", .{ subdir, name }));
    b.getInstallStep().dependOn(&install.step);
}

// For hashed names, which are only known once the assets are built.
fn installAssets(b: *std.Build, dir: LazyPath, subdir: []const u8) void {
    const install = b.addInstallDirectory(.{
        .source_dir = dir,
        .install_dir = .{ .custom = "static/assets" },
        .install_subdir = subdir,
    });
    b.getInstallStep().dependOn(&install.step);
}

// A hashed asset whose URL goes into the manifest.
fn addStaticAssetRun(
    b: *std.Build,
    zx_exe: ?*std.Build.Step.Compile,
    opts: Resolved,
    manifest_in: LazyPath,
    src: LazyPath,
    href_stem: []const u8,
    file_stem: []const u8,
    file_ext: []const u8,
    kind: AddElementOptions.Id,
) struct { run: *std.Build.Step.Run, manifest_out: LazyPath } {
    const asset = addAsset(b, zx_exe, opts, src, file_stem, file_ext);
    asset.run.addArgs(&.{ "--href-stem", href_stem, "--kind", @tagName(kind), "--manifest" });
    asset.run.addFileArg(manifest_in);
    asset.run.addArg("--manifest-out");
    const manifest_out = asset.run.addOutputFileArg2("app.zon", .{});
    installAssets(b, asset.dir, "_");
    return .{ .run = asset.run, .manifest_out = manifest_out };
}

const Injections = struct {
    items: std.ArrayList(AddElementOptions) = .empty,
    wf: ?*std.Build.Step.WriteFile = null,

    pub fn add(self: *Injections, b: *std.Build, options: AddElementOptions) void {
        self.items.append(b.allocator, options) catch @panic("OOM");
        if (self.wf != null) _ = self.rewriteSeed(b);
    }

    pub fn seedBuildInjections(self: *Injections, b: *std.Build) !std.Build.LazyPath {
        self.wf = b.addWriteFiles();
        return self.rewriteSeed(b);
    }

    fn rewriteSeed(self: *Injections, b: *std.Build) std.Build.LazyPath {
        const wf = self.wf.?;

        var aw = std.Io.Writer.Allocating.init(b.allocator);
        defer aw.deinit();
        std.zon.stringify.serializeArbitraryDepth(self.items.items, .{ .whitespace = true }, &aw.writer) catch @panic("OOM");

        wf.embeds.clearRetainingCapacity();
        return wf.add("build-injections.zon", aw.written());
    }
};

// TODO: move to src/Build.zig
pub const Build = struct {
    pub const BuildZiex = struct {
        /// Set when the CLI was built from source (`cli.build` or no usable PATH `zx`).
        /// Null when a PATH / `cli.path` `zx` is used.
        exe: ?*std.Build.Step.Compile = null,
        /// Path to `zx` when taken from PATH or `cli.path`.
        path: ?LazyPath = null,
        zig_path: []const u8 = "zig",
    };

    pub const Runner = struct {
        // Name of the build step.
        name: []const u8,
        description: []const u8 = "Run the Ziex app with `-- serve` or `-- dev`",
        // The program. It listens on `ZIEX_INNER_PORT` under `dev`, otherwise on `PORT`,
        // and with `ZIEX_STOP_ON_EOF` set exits when its stdin closes. `dev` logs the requests
        // it exports as OTLP to `OTEL_EXPORTER_OTLP_ENDPOINT`. `ZIEX_VERSION` is for its banner.
        path: LazyPath,
        // Target the app is built for, unless `-Dtarget` is given.
        target: ?[]const u8 = null,
    };

    pub const BuildCommand = struct {
        transpile: *std.Build.Step.Run,
    };

    pub const App = struct {
        exe: *std.Build.Step.Compile,
        module: *std.Build.Module,
    };

    /// Output transformer: injects elements into the generated output
    pub const Transformer = struct {
        b: *std.Build,
        userdata: *anyopaque,

        pub fn addElement(self: Transformer, options: AddElementOptions) void {
            const injections: *Injections = @ptrCast(@alignCast(self.userdata));
            injections.add(self.b, options);
        }
    };

    build: *std.Build,

    /// The app's canonical `zx` module. Component modules created via
    /// `addComponent` are bound to this so the whole app shares one zx graph.
    zx_module: *std.Build.Module,

    /// The app's root executable and generated `app` module.
    app: App,

    cmd: BuildCommand,

    outdir: LazyPath,
    assetsdir: LazyPath,

    cli: BuildZiex,

    transformer: Transformer,

    clients: ?*Clients,

    /// Every platform this build compiles the app for: always `.server`, plus `.client`
    /// when the client wasm is built and `.worker` when the app has a `worker.zig`.
    platforms: []const Platform,

    /// One compilation of the app. Loop over `Build.platforms` to give each its own
    /// imports, e.g. to keep a C-backed module on the server or build it per target:
    ///
    ///     for (ziex_b.platforms) |p| {
    ///         if (p.kind == .client) continue;
    ///         const dep = b.dependency("foo", .{ .target = p.target, .optimize = p.optimize });
    ///         p.linkLibc(dep.module("foo"));
    ///         p.addImport("foo", dep.module("foo"));
    ///     }
    pub const Platform = struct {
        pub const Kind = enum { server, client, worker };

        kind: Kind,
        /// A worker's directory under the app, e.g. `pages/notes`; null on server and client.
        name: ?[]const u8 = null,
        build: *std.Build,
        target: std.Build.ResolvedTarget,
        optimize: std.lang.Optimize,
        /// The modules an import is added to.
        modules: []const *std.Build.Module,
        /// Null on the server, which uses modules as they are.
        retarget: ?*Retarget,
        /// `pkg/wasm-libc`, or null where the target has a real libc to link: native and WASI servers.
        libc: ?*std.Build.Dependency,

        /// Add `mod` to this platform's app under `name`.
        pub fn addImport(self: Platform, name: []const u8, mod: *std.Build.Module) void {
            const m = if (self.retarget) |r| r.get(mod) else mod;
            for (self.modules) |dst| dst.addImport(name, m);
        }

        /// The target to build a C or C++ dependency for before `linkLibc`. Without a real
        /// libc that is WASI, whose settings such a package has (no threads, no exceptions).
        pub fn libcTarget(self: Platform) std.Build.ResolvedTarget {
            if (self.libc == null) return self.target;
            return self.build.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
        }

        /// Make C and C++ code linked under `mod` (built for `libcTarget`) work here. No-op
        /// where there is a real libc. Client, worker and edge wasm have none, so `mod` gets
        /// ziex's: Zig's own libc, with stdio on the host's log and no files. C++ has to be
        /// in a static library, and has no exceptions.
        pub fn linkLibc(self: Platform, mod: *std.Build.Module) void {
            const libc = self.libc orelse return;
            var seen: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
            defer seen.deinit(self.build.allocator);
            if (self.useLibcHeaders(mod, &seen)) mod.addObjectFile(libc.artifact("c++").getEmittedBin());
            // By path: as a step, it would have the wasm link Zig's libc too.
            mod.addObjectFile(libc.artifact("c").getEmittedBin());
        }

        // Whether any of it is C++.
        fn useLibcHeaders(self: Platform, mod: *std.Build.Module, seen: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) bool {
            if ((seen.getOrPut(self.build.allocator, mod) catch @panic("OOM")).found_existing) return false;
            const include = self.libc.?.path("include");
            var cpp = mod.link_libcpp orelse false;
            if (cpp or (mod.link_libc orelse false)) wasm_libc.includeHeaders(self.build, include, mod);
            // Part of this wasm, which has no libc to link.
            if (mod.resolved_target != null) mod.resolved_target = self.target;
            mod.link_libc = null;
            mod.link_libcpp = null;
            for (mod.link_objects.items) |*obj| switch (obj.*) {
                .other_step => |step| if (step.isStaticLibrary()) {
                    if (step.root_module.link_libcpp orelse false) cpp = true;
                    if (!(seen.getOrPut(self.build.allocator, step.root_module) catch @panic("OOM")).found_existing)
                        wasm_libc.useHeaders(self.build, include, step, self.target);
                    obj.* = .{ .static_path = step.getEmittedBin() };
                },
                else => {},
            };
            var it = mod.import_table.iterator();
            while (it.next()) |e| {
                if (self.useLibcHeaders(e.value_ptr.*, seen)) cpp = true;
            }
            return cpp;
        }
    };

    /// The platform of `kind`, or null when this build doesn't compile it.
    /// Each worker is its own platform: use `worker` for one by name.
    pub fn platform(self: Build, kind: Platform.Kind) ?Platform {
        for (self.platforms) |p| if (p.kind == kind) return p;
        return null;
    }

    /// The worker at `name`, its directory under the app (`pages/notes` for
    /// `app/pages/notes/worker.zig`), or null when the client wasm isn't built.
    pub fn worker(self: Build, name: []const u8) ?Platform {
        for (self.platforms) |p| if (p.kind == .worker and std.mem.eql(u8, p.name.?, name)) return p;
        if (self.platform(.client) != null) std.debug.panic("no worker.zig in app/{s}", .{name});
        return null;
    }

    /// Transpile a `.zx` component file and return a Zig module wired to this
    /// app's canonical `zx` module.
    pub fn addComponent(self: Build, options: build_zig.TranslatedZx.Options) *std.Build.Module {
        var component_options = options;
        // Inherit the app's target/optimize unless the caller overrode them.
        if (component_options.target == null) component_options.target = self.zx_module.resolved_target;
        if (component_options.optimize == null) component_options.optimize = self.zx_module.optimize;

        const mod = build_zig.addTranslateZx(self.build, component_options).createModule();
        mod.addImport("zx", self.zx_module);
        if (self.clients) |c| c.add(mod);
        return mod;
    }

    /// Like `addComponent`, but also imports the resulting module onto the app's
    /// root module and generated `app` module under `name`.
    pub fn addComponentImport(self: Build, name: []const u8, options: build_zig.TranslatedZx.Options) void {
        const mod = self.addComponent(options);
        self.addImport(name, mod);
    }

    /// Add `mod` under `name` to the app on every platform: server, client and worker.
    /// Use `platforms` to add to only some, or a different module per platform.
    pub fn addImport(self: Build, name: []const u8, mod: *std.Build.Module) void {
        for (self.platforms) |p| p.addImport(name, mod);
        if (self.clients) |c| c.add(mod);
    }

    // Adds `zig build <name> -- serve` and `-- dev`, which run the app under another program,
    // such as workerd for an edge build.
    pub fn addRunner(self: Build, runner: Runner) *std.Build.Step {
        const b = self.build;
        const cmd = zxRun(b, self.cli.exe, self.cli.path);
        // The subcommand comes first, and its flags are the same for both.
        cmd.addPassthruArgs();
        cmd.addArgs(&.{ "--zig-path", self.cli.zig_path, "--runner" });
        cmd.addFileArg(runner.path);
        addDefineArgs(b, cmd);
        if (runner.target) |target| if (!b.package.user_input_options.contains("target"))
            cmd.addArgs(&.{ "--define", b.fmt("-Dtarget={s}", .{target}) });
        const step = b.step(runner.name, runner.description);
        step.dependOn(&cmd.step);
        return step;
    }
};
