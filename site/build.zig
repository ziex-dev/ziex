const std = @import("std");
const ziex = @import("ziex");
const Kit = @import("kit");
const tree_sitter_zx = @import("tree_sitter_zx");
const tree_sitter_mdzx = @import("tree_sitter_mdzx");

const build_zon = @import("build.zig.zon");

const ServerBackend = enum {
    std,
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
    const server_backend = b.option(ServerBackend, "transport", "Server backend: std (default), dusty") orelse .std;
    const build_zig = b.option(bool, "build-zig", "Build zig/compiler_rt wasm from source") orelse false;

    const app_features: ziex.InitOptions.AppOptions.FeatureOptions = .{
        .sqlite = .{
            .server = .enabled,
        },
        .postgres = .enabled,
        .mysql = .enabled,
        .kv = .enabled,
        .cache = .enabled,
        .flag = .{ .server = .{ .provider = .kv } },
        .ai = .{ .server = .{ .provider = .openai } },
        .email = .{ .server = .{ .provider = .resend } },
    };
    const app_client: ziex.InitOptions.ClientOptions = .{
        .bindings = .{
            .install_subdir = "pkg/ziex",
            .build = .enabled,
        },
        .wasm = .{
            .optimize = if (optimize == .debug) null else .fast,
        },
    };

    // --- Deps --- //
    const ziex_dep = b.dependency("ziex", .{ .optimize = optimize, .target = target });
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
    const install_pg = pg: {
        const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
        const wasm_optimize: std.lang.Optimize = .small;

        const zx_wasm_dep = b.dependency("ziex", .{ .target = wasm_target, .optimize = wasm_optimize, .lsp = true });
        const zx_exe = zx_wasm_dep.artifact("zx");

        // -- sources.tar.gz: Zig's lib/ and the packages that come with the playground, always
        // loaded together. A project depends on one with `.path = "../<org>/<name>"`.
        const ziex_dir = "packages/ziex-dev/ziex";
        const sources = b.addWriteFiles();
        _ = sources.addCopyDirectory(zx_wasm_dep.path("src"), ziex_dir ++ "/src", .{ .exclude_extensions = &.{"cli.zig"} });
        for ([_][]const u8{ "build.zig", "build.zig.zon" }) |f|
            _ = sources.addCopyFile(zx_wasm_dep.path(f), b.fmt("{s}/{s}", .{ ziex_dir, f }));
        // build.zig imports it.
        _ = sources.addCopyDirectory(zx_wasm_dep.path("pkg/wasm-libc"), ziex_dir ++ "/pkg/wasm-libc", .{});
        // zx.wasm and the site's JS stand in for these, and `zx init` has nothing to embed.
        _ = sources.addCopyFile(b.path("app/playground/maker/cli.zig"), ziex_dir ++ "/src/cli.zig");
        _ = sources.addCopyFile(b.path("app/playground/maker/ziex_js.zig"), ziex_dir ++ "/pkg/ziex/build.zig");
        _ = sources.addCopyFile(b.path("app/playground/maker/ziex_js.zon"), ziex_dir ++ "/pkg/ziex/build.zig.zon");
        _ = sources.addCopyDirectory(b.path("app/playground/maker/db_sqlite"), ziex_dir ++ "/pkg/db-sqlite", .{});
        _ = sources.add(ziex_dir ++ "/templates/Template.zig", "pub const sources = [_]struct { dir: []const u8, path: []const u8 }{};\n");

        const ziex_js_files = ziex_js_dep.namedWriteFiles("ziex_js");
        const pg_init_js = ziex_js_files.getDirectory().path(b, "wasm/init.js");

        const playground_assets = b.addNamedWriteFiles("playground_assets");
        _ = playground_assets.addCopyFile(growsInSteps(b, zx_exe.getEmittedBin()), b.fmt("zx-{s}-{s}.wasm", .{ ziex.info.version, id }));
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
            const patched = addMaker(b, lib, wasm_target, playground_assets);
            _ = sources.addCopyDirectory(patched.path(b, "std"), "lib/std", .{});
            _ = sources.addCopyDirectory(lib.path(b, "compiler_rt"), "lib/compiler_rt", .{});
            for ([_][]const u8{ "ubsan_rt.zig", "compiler_rt.zig", "c.zig", "fuzzer.zig", "zig.h", "compiler/test_runner.zig", "compiler/configurer.zig" }) |f|
                _ = sources.addCopyFile(lib.path(b, f), b.fmt("lib/{s}", .{f}));

            _ = playground_assets.addCopyFile(growsInSteps(b, zig_exe.getEmittedBin()), b.fmt("zig-{s}-grow.wasm", .{playground_zig_version}));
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

            const patched = addMaker(b, zigc_lib.path("."), wasm_target, playground_assets);
            _ = sources.addCopyDirectory(patched.path(b, "std"), "lib/std", .{});
            _ = sources.addCopyDirectory(zigc_lib.path("compiler_rt"), "lib/compiler_rt", .{});
            for ([_][]const u8{ "ubsan_rt.zig", "compiler_rt.zig", "c.zig", "fuzzer.zig", "zig.h", "compiler/test_runner.zig", "compiler/configurer.zig" }) |f|
                _ = sources.addCopyFile(zigc_lib.path(f), b.fmt("lib/{s}", .{f}));

            _ = playground_assets.addCopyFile(
                growsInSteps(b, zigc_wasm.path("bin/zig.wasm")),
                b.fmt("zig-{s}-grow.wasm", .{playground_zig_version}),
            );
            _ = playground_assets.addCopyFile(
                lib_compiler_rt.getEmittedBin(),
                b.fmt("libcompiler_rt-{s}.a", .{playground_zig_version}),
            );
        }

        const run_tar = b.addSystemCommand(&.{ "tar", "-czf" });
        run_tar.setName("pack playground sources");
        const sources_tar = run_tar.addOutputFileArg2("sources.tar.gz", .{});
        // ziex's build.zig uses src/cli/shared, so not all of src/cli.
        for ([_][]const u8{ "app", "dev", "init", "transpile" }) |dir| run_tar.addArgs(&.{ "--exclude", b.fmt("{s}/src/cli/{s}", .{ ziex_dir, dir }) });
        run_tar.addArgs(&.{ "--exclude", ziex_dir ++ "/src/lsp", "--exclude", ziex_dir ++ "/src/tui", "--exclude", ziex_dir ++ "/src/main.zig", "-C" });
        run_tar.addDirectoryArg2(sources.getDirectory(), .{});
        run_tar.addArgs(&.{ "lib", "packages" });
        _ = playground_assets.addCopyFile(sources_tar, b.fmt("sources-{s}-{s}.tar.gz", .{ ziex.info.version, id }));

        const install = b.addInstallDirectory(.{
            .source_dir = playground_assets.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = "static/assets/playground",
        });
        install.step.name = "install playground wasm assets";

        // -- Steps: pg - installs playground assets --- //
        pg_step.dependOn(&install.step);
        break :pg install;
    };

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
    app_exe.step.dependOn(&install_pg.step);

    const kit = Kit.init(b, .{
        .prefix = "kit-",
        .languages = tree_sitter_mdzx.languages(b, Kit.Language) ++ &[_]Kit.Language{ tree_sitter_zx.language(b, Kit.Language), .css, .html, .json, .javascript, .typescript, .tsx, .bash, .sql },
        .lsp = true,
    });

    // --- Ziex setup: wires dependencies and adds `zx`/`dev` build steps --- //
    var zx = try ziex.init(b, app_exe, .{
        .app = .{
            // .path = b.path("app"),
            // .base_path = "/test",
            .features = app_features,
            .client = app_client,
            .styles = &.{kit.styles()},
        },
        .cli = .{ .build = .enabled, .optimize = .debug, .log_level = log_level },
    });
    // Pure Zig: the same module serves the server, client and worker.
    zx.addImport("cli_args", ziex_dep.module("cli_args"));
    zx.addImport("initoptions", b.createModule(.{
        .root_source_file = b.path("../src/build/init/Options.zig"),
        .target = target,
        .optimize = optimize,
    }));
    zx.addImport("geist_fonts", addGeistFontsModule(b));
    zx.addImport("branding", addBrandingModule(b));
    const lang = b.createModule(.{ .root_source_file = ziex_dep.path("src/lang.zig") });
    zx.addImport("lang", lang);
    zx.addImport("docs_sql", addDocsSql(b, lang));
    zx.addImport("docs_mdzx", addDocsMdzx(b, lang));
    zx.addImport("docs_index", addDocsIndex(b, ziex_dep.path("src"), id));
    // Asset names the playground worker fetches (see app/pages/playground/worker.zig).
    zx.addImport("playground_assets", b.createModule(.{
        .root_source_file = b.addWriteFiles().add("playground_assets.zig", b.fmt(
            \\pub const zig_version = "{s}";
            \\pub const zx_version = "{s}-{s}";
            \\
        , .{ playground_zig_version, ziex.info.version, id })),
    }));
    // Mirror of what's served under /assets, so asset.zig can @embedFile any of it and
    // hash the bytes at comptime for its `?v=`. Generated files are added below.
    const assets_mirror = b.addWriteFiles();
    _ = assets_mirror.addCopyDirectory(b.path("app/assets"), ".", .{});
    zx.addImport("static_assets", b.createModule(.{
        .root_source_file = assets_mirror.add("static_assets.zig",
            \\pub fn bytes(comptime path: []const u8) []const u8 {
            \\    return @embedFile(path);
            \\}
            \\
        ),
    }));
    const site_opts = b.addOptions();
    site_opts.addOption(bool, "use_dusty", server_backend == .dusty);
    zx.addImport("site_opts", site_opts.createModule());

    // Server only: C libraries and the server runtime.
    const server = zx.platform(.server).?;
    const lunasvg = b.dependency("lunasvg", .{ .optimize = optimize, .target = server.libcTarget() }).module("lunasvg");
    server.linkLibc(lunasvg);
    server.addImport("lunasvg", lunasvg);
    if (!target.result.cpu.arch.isWasm() and server_backend == .dusty) {
        const dusty_dep = b.dependency("server_dusty", .{ .target = target, .optimize = optimize, .zio = true });
        const dusty_mod = dusty_dep.module("server_dusty");
        dusty_mod.addImport("zx", zx.zx_module);
        server.addImport("server_dusty", dusty_mod);
        server.addImport("zio", dusty_dep.module("zio"));
    }

    // --- ZX Components --- //
    if (true) {
        // Single File
        const icons_mod = zx.addComponent(.{ .root_source_file = b.path("component/icon.zx") });
        zx.app.module.addImport("icon", icons_mod);
        // multifile
        zx.addComponentImport("component", .{ .root_source_file = b.path("component/main.zx") });
        // from deps
        const ui_mod = b.dependency("ui", .{}).module("ui");
        ui_mod.addImport("zx", zx.zx_module);
        zx.addImport("ui", ui_mod);
        kit.addImport(zx);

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

    // React twins of the /bench benchmarks (CSR rows at /bench/react, table at /bench/table/reactjs),
    // and the components pages use through `zx.client.jsx`.
    for ([_][2][]const u8{
        .{ "app/pages/bench/react/react.tsx", "static/assets/bench" },
        .{ "app/pages/bench/table/reactjs/index.tsx", "static/assets/bench/table" },
        .{ "app/pages/examples/virtual-list/react/index.tsx", "static/assets/examples/virtual-list" },
        .{ "app/scripts/jsx.ts", "static/assets/jsx" },
    }) |entry| {
        const react_bench = esbuild.addBuild(b, .{
            .name = "bench_react",
            .config = .{
                .entrypoints = &.{b.path(entry[0])},
                .format = .esm,
                .platform = .browser,
                .minify = true,
                .define = &.{
                    .{ .key = "process.env.NODE_ENV", .value = "\"production\"" },
                    // Vue's build flags.
                    .{ .key = "__VUE_OPTIONS_API__", .value = "false" },
                    .{ .key = "__VUE_PROD_DEVTOOLS__", .value = "false" },
                    .{ .key = "__VUE_PROD_HYDRATION_MISMATCH_DETAILS__", .value = "false" },
                },
            },
        });
        npm_install.dependOn(&react_bench.run.step);
        const install_react_bench = b.addInstallDirectory(.{
            .source_dir = react_bench.dir,
            .install_dir = .prefix,
            .install_subdir = entry[1],
        });
        install_react_bench.step.name = "install react bench";
        _ = assets_mirror.addCopyDirectory(react_bench.dir, entry[1]["static/assets/".len..], .{});
        b.default_step.dependOn(&install_react_bench.step);
    }

    if (true) {
        const branding_dep = b.dependency("branding", .{});
        const branding_exts: []const []const u8 = &.{ "webp", "svg", "png", "gif" };
        const install_branding = b.addInstallDirectory(.{
            .source_dir = branding_dep.path("."),
            .install_dir = .prefix,
            .install_subdir = "static/assets/branding",
            .include_extensions = branding_exts,
        });
        _ = assets_mirror.addCopyDirectory(branding_dep.path("."), "branding", .{ .include_extensions = branding_exts });
        install_branding.step.name = "install branding";
        b.default_step.dependOn(&install_branding.step);
    }

    // `zig build workerd -- serve` or `-- dev`
    const workerd_runner = workerd.addRunner(b, .{
        .config = b.path("wrangler.jsonc"),
        .esbuild = esbuild.esbuildPath(b),
    });
    _ = zx.addRunner(.{
        .name = "workerd",
        .description = "Run the site on workerd with `-- serve` or `-- dev`",
        .path = workerd_runner.getEmittedBin(),
        .target = "wasm32-freestanding",
    });

    const e2e_step = b.step("e2e", "Run the site's end-to-end tests");
    const e2e_cmd = b.addSystemCommand(&.{ "npx", "playwright", "test", "--config", "e2e/playwright.config.ts" });
    e2e_cmd.setCwd(b.path("../test"));
    e2e_cmd.setEnvironmentVariable("E2E_SUITE", "site");
    e2e_step.dependOn(&e2e_cmd.step);
    e2e_cmd.addPassthruArgs();
}

// Zig's own `zig build`, as a WASI program for the playground: its Maker with a few lines
// patched to reach the playground for processes and downloads. Returns the patched lib.
fn addMaker(b: *std.Build, lib: std.Build.LazyPath, target: std.Build.ResolvedTarget, out: *std.Build.Step.WriteFile) std.Build.LazyPath {
    const dir = b.path("app/playground/maker");
    const patch = b.addRunArtifact(b.addExecutable(.{
        .name = "patch",
        .root_module = b.createModule(.{ .root_source_file = b.path("../src/build/patch.zig"), .target = b.graph.host }),
    }));
    patch.setName("patch zig's maker");
    patch.addDirectoryArg2(lib, .{});
    patch.addFileArg(dir.path(b, "maker.patch"));
    const patched = patch.addOutputDirectoryArg2("lib", .{});
    // Zig's lib without its libc sources and headers.
    for ([_][]const u8{ "std", "compiler", "compiler_rt", "c.zig", "compiler_rt.zig", "fuzzer.zig", "ubsan_rt.zig" }) |name|
        patch.addArg(b.fmt("--copy={s}", .{name}));
    patch.addPrefixedFileArg("--add=compiler/Maker/Host.zig=", dir.path(b, "Host.zig"));
    const exe = b.addExecutable(.{
        .name = "maker",
        .root_module = b.createModule(.{
            .root_source_file = patched.path(b, "compiler/Maker.zig"),
            .target = target,
            .optimize = .small,
        }),
        .zig_lib_dir = patched,
    });
    _ = out.addCopyFile(growsInSteps(b, exe.getEmittedBin()), b.fmt("maker-{s}-{s}.wasm", .{ ziex.info.version, assetId(b, .small) }));
    return patched;
}

// Safari may copy a program's whole memory each time it grows, which made builds take a minute.
fn growsInSteps(b: *std.Build, wasm: std.Build.LazyPath) std.Build.LazyPath {
    const run = b.addRunArtifact(b.addExecutable(.{
        .name = "grow",
        .root_module = b.createModule(.{ .root_source_file = b.path("app/playground/maker/grow.zig"), .target = b.graph.host }),
    }));
    run.addFileArg(wasm);
    return run.addOutputFileArg2("grown.wasm", .{});
}

// Cache-busting id: hash of the sources packed into / compiled for the playground and client assets
fn assetId(b: *std.Build, _: std.lang.Optimize) []const u8 {
    const io = b.graph.io;
    const dirs = [_][]const u8{ "../src", "../pkg/ziex/src", "../pkg/wasm-libc", "app/playground/maker", "app/pages/playground/build" };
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
    var parent = b.root.openDir(io, "..", .{}) catch |err| std.debug.panic("unable to open ..: {t}", .{err});
    defer parent.close(io);
    for ([_][]const u8{ "build.zig", "build.zig.zon" }) |name| {
        hasher.update(parent.readFileAlloc(io, name, b.allocator, .unlimited) catch |err|
            std.debug.panic("unable to read ../{s}: {t}", .{ name, err }));
        b.dependOnFileContents(b.path(b.pathJoin(&.{ "..", name })));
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

// What /learn and /reference mention, for reference/symbols.zig to check and link.
// `id` changes with the contents of `src`.
fn addDocsIndex(b: *std.Build, src: std.Build.LazyPath, id: []const u8) *std.Build.Module {
    const run = b.addRunArtifact(b.addExecutable(.{
        .name = "docs_index",
        .root_module = b.createModule(.{ .root_source_file = b.path("build/docs_index.zig"), .target = b.graph.host }),
    }));
    run.setName("index docs");
    const out = run.addOutputFileArg2("docs_index.zig", .{});
    run.addDirectoryArg2(src, .{});
    for ([_][]const u8{ "learn/page.mdzx", "reference/page.mdzx", "reference/api_docs.zig" }) |path|
        run.addPrefixedFileArg("--prose=", b.path(b.fmt("app/pages/{s}", .{path})));
    for ([_][]const u8{
        "reference/api_examples.zx",
        "reference/build_examples.zig",
        "reference/file_conventions.zx",
        "examples/feature_examples.zx",
        "examples/worker/page.zx",
    }) |path| run.addPrefixedFileArg("--code=", b.path(b.fmt("app/pages/{s}", .{path})));
    run.addArg(b.fmt("--id={s}", .{id}));
    return b.createModule(.{ .root_source_file = out });
}

// The SQL in the docs' snippets, tokenized ahead for reference/highlight.zig.
fn addDocsSql(b: *std.Build, lang: *std.Build.Module) *std.Build.Module {
    const host = b.graph.host;
    const run = b.addRunArtifact(b.addExecutable(.{
        .name = "docs_sql",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/docs_sql.zig"),
            .target = host,
            .imports = &.{
                .{ .name = "lang", .module = lang },
                .{ .name = "sql_strings", .module = b.createModule(.{
                    .root_source_file = b.path("app/pages/reference/sql_strings.zig"),
                    .imports = &.{.{ .name = "lang", .module = lang }},
                }) },
                .{ .name = "sql", .module = b.createModule(.{
                    .root_source_file = b.path("app/pages/examples/DbStudio/sql.zig"),
                    .imports = &.{
                        .{ .name = "sql_token", .module = b.createModule(.{ .root_source_file = b.dependencyFromBuildZig(Kit, .{}).path("src/studio/token.zig") }) },
                        .{ .name = "tree_sitter", .module = b.dependency("tree_sitter", .{ .target = host }).module("tree_sitter") },
                        .{ .name = "tree_sitter_sql", .module = addTreeSitterSqlModule(b, host, .debug) },
                    },
                }) },
            },
        }),
    }));
    run.setName("tokenize docs sql");
    const out = run.addOutputFileArg2("docs_sql.zig", .{});
    for ([_][]const u8{
        "reference/api_examples.zx",
        "examples/feature_examples.zx",
        "examples/crud/page.zx",
        "examples/telemetry/page.zx",
        "examples/worker/worker.zig",
    }) |path| run.addFileArg(b.path(b.fmt("app/pages/{s}", .{path})));
    return b.createModule(.{ .root_source_file = out, .imports = &.{.{ .name = "lang", .module = lang }} });
}

// The `.mdzx` files the docs show, tokenized ahead for reference/highlight.zig.
fn addDocsMdzx(b: *std.Build, lang: *std.Build.Module) *std.Build.Module {
    const host = b.graph.host;
    const run = b.addRunArtifact(b.addExecutable(.{
        .name = "docs_mdzx",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/docs_mdzx.zig"),
            .target = host,
            .imports = &.{
                .{ .name = "lang", .module = lang },
                .{ .name = "tree_sitter", .module = b.dependency("tree_sitter", .{ .target = host }).module("tree_sitter") },
                .{ .name = "tree_sitter_mdzx", .module = b.dependency("tree_sitter_mdzx", .{ .target = host, .@"build-shared" = false }).module("tree_sitter_mdzx") },
            },
        }),
    }));
    run.setName("tokenize docs mdzx");
    const out = run.addOutputFileArg2("docs_mdzx.zig", .{});
    for ([_][]const u8{ "about.mdzx", "greeting.mdzx" }) |name| run.addFileArg(b.path(b.fmt("app/pages/reference/snippets/{s}", .{name})));
    return b.createModule(.{ .root_source_file = out, .imports = &.{.{ .name = "lang", .module = lang }} });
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
const workerd = @import("workerd");

comptime {
    _ = @import("app/pages/reference/build_examples.zig");
}
