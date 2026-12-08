const std = @import("std");
const ziex = @import("ziex");

const build_zon = @import("build.zig.zon");

const ServerBackend = enum {
    std,
    auto,
    dusty,
};

const WranglerCommand = enum {
    dev,
    deploy,
    build,
    @"-",
};

pub fn build(b: *std.Build) !void {
    // --- Target and Optimize from `zig build` arguments ---
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const id = assetId(b, optimize);
    const log_level = b.option(std.log.Level, "log-level", "Log level: debug, info, warn, error") orelse .info;
    const server_backend = b.option(ServerBackend, "server", "Server backend: std, auto, dusty") orelse .auto;
    const build_zig = b.option(bool, "build-zig", "Build zig/compiler_rt wasm from source") orelse false;

    const jsbinding_name = b.fmt("app.{s}.js", .{id});

    const app_features: ziex.InitOptions.AppOptions.FeatureOptions = .{
        .sqlite = .{ .server = .enabled, .worker = .enabled },
        .postgres = .enabled,
        .mysql = .enabled,
        .kv = .enabled,
        .cache = .enabled,
        .flag = .{ .server = .{ .provider = .kv } },
        .ai = .{ .server = .{ .provider = .openai } },
    };
    const app_client: ziex.InitOptions.ClientOptions = .{
        .bindings = .{
            .href = b.fmt("/assets/{s}", .{jsbinding_name}),
            .install_subdir = "pkg/ziex",
            .build = .enabled,
        },
        .wasm = .{
            .optimize = if (optimize == .debug) null else .fast,
        },
    };

    // --- Deps --- //
    const ziex_dep = b.dependency("ziex", .{ .optimize = optimize, .target = target });
    const tree_sitter_dep = ziex_dep.builder.dependency("tree_sitter", .{ .optimize = optimize, .target = target });
    const tree_sitter_zx_dep = ziex_dep.builder.dependency("tree_sitter_zx", .{ .optimize = optimize, .target = target, .@"build-shared" = false });
    // const tree_sitter_mdzx_dep = ziex_dep.builder.dependency("tree_sitter_mdzx", .{ .optimize = optimize, .target = target, .@"build-shared" = false });
    const ziex_js_dep = b.dependency("ziex_js", .{
        .optimize = optimize,
        .target = target,
        .@"from-source" = true,
        .@"type-decl" = false,
        .@"feature-kv-client" = if (app_features.kv) |k| k.client != null else false,
        .@"feature-kv-server" = if (app_features.kv) |k| k.server != null else false,
        .@"feature-sqlite" = if (app_features.sqlite) |s| s.server != null else false,
        .@"feature-wasm-client" = app_client.wasm.link,
    });

    const pg_step = b.step("pg", "Install playground assets");
    const playground_zig_version = "0.17.0";

    // --- Playground Assets --- //
    {
        const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
        const wasm_optimize: std.lang.Optimize = .small;

        const zx_wasm_dep = b.dependency("ziex", .{ .target = wasm_target, .optimize = wasm_optimize, .lsp = true });
        const zx_exe = zx_wasm_dep.artifact("zx");

        // -- sources.tar.gz: Zig's lib/ and the zx sources (zx/src), always loaded together
        const sources = b.addWriteFiles();
        _ = sources.addCopyDirectory(zx_wasm_dep.path("src"), "zx/src", .{});

        const ziex_js_files = ziex_js_dep.namedWriteFiles("ziex_js");
        const pg_init_js = ziex_js_files.getDirectory().path(b, "wasm/init.js");

        const playground_assets = b.addNamedWriteFiles("playground_assets");
        _ = playground_assets.addCopyFile(zx_exe.getEmittedBin(), b.fmt("zx-{s}-{s}.wasm", .{ ziex.info.version, id }));
        _ = playground_assets.addCopyFile(pg_init_js, "init.js");
        _ = playground_assets.addCopyFile(ziex_js_files.getDirectory().path(b, "runtime/sandbox.js"), b.fmt("sandbox-{s}-{s}.js", .{ ziex.info.version, id }));

        if (build_zig) {
            const zig_dep = b.dependency("zig", .{
                .target = wasm_target,
                .optimize = wasm_optimize,
                .@"version-string" = @as([]const u8, playground_zig_version),
                .@"no-lib" = true,
                .dev = "wasm",
            });

            const lib_compiler_rt = b.addLibrary(.{
                .linkage = .static,
                .name = "compiler_rt",
                .root_module = b.createModule(.{
                    .root_source_file = zig_dep.path("lib/compiler_rt.zig"),
                    .target = wasm_target,
                    .optimize = wasm_optimize,
                }),
            });
            const zig_exe = zig_dep.artifact("zig");

            const lib = zig_dep.path("lib");
            _ = sources.addCopyDirectory(lib.path(b, "std"), "lib/std", .{});
            _ = sources.addCopyDirectory(lib.path(b, "compiler_rt"), "lib/compiler_rt", .{});
            for ([_][]const u8{ "ubsan_rt.zig", "compiler_rt.zig", "c.zig", "fuzzer.zig", "zig.h", "compiler/test_runner.zig" }) |f|
                _ = sources.addCopyFile(lib.path(b, f), b.fmt("lib/{s}", .{f}));

            _ = playground_assets.addCopyFile(zig_exe.getEmittedBin(), b.fmt("zig-{s}.wasm", .{playground_zig_version}));
            _ = playground_assets.addCopyFile(lib_compiler_rt.getEmittedBin(), b.fmt("libcompiler_rt-{s}.a", .{playground_zig_version}));
        } else zigc: {
            // Don't return early on a cold cache: later options (-Dziex-config) must still be declared.
            const zigc_wasm_dep = b.lazyDependency("zigc_wasm", .{});
            const zigc_lib_dep = b.lazyDependency("zigc_lib", .{});
            const zigc_wasm = zigc_wasm_dep orelse break :zigc;
            const zigc_lib = zigc_lib_dep orelse break :zigc;

            const lib_compiler_rt = b.addLibrary(.{
                .linkage = .static,
                .name = "compiler_rt",
                .root_module = b.createModule(.{
                    .root_source_file = zigc_lib.path("compiler_rt.zig"),
                    .target = wasm_target,
                    .optimize = wasm_optimize,
                }),
            });

            _ = sources.addCopyDirectory(zigc_lib.path("std"), "lib/std", .{});
            _ = sources.addCopyDirectory(zigc_lib.path("compiler_rt"), "lib/compiler_rt", .{});
            for ([_][]const u8{ "ubsan_rt.zig", "compiler_rt.zig", "c.zig", "fuzzer.zig", "zig.h", "compiler/test_runner.zig" }) |f|
                _ = sources.addCopyFile(zigc_lib.path(f), b.fmt("lib/{s}", .{f}));

            _ = playground_assets.addCopyFile(
                zigc_wasm.path("bin/zig.wasm"),
                b.fmt("zig-{s}.wasm", .{playground_zig_version}),
            );
            _ = playground_assets.addCopyFile(
                lib_compiler_rt.getEmittedBin(),
                b.fmt("libcompiler_rt-{s}.a", .{playground_zig_version}),
            );
        }

        const run_tar = b.addSystemCommand(&.{ "tar", "-czf" });
        run_tar.setName("pack playground sources");
        const sources_tar = run_tar.addOutputFileArg2("sources.tar.gz", .{});
        run_tar.addArgs(&.{ "--exclude", "zx/src/cli", "--exclude", "zx/src/cli.zig", "--exclude", "zx/src/lsp", "--exclude", "zx/src/tui", "--exclude", "zx/src/main.zig", "-C" });
        run_tar.addDirectoryArg2(sources.getDirectory(), .{});
        run_tar.addArgs(&.{ "lib", "zx" });
        _ = playground_assets.addCopyFile(sources_tar, b.fmt("sources-{s}-{s}.tar.gz", .{ ziex.info.version, id }));

        const install_pg = b.addInstallDirectory(.{
            .source_dir = playground_assets.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "static/assets/playground",
        });
        install_pg.step.name = "install playground wasm assets";

        // -- Steps: pg - installs playground assets --- //
        pg_step.dependOn(&install_pg.step);
    }

    const wrangler_cmd = std.meta.stringToEnum(
        WranglerCommand,
        b.graph.environ_map.get("WRANGLER_COMMAND") orelse "-",
    ) orelse .@"-";

    // --- Ziex App Executable --- //
    const app_exe = b.addExecutable(.{
        .name = "ziex_dev",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = target,
            .optimize = if (wrangler_cmd == .dev) .debug else optimize,
        }),
    });
    app_exe.step.dependOn(pg_step);

    // --- Ziex setup: wires dependencies and adds `zx`/`dev` build steps --- //
    var zx = try ziex.init(b, app_exe, .{
        .app = .{
            // .path = b.path("app"),
            // .base_path = "/test",
            .features = app_features,
            .client = app_client,
            .server = .{
                .transport = switch (server_backend) {
                    .std => .std,
                    .auto, .dusty => .auto,
                },
            },
        },
        .cli = .{ .build = .enabled, .optimize = .debug, .log_level = log_level },
    });
    // Pure Zig: the same module serves the server, client and worker.
    zx.addImport("cli_args", ziex_dep.module("cli_args"));
    zx.addImport("initoptions", b.createModule(.{
        .root_source_file = b.path("../src/build/init/InitOptions.zig"),
        .target = target,
        .optimize = optimize,
    }));
    zx.addImport("geist_fonts", addGeistFontsModule(b));
    zx.addImport("branding", addBrandingModule(b));
    // Asset names the playground worker fetches (see app/pages/playground/worker.zig).
    zx.addImport("playground_assets", b.createModule(.{
        .root_source_file = b.addWriteFiles().add("playground_assets.zig", b.fmt(
            \\pub const zig_version = "{s}";
            \\pub const zx_version = "{s}-{s}";
            \\
        , .{ playground_zig_version, ziex.info.version, id })),
    }));
    const site_opts = b.addOptions();
    site_opts.addOption(bool, "use_dusty", server_backend == .dusty);
    zx.addImport("site_opts", site_opts.createModule());

    // Server only: C libraries and the server runtime.
    const server = zx.platform(.server).?;
    server.addImport("tree_sitter", tree_sitter_dep.module("tree_sitter"));
    server.addImport("tree_sitter_zx", tree_sitter_zx_dep.module("tree_sitter_zx"));
    // The SQL studio tokenizes in a Web Worker (app/pages/examples/studio/worker.zig).
    if (zx.platform(.worker)) |worker| {
        const ts_mod = ziex_dep.builder.dependency("tree_sitter", .{ .target = worker.target, .optimize = worker.optimize }).module("tree_sitter");
        const sql_mod = addTreeSitterSqlModule(b, worker.target, worker.optimize);
        worker.linkLibc(ts_mod);
        worker.linkLibc(sql_mod);
        worker.addImport("tree_sitter", ts_mod);
        worker.addImport("tree_sitter_sql", sql_mod);
    }
    if (target.result.os.tag != .freestanding)
        server.addImport("lunasvg", b.dependency("lunasvg", .{ .optimize = optimize, .target = target }).module("lunasvg"));
    if (!target.result.cpu.arch.isWasm() and server_backend == .dusty) {
        const dusty_mod = b.dependency("dusty", .{ .target = target, .optimize = optimize, .use_tls = false }).module("dusty");
        const zio_mod = b.dependency("zio", .{ .target = target, .optimize = optimize }).module("zio");
        dusty_mod.addImport("zio", zio_mod);
        server.addImport("zio", zio_mod);
        server.addImport("dusty", dusty_mod);
    }

    // --- ZX Components --- //
    if (true) {
        // Single File
        const icons_mod = zx.addComponent(.{ .root_source_file = b.path("component/icon.zx") });
        zx.app.module.addImport("icon", icons_mod);
        // multifile
        zx.addComponentImport("component", .{ .root_source_file = b.path("component/main.zx") });
        // from deps
        const ui_dep = b.dependency("ui", .{});
        const ui_mod = ui_dep.module("ui");
        ui_mod.addImport("zx", zx.zx_module);
        zx.addImport("ui", ui_mod);

        // templates/_base pages, mounted under /template
        const template_path = b.path("../templates/_base/app/pages");
        const template_pages = [_]struct { []const u8, []const u8 }{
            .{ "tmpl_layout", "layout.zx" },
            .{ "tmpl_home", "page.zx" },
            .{ "tmpl_form", "form/page.zx" },
            .{ "tmpl_actions", "actions/page.zx" },
            .{ "tmpl_events", "events/page.zx" },
            .{ "tmpl_db", "db/page.zx" },
            .{ "tmpl_kv", "kv/page.zx" },
        };
        for (template_pages) |page| {
            const mod = zx.addComponent(.{ .root_source_file = template_path.path(b, page[1]) });
            zx.addImport(page[0], mod);
        }
        // Template stylesheet, at the /assets/style.css path its layout links to
        const template_css = b.addInstallFile(b.path("../templates/_base/app/assets/style.css"), "static/assets/style.css");
        b.default_step.dependOn(&template_css.step);

        // /bench: CSR js-framework-benchmark from bench/ziex
        const bench_csr_mod = zx.addComponent(.{
            .root_source_file = b.path("../bench/ziex/app/pages/js-framework-benchmark/csr/page.zx"),
        });
        zx.addImport("bench_csr", bench_csr_mod);
    }

    // node_modules for tailwind/esbuild; reruns only when package.json/lockfile change.
    const npm_install = npm.addInstall(b, .{ .config = .{ .cwd = b.path("") } });
    if (npm.nodePath(b)) |node| tailwindcss.setNodePath(node);

    if (true) {
        const tailwindcss_b = tailwindcss.addBuild(b, .{
            .config = .{
                .input = b.path("app/styles/tailwind.css"),
                // .minify = true,
                // .optimize = true,
                // .map = false,
            },
        });
        npm_install.dependOn(&tailwindcss_b.run.step);
        const css_install = b.addInstallFile(tailwindcss_b.file, "static/assets/_/tailwind.css");
        css_install.step.name = "install tailwind.css";
        b.default_step.dependOn(&css_install.step);
    }

    if (true) {
        const css_builds = tailwindcss.addBuilds(b, &.{
            .{
                .name = "docs",
                .config = .{
                    .input = b.path("app/assets/docs.css"),
                    // .minify = true,
                    .optimize = true,
                    // .map = false,
                },
            },
            .{
                .name = "home",
                .config = .{
                    .input = b.path("app/assets/home.css"),
                    // .minify = true,
                    .optimize = true,
                    // .map = false,
                },
            },
        });

        for (css_builds) |css_build| {
            npm_install.dependOn(&css_build.run.step);
            const css_fn = css_build.name orelse return error.MissingName;
            const css_install = b.addInstallFile(css_build.file, b.fmt("static/assets/_/{s}.css", .{css_fn}));
            css_install.step.name = b.fmt("install {s}.css", .{css_fn});
            b.default_step.dependOn(&css_install.step);
        }
    }

    if (true) {
        const is_release = optimize != .debug;
        const build_client_wasm = app_client.wasm.link;
        if (build_client_wasm and app_client.bindings.link) {
            const ziex_js_files = ziex_js_dep.namedWriteFiles("ziex_js");
            const init_name = if (is_release) "init.js" else "init.dev.js";
            const init_js = ziex_js_files.getDirectory().path(b, b.fmt("wasm/{s}", .{init_name}));
            const install_main_js = b.addInstallFile(init_js, b.fmt("static/assets/{s}", .{jsbinding_name}));
            install_main_js.step.name = "install app.js bindings";
            b.default_step.dependOn(&install_main_js.step);
        }
    }

    // The playground's editor island (CodeMirror) and the preview's request hook.
    if (true) {
        const editor = esbuild.addBuild(b, .{
            .name = "playground_editor",
            .config = .{
                .entrypoints = &.{b.path("app/pages/playground/editor/editor.ts")},
                .format = .esm,
                .splitting = false,
                .platform = .browser,
                .minify = optimize != .debug,
            },
        });
        npm_install.dependOn(&editor.run.step);
        const install_editor = b.addInstallDirectory(.{
            .source_dir = editor.dir,
            .install_dir = .prefix,
            .install_subdir = "static/assets/playground",
        });
        install_editor.step.name = "install playground editor";
        b.default_step.dependOn(&install_editor.step);

        // Routes the preview's own requests (fetch, links, forms) to the playground page.
        const pg_preview = esbuild.addBuild(b, .{
            .name = "playground_preview",
            .config = .{
                .entrypoints = &.{
                    b.path("app/pages/playground/preview/preview.ts"),
                    b.path("app/pages/playground/preview/bridge.ts"),
                },
                .format = .esm,
                .splitting = false,
                .platform = .browser,
                .minify = optimize != .debug,
            },
        });
        npm_install.dependOn(&pg_preview.run.step);
        const install_preview = b.addInstallDirectory(.{
            .source_dir = pg_preview.dir,
            .install_dir = .prefix,
            .install_subdir = "static/assets/playground",
        });
        install_preview.step.name = "install playground preview";
        b.default_step.dependOn(&install_preview.step);
    }

    // React twins of the /bench benchmarks (CSR rows at /bench/react, table at /bench/table/reactjs).
    for ([_][2][]const u8{
        .{ "app/pages/bench/react/react.tsx", "static/assets/bench" },
        .{ "app/pages/bench/table/reactjs/index.tsx", "static/assets/bench/table" },
        .{ "app/pages/examples/virtual-list/react/index.tsx", "static/assets/examples/virtual-list" },
    }) |entry| {
        const react_bench = esbuild.addBuild(b, .{
            .name = "bench_react",
            .config = .{
                .entrypoints = &.{b.path(entry[0])},
                .format = .esm,
                .platform = .browser,
                .minify = true,
                .define = &.{.{ .key = "process.env.NODE_ENV", .value = "\"production\"" }},
            },
        });
        npm_install.dependOn(&react_bench.run.step);
        const install_react_bench = b.addInstallDirectory(.{
            .source_dir = react_bench.dir,
            .install_dir = .prefix,
            .install_subdir = entry[1],
        });
        install_react_bench.step.name = "install react bench";
        b.default_step.dependOn(&install_react_bench.step);
    }

    if (true) {
        const branding_dep = b.dependency("branding", .{});
        const install_branding = b.addInstallDirectory(.{
            .source_dir = branding_dep.path("."),
            .install_dir = .prefix,
            .install_subdir = "static/assets/branding",
            .include_extensions = &.{ "webp", "svg", "png", "gif" },
        });
        install_branding.step.name = "install branding";
        b.default_step.dependOn(&install_branding.step);
    }
}

// Cache-busting id: hash of the sources packed into / compiled for the playground and client assets
fn assetId(b: *std.Build, _: std.lang.Optimize) []const u8 {
    const io = b.graph.io;
    const dirs = [_][]const u8{ "../src", "../pkg/ziex/src" };
    var hasher = std.hash.Wyhash.init(0);
    for (dirs) |sub| {
        var dir = b.root.openDir(io, sub, .{ .iterate = true }) catch |err|
            std.debug.panic("unable to open {s}: {t}", .{ sub, err });
        defer dir.close(io);
        b.dependOnDirectoryContents(b.path(sub));

        var files: std.ArrayList([]const u8) = .empty;
        var walker = dir.walk(b.allocator) catch @panic("OOM");
        defer walker.deinit();
        while (walker.next(io) catch |err| std.debug.panic("unable to walk {s}: {t}", .{ sub, err })) |entry| switch (entry.kind) {
            .directory => b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ sub, entry.path }))),
            .file => files.append(b.allocator, b.graph.dupeString(entry.path)) catch @panic("OOM"),
            else => {},
        };
        // Walk order is fs-dependent
        std.mem.sort([]const u8, files.items, {}, struct {
            fn less(_: void, a: []const u8, c: []const u8) bool {
                return std.mem.order(u8, a, c) == .lt;
            }
        }.less);

        for (files.items) |rel| {
            const data = dir.readFileAlloc(io, rel, b.allocator, .unlimited) catch |err|
                std.debug.panic("unable to read {s}/{s}: {t}", .{ sub, rel, err });
            b.dependOnFileContents(b.path(b.pathJoin(&.{ sub, rel })));
            hasher.update(rel);
            hasher.update(&.{0});
            hasher.update(data);
            b.allocator.free(data);
        }
    }
    return b.fmt("{x:0>8}", .{@as(u32, @truncate(hasher.final()))});
}

fn addGeistFontsModule(b: *std.Build) *std.Build.Module {
    const geist = b.dependency("geist_font", .{});
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(geist.path("Geist/ttf/Geist-Regular.ttf"), "Geist-Regular.ttf");
    _ = wf.addCopyFile(geist.path("Geist/ttf/Geist-Bold.ttf"), "Geist-Bold.ttf");
    const root = wf.add("root.zig",
        \\pub const regular = @embedFile("Geist-Regular.ttf");
        \\pub const bold = @embedFile("Geist-Bold.ttf");
        \\
    );
    return b.createModule(.{
        .root_source_file = root,
    });
}

fn addTreeSitterSqlModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const dep = b.dependency("tree_sitter_sql", .{});
    const lib = b.addLibrary(.{
        .name = "tree-sitter-sql",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    lib.root_module.addIncludePath(dep.path("src"));
    lib.root_module.addCSourceFiles(.{ .root = dep.path("src"), .files = &.{ "parser.c", "scanner.c" }, .flags = &.{"-std=c11"} });

    const mod = b.createModule(.{
        .root_source_file = b.addWriteFiles().add("root.zig",
            \\extern fn tree_sitter_sql() callconv(.c) *const anyopaque;
            \\
            \\pub fn language() *const anyopaque {
            \\    return tree_sitter_sql();
            \\}
            \\
        ),
        .target = target,
        .optimize = optimize,
    });
    mod.linkLibrary(lib);
    return mod;
}

fn addBrandingModule(b: *std.Build) *std.Build.Module {
    const branding = b.dependency("branding", .{});
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(branding.path("banner-animated.svg"), "banner-animated.svg");
    const root = wf.add("root.zig",
        \\pub const banner_animated = @embedFile("banner-animated.svg");
        \\
    );
    return b.createModule(.{
        .root_source_file = root,
    });
}

const esbuild = @import("esbuild");
const tailwindcss = @import("tailwindcss");
const npm = @import("npm");
