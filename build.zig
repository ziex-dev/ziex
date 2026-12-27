const std = @import("std");
pub const wasm_libc = @import("wasm_libc");
const initlib = @import("src/build/init.zig");
const build_zon = @import("build.zig.zon");
const util = @import("src/build/util.zig");

/// Options for initializing
pub const InitOptions = initlib.Options;

/// Transpiled ZX module
pub const TranslatedZx = @import("src/build/TranslatedZx.zig");

/// Initialize a Ziex project (sets up Ziex, dependencies, executables, wasm executable and `serve` step)
pub const init = initlib.init;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const enable_lsp = b.option(bool, "lsp", "Enable zx lsp (backed by ZLS)") orelse true;
    const enable_sqlite = b.option(bool, "feature-sqlite", "Enabled sqlite support") orelse false;
    const enable_postgres = b.option(bool, "feature-postgres", "Enabled postgres support") orelse false;
    const enable_mysql = b.option(bool, "feature-mysql", "Enabled mysql support") orelse false;
    const log_level = b.option(std.log.Level, "cli-log-level", "Log level for the CLI") orelse .info;
    const is_client = b.option(bool, "is-client", "Building for the browser (client)") orelse false;
    const version = util.getVersion(b);

    // Options
    const options = b.addOptions();
    options.addOption([]const u8, "version", b.fmt("{f}", .{version}));
    options.addOption([]const u8, "description", build_zon.description);
    options.addOption([]const u8, "repository", build_zon.repository);
    options.addOption([]const u8, "homepage", build_zon.homepage);
    options.addOption([]const u8, "minimum_zig_version", build_zon.minimum_zig_version);

    // --- Features Module --- //
    const lang_mod = b.addModule("lang", .{ .root_source_file = b.path("src/lang.zig"), .target = target, .optimize = optimize });

    // --- Main `zx` Module --- //
    const mod = b.addModule("zx", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });

    @import("src/build/app_opts.zig").addDefault(b, mod, if (is_client) .client else .server);

    // Imports (zx)
    {
        if (enable_sqlite) {
            const db_sqlite_dep = b.dependency("db_sqlite", .{ .target = target, .optimize = optimize });
            mod.addImport("db_sqlite", db_sqlite_dep.module("sqlite"));
        }
        if (!is_client) {
            if (enable_postgres) {
                const db_postgres_dp = b.dependency("db_postgres", .{ .target = target, .optimize = optimize });
                mod.addImport("db_postgres", db_postgres_dp.module("postgres"));
            }

            if (enable_mysql) {
                const db_mysql_dp = b.dependency("db_mysql", .{ .target = target, .optimize = optimize });
                mod.addImport("db_mysql", db_mysql_dp.module("mysql"));
            }
        }

        mod.addOptions("zx_info", options);
        mod.addOptions("zx_db", dbOptions(b, enable_sqlite, enable_postgres and !is_client, enable_mysql and !is_client));
    }

    // --- Ziex CLI (Transpiler, Exporter, Dev Server) --- //
    _ = b.addModule("cli_args", .{
        .root_source_file = b.path("src/cli/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe_build_options = b.addOptions();
    exe_build_options.addOption(bool, "enable_lsp", enable_lsp);
    exe_build_options.addOption(bool, "enable_zls", enable_lsp);
    exe_build_options.addOption(u2, "log_level", @backingInt(log_level));

    const cli_mod = b.addModule("cli", .{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.addImport("lang", lang_mod);
    cli_mod.addImport("zx_info", options.createModule());
    cli_mod.addOptions("build_options", exe_build_options);
    cli_mod.addAnonymousImport("app_template", .{ .root_source_file = templateRoot(b) });

    if (enable_lsp) {
        cli_mod.addImport("lsp", b.dependency("lsp_kit", .{ .target = target, .optimize = optimize }).module("lsp"));
        cli_mod.addImport("zls", b.dependency("zls", .{ .target = target, .optimize = optimize }).module("zls"));
    }

    @import("src/build/app_opts.zig").addDefault(b, cli_mod, .server);
    const exe = b.addExecutable(.{ .name = "zx", .root_module = cli_mod });
    if (enable_lsp and target.result.cpu.arch.isWasm()) exe.rdynamic = true;
    b.installArtifact(exe);

    // --- Steps: Run --- //
    if (b.isRoot()) {
        const run_step = b.step("run", "Run the app");
        const run_cmd = b.addRunArtifact(exe);
        run_step.dependOn(&run_cmd.step);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();
    }

    // --- Steps: Test --- //
    if (b.isRoot()) {
        const mode_test = b.createModule(.{ .root_source_file = b.path("src/root.zig") });
        mode_test.addImport("db_sqlite", b.dependency("db_sqlite", .{}).module("sqlite"));
        mode_test.addImport("db_postgres", b.dependency("db_postgres", .{}).module("postgres"));
        mode_test.addImport("db_mysql", b.dependency("db_mysql", .{}).module("mysql"));
        mode_test.addOptions("zx_info", options);
        mode_test.addOptions("zx_db", dbOptions(b, true, true, true));
        mode_test.addImport("lang", lang_mod);

        const test_app_mod = @import("src/Build.zig").Testing.configure(b, mode_test, .{
            .target = target,
            .optimize = optimize,
            .app = b.path("test/server/app.zig"),
            .manifest = b.path("test/server/manifest.zon"),
            .cache = true,
            .telemetry_http = true,
        });

        const server_httpz = b.dependency("server_httpz", .{ .target = target, .optimize = optimize }).module("server_httpz");
        server_httpz.addImport("zx", mode_test);
        const server_dusty = b.dependency("server_dusty", .{ .target = target, .optimize = optimize }).module("server_dusty");
        server_dusty.addImport("zx", mode_test);

        const testing_mod = b.createModule(.{
            .root_source_file = b.path("test/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zx", .module = mode_test },
                .{ .name = "app", .module = test_app_mod },
                .{ .name = "lang", .module = lang_mod },
                .{ .name = "server_httpz", .module = server_httpz },
                .{ .name = "server_dusty", .module = server_dusty },
                .{ .name = "builder", .module = b.createModule(.{
                    .root_source_file = b.path("src/cli/dev/Builder.zig"),
                }) },
                .{ .name = "dap_apps", .module = b.createModule(.{
                    .root_source_file = b.path("src/cli/dap/apps.zig"),
                }) },
            },
        });

        // pkg/ui's SQL studio, without the package: it depends on this one.
        testing_mod.addImport("studio_db", b.createModule(.{
            .root_source_file = b.path("pkg/ui/component/studio/Db.zig"),
            .imports = &.{
                .{ .name = "zx", .module = mode_test },
                .{ .name = "sql_token", .module = b.createModule(.{ .root_source_file = b.path("pkg/ui/component/studio/token.zig") }) },
            },
        }));

        const cli_path = b.addOptions();
        cli_path.addOptionPath("zx", exe.getEmittedBin());
        testing_mod.addOptions("cli_path", cli_path);

        const html_hover_mod = b.createModule(.{
            .root_source_file = b.path("src/lsp/root.zig"),
            .imports = &.{
                .{ .name = "lang", .module = lang_mod },
            },
        });

        if (enable_lsp)
            html_hover_mod.addImport("lsp", b.dependency("lsp_kit", .{ .target = target, .optimize = optimize }).module("lsp"));

        testing_mod.addImport("html_hover", html_hover_mod);

        // One run over every test binary and node package; test/all.zig prints a single summary.
        const test_all = b.addExecutable(.{
            .name = "test-all",
            .root_module = b.createModule(.{ .root_source_file = b.path("test/all.zig"), .target = b.graph.host }),
        });
        const tests_run = b.addRunArtifact(test_all);
        tests_run.step.dependOn(b.getInstallStep());
        // The JS packages' `npm test`, on node (skipped when it isn't on PATH), with this zig.
        tests_run.addArg(b.fmt("--zig={s}", .{b.graph.zig_exe}));
        tests_run.addPrefixedFileArg("--node-reporter=", b.path("test/node.mjs"));
        for ([_][]const u8{ "pkg/ziex", "pkg/create-ziex", "test" }) |dir| tests_run.addPrefixedDirectoryArg("--node=", b.path(dir));
        const test_step = b.step("test", "Run tests");
        test_step.dependOn(&tests_run.step);

        // Compiles everything `test` runs, without running it (CI times build vs run).
        const test_build_step = b.step("test-build", "Build tests without running them");
        test_build_step.dependOn(b.getInstallStep());
        test_build_step.dependOn(&test_all.step);

        addTestRun(b, tests_run, test_build_step, "zx", testing_mod);
        addTestRun(b, tests_run, test_build_step, "navigation", b.createModule(.{
            .root_source_file = b.path("src/runtime/core/App/Router/navigation/selector.zig"),
            .target = target,
            .optimize = optimize,
        }));

        // test/client's islands as a browser wasm, without an app or server build. Installed
        // to zig-out/test/client.wasm before the node tests run; `zig build client-fixture`
        // builds it alone.
        {
            const client_target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
            });
            // What ships, so the perf tests' numbers mean something.
            const client_optimize: std.lang.Optimize = .small;
            const client_zx = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = client_target, .optimize = client_optimize });
            client_zx.addOptions("zx_info", options);
            client_zx.addOptions("zx_db", dbOptions(b, false, false, false));
            const client_app = @import("src/Build.zig").Testing.configure(b, client_zx, .{
                .target = client_target,
                .optimize = client_optimize,
                .role = .client,
                .app = b.path("test/client/fixture/app.zig"),
                .manifest = b.path("test/server/manifest.zon"),
            });
            for ([_][]const u8{ "counter", "rows", "toggle", "jsx" }) |name| {
                const island = TranslatedZx.create(b, exe, .{
                    .root_source_file = b.path(b.fmt("test/client/fixture/{s}.zx", .{name})),
                    .target = client_target,
                    .optimize = client_optimize,
                }).createModule();
                island.addImport("zx", client_zx);
                client_app.addImport(name, island);
            }
            const client_root = b.createModule(.{
                .root_source_file = b.path("test/client/fixture/root.zig"),
                .target = client_target,
                .optimize = client_optimize,
                .imports = &.{.{ .name = "zx", .module = client_zx }},
            });
            const client_wasm = b.addExecutable(.{ .name = "client", .root_module = client_root });
            client_wasm.entry = .disabled;
            client_wasm.export_memory = true;
            client_wasm.rdynamic = true;
            const install_client = b.addInstallArtifact(client_wasm, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
            tests_run.step.dependOn(&install_client.step);
            test_build_step.dependOn(&install_client.step);
            b.step("client-fixture", "Build test/client's wasm").dependOn(&install_client.step);

            // Compile check of every `zx.client.web` binding; they need a browser to run.
            const web_smoke = b.addExecutable(.{ .name = "web_smoke", .root_module = b.createModule(.{
                .root_source_file = b.path("test/client/web_smoke.zig"),
                .target = client_target,
                .optimize = client_optimize,
                .imports = &.{.{ .name = "zx", .module = client_zx }},
            }) });
            web_smoke.entry = .disabled;
            test_step.dependOn(&web_smoke.step);
            test_build_step.dependOn(&web_smoke.step);
            b.step("web-smoke", "Compile every browser binding").dependOn(&web_smoke.step);
        }

        const edge_step = b.step("edge-fixture", "Build test/edge's wasm");
        {
            const edge_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
            const edge_optimize: std.lang.Optimize = .small;
            const edge_zx = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = edge_target, .optimize = edge_optimize });
            edge_zx.addOptions("zx_info", options);
            edge_zx.addOptions("zx_db", dbOptions(b, false, false, false));
            const edge_app = @import("src/Build.zig").Testing.configure(b, edge_zx, .{
                .target = edge_target,
                .optimize = edge_optimize,
                .app = b.path("test/edge/fixture/app.zig"),
                .manifest = b.path("test/server/manifest.zon"),
                .db = true,
            });
            const edge_wasm = b.addExecutable(.{ .name = "edge", .root_module = b.createModule(.{
                .root_source_file = b.path("test/edge/fixture/root.zig"),
                .target = edge_target,
                .optimize = edge_optimize,
                .imports = &.{ .{ .name = "zx", .module = edge_zx }, .{ .name = "app", .module = edge_app } },
            }) });
            @import("src/build/init.zig").exportBindings(b, edge_wasm);
            _ = @import("src/build/init.zig").bindingsRoot(b, edge_wasm);
            const install_edge = b.addInstallArtifact(edge_wasm, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
            tests_run.step.dependOn(&install_edge.step);
            test_build_step.dependOn(&install_edge.step);
            edge_step.dependOn(&install_edge.step);
        }

        // C and C++ on pkg/wasm-libc, for test/libc.
        {
            const libc_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
            const libc = b.dependency("wasm_libc", .{ .target = libc_target, .optimize = .small });
            const libc_wasm = b.addExecutable(.{ .name = "libc", .root_module = b.createModule(.{ .target = libc_target, .optimize = .small }) });
            for ([_][]const u8{ "libc.c", "libcxx.cpp" }) |file| {
                const cpp = std.mem.endsWith(u8, file, ".cpp");
                const lib = b.addLibrary(.{ .name = file, .linkage = .static, .root_module = b.createModule(.{
                    .target = libc_target,
                    .optimize = .small,
                    .link_libc = true,
                    .link_libcpp = cpp,
                }) });
                lib.root_module.addCSourceFile(.{ .file = b.path(b.fmt("test/libc/{s}", .{file})), .flags = if (cpp) &.{ "-std=c++17", "-fno-exceptions" } else &.{"-std=gnu11"} });
                wasm_libc.useHeaders(b, libc.path("include"), lib, libc_target);
                libc_wasm.root_module.addObjectFile(lib.getEmittedBin());
            }
            for ([_][]const u8{ "c++", "c" }) |name| libc_wasm.root_module.addObjectFile(libc.artifact(name).getEmittedBin());
            libc_wasm.entry = .disabled;
            libc_wasm.root_module.export_symbol_names = &.{ "c_test", "c_streams", "cpp_test" };
            const install_libc = b.addInstallArtifact(libc_wasm, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
            tests_run.step.dependOn(&install_libc.step);
            test_build_step.dependOn(&install_libc.step);
            b.step("libc-fixture", "Build test/libc's wasm").dependOn(&install_libc.step);
        }

        const bare_zx = b.createModule(.{ .root_source_file = b.path("src/root.zig") });
        @import("src/build/app_opts.zig").addDefault(b, bare_zx, .server);
        const bare = b.addExecutable(.{
            .name = "bare",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/bare.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zx", .module = bare_zx }},
            }),
        });
        test_step.dependOn(&bare.step);
        test_build_step.dependOn(&bare.step);
        // The DB packages' own tests; no database server needed
        addTestRun(b, tests_run, test_build_step, "tls", b.dependency("tls", .{ .target = target, .optimize = optimize }).module("tls"));
        addTestRun(b, tests_run, test_build_step, "db-sqlite", b.dependency("db_sqlite", .{ .target = target, .optimize = optimize }).module("sqlite"));
        addTestRun(b, tests_run, test_build_step, "db-postgres", b.dependency("db_postgres", .{ .target = target, .optimize = optimize }).module("postgres"));
        addTestRun(b, tests_run, test_build_step, "db-mysql", b.dependency("db_mysql", .{ .target = target, .optimize = optimize }).module("mysql"));

        // What needs nothing downloaded; `zig build test` in pkg/ui also covers the editor's grammars.
        const editor_core = b.createModule(.{ .root_source_file = b.path("pkg/ui/editor/core/root.zig"), .target = target, .optimize = optimize });
        addTestRun(b, tests_run, test_build_step, "editor", editor_core);
        addTestRun(b, tests_run, test_build_step, "editor-view", b.createModule(.{
            .root_source_file = b.path("pkg/ui/editor/view/pure.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "core", .module = editor_core }},
        }));
        if (enable_lsp) addTestRun(b, tests_run, test_build_step, "lsp-client", b.createModule(.{
            .root_source_file = b.path("pkg/ui/lsp-client/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "lsp", .module = b.dependency("lsp_kit", .{ .target = target, .optimize = optimize }).module("lsp") }},
        }));

        // Zig's own runner, so `zig build test --fuzz` can fuzz these coverage-guided.
        const fuzz_zx = b.createModule(.{ .root_source_file = b.path("src/root.zig") });
        fuzz_zx.addOptions("zx_info", options);
        fuzz_zx.addOptions("zx_db", dbOptions(b, false, false, false));
        _ = @import("src/Build.zig").Testing.configure(b, fuzz_zx, .{
            .target = target,
            .optimize = optimize,
            .app = b.path("test/fuzz/app.zig"),
            .manifest = b.path("test/server/manifest.zon"),
        });
        const fuzz_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("test/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zx", .module = fuzz_zx },
                .{ .name = "lang", .module = lang_mod },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
        test_build_step.dependOn(&fuzz_tests.step);
    }

    // --- Steps: e2e (Runs Playwright on test/e2e/app) --- //
    if (b.isRoot()) {
        const e2e_step = b.step("e2e", "Run the end-to-end tests");
        const e2e_cmd = b.addSystemCommand(&.{ "npx", "playwright", "test", "--config", "e2e/playwright.config.ts" });
        e2e_cmd.setCwd(b.path("test"));
        e2e_step.dependOn(&e2e_cmd.step);
        e2e_cmd.addPassthruArgs();
    }

    // --- Steps: Dev (Runs dev step for site/) --- //
    if (b.isRoot()) {
        const dev_step = b.step("dev", "Run the site in development mode");
        const dev_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "dev" });
        dev_cmd.setCwd(b.path("site"));
        dev_step.dependOn(&dev_cmd.step);
        dev_cmd.addPassthruArgs();
    }

    // --- Steps: Site (Runs build step for site/) --- //
    if (b.isRoot()) {
        const site_step = b.step("site", "Build the site");
        const site_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        site_cmd.setCwd(b.path("site"));
        site_step.dependOn(&site_cmd.step);
        site_cmd.addPassthruArgs();
    }

    // --- Steps: Gen (Runs steps of tools/codegen) --- //
    if (b.isRoot()) {
        const gen_step = b.step("gen", "Run generators/dev tasks: zig build gen -- <css|events|web|html|tags|mcp|all|transpile-only|syncbench>...");
        const gen_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        gen_cmd.setCwd(b.path("tools/codegen"));
        gen_cmd.addPassthruArgs();
        gen_step.dependOn(&gen_cmd.step);
    }
}

/// Transpile a single `.zx` / `.mdzx` file into a `TranslatedZx`, mirroring
/// `std.Build.addTranslateC` (one root source → one cached translate step →
/// `createModule()` / `addModule()`).
///
///     const tzx = ziex.addTranslateZx(b, .{ .root_source_file = b.path("icons.zx") });
///     const icons = tzx.createModule();
///     icons.addImport("zx", zx.module);   // `zx` from `ziex.init`
///
/// Prefer this over directory transpile when you want per-file rebuilds under
/// `zig build --watch`. The host transpiler CLI is resolved for the host
/// target so it can execute during the build; it never enters the runtime
/// module graph.
pub fn addTranslateZx(b: *std.Build, opts: TranslatedZx.Options) *TranslatedZx {
    const zx_host_dep = b.dependencyFromBuildZig(@This(), .{ .lsp = false });
    return TranslatedZx.create(b, zx_host_dep.artifact("zx"), opts);
}

pub const info = .{
    .version = build_zon.version,
    .description = build_zon.description,
    .repository = build_zon.repository,
    .homepage = build_zon.homepage,
    .minimum_zig_version = build_zon.minimum_zig_version,
};

// A test binary for `m` (Zig runs only a build's root-module tests) on test/runner.zig, run by
// test/all.zig; `name` prefixes its tests in the output.
fn addTestRun(b: *std.Build, run: *std.Build.Step.Run, build_step: *std.Build.Step, name: []const u8, m: *std.Build.Module) void {
    const t = b.addTest(.{
        .name = name,
        .root_module = m,
        .test_runner = .{ .path = b.path("test/runner.zig"), .mode = .simple },
    });
    run.addArtifactArg(t);
    build_step.dependOn(&t.step);
}

// Backends linked into `zx`; `zx.Db.open` only dispatches to these.
fn dbOptions(b: *std.Build, sqlite: bool, postgres: bool, mysql: bool) *std.Build.Step.Options {
    const opts = b.addOptions();
    opts.addOption(bool, "sqlite", sqlite);
    opts.addOption(bool, "postgres", postgres);
    opts.addOption(bool, "mysql", mysql);
    return opts;
}

// `templates/Template.zig` and its files, copied out of the source tree to embed from.
fn templateRoot(b: *std.Build) std.Build.LazyPath {
    const Template = @import("templates/Template.zig");
    const wf = b.addWriteFiles();
    for (Template.sources) |src| {
        const rel = b.fmt("{s}{s}", .{ src.dir, src.path });
        _ = wf.addCopyFile(b.path(b.fmt("templates/{s}", .{rel})), rel);
    }
    return wf.addCopyFile(b.path("templates/Template.zig"), "Template.zig");
}
