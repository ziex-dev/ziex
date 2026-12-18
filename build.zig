const std = @import("std");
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
    const enable_httpz = b.option(bool, "enable-httpz", "Enable httpz backend for server") orelse false;
    const version = util.getVersion(b);

    // Options
    const options = b.addOptions();
    options.addOption([]const u8, "version", b.fmt("{f}", .{version}));
    options.addOption([]const u8, "description", build_zon.description);
    options.addOption([]const u8, "repository", build_zon.repository);
    options.addOption([]const u8, "homepage", build_zon.homepage);
    options.addOption([]const u8, "minimum_zig_version", build_zon.minimum_zig_version);

    // Dependencies
    const tree_sitter_dep = b.lazyDependency("tree_sitter", .{ .target = target, .optimize = optimize });
    const tree_sitter_zx_dep = b.dependency("tree_sitter_zx", .{ .target = target, .optimize = optimize, .@"build-shared" = false });
    const tree_sitter_mdzx_dep = b.dependency("tree_sitter_mdzx", .{ .target = target, .optimize = optimize, .@"build-shared" = false });

    // --- Features Module --- //
    const lang_mod = b.addModule("lang", .{ .root_source_file = b.path("src/lang.zig"), .target = target, .optimize = optimize });
    if (tree_sitter_dep) |dep| lang_mod.addImport("tree_sitter", dep.module("tree_sitter"));
    lang_mod.addImport("tree_sitter_zx", tree_sitter_zx_dep.module("tree_sitter_zx"));
    lang_mod.addImport("tree_sitter_mdzx", tree_sitter_mdzx_dep.module("tree_sitter_mdzx"));

    // --- Main `zx` Module --- //
    const mod = b.addModule("zx", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });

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

            if (enable_httpz) {
                const httpz_dep = b.dependency("httpz", .{ .target = target, .optimize = optimize });
                mod.addImport("httpz", httpz_dep.module("httpz"));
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
    if (tree_sitter_dep) |dep| cli_mod.addImport("tree_sitter", dep.module("tree_sitter"));
    cli_mod.addImport("tree_sitter_zx", tree_sitter_zx_dep.module("tree_sitter_zx"));
    cli_mod.addOptions("build_options", exe_build_options);
    cli_mod.addAnonymousImport("app_template", .{ .root_source_file = templateRoot(b) });

    if (enable_lsp) {
        cli_mod.addImport("lsp", b.dependency("lsp_kit", .{ .target = target, .optimize = optimize }).module("lsp"));
        cli_mod.addImport("zls", b.dependency("zls", .{ .target = target, .optimize = optimize }).module("zls"));
    }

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
        });

        const testing_mod = b.createModule(.{
            .root_source_file = b.path("test/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zx", .module = mode_test },
                .{ .name = "app", .module = test_app_mod },
                .{ .name = "lang", .module = lang_mod },
                .{ .name = "tree_sitter_mdzx", .module = tree_sitter_mdzx_dep.module("tree_sitter_mdzx") },
                .{ .name = "builder", .module = b.createModule(.{
                    .root_source_file = b.path("src/cli/dev/Builder.zig"),
                }) },
            },
        });
        if (tree_sitter_dep) |dep| testing_mod.addImport("tree_sitter", dep.module("tree_sitter"));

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
                .app = b.path("test/client/fixture/app.zig"),
                .manifest = b.path("test/server/manifest.zon"),
                .enable_httpz = false,
            });
            for ([_][]const u8{ "counter", "rows", "toggle" }) |name| {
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
        }

        const bare = b.addExecutable(.{
            .name = "bare",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/bare.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zx", .module = b.createModule(.{ .root_source_file = b.path("src/root.zig") }) }},
            }),
        });
        test_step.dependOn(&bare.step);
        test_build_step.dependOn(&bare.step);
        // The DB packages' own tests; no database server needed
        addTestRun(b, tests_run, test_build_step, "db-sqlite", b.dependency("db_sqlite", .{ .target = target, .optimize = optimize }).module("sqlite"));
        addTestRun(b, tests_run, test_build_step, "db-postgres", b.dependency("db_postgres", .{ .target = target, .optimize = optimize }).module("postgres"));
        addTestRun(b, tests_run, test_build_step, "db-mysql", b.dependency("db_mysql", .{ .target = target, .optimize = optimize }).module("mysql"));

        // Zig's own runner, so `zig build test --fuzz` can fuzz these coverage-guided.
        const fuzz_zx = b.createModule(.{ .root_source_file = b.path("src/root.zig") });
        fuzz_zx.addOptions("zx_info", options);
        fuzz_zx.addOptions("zx_db", dbOptions(b, false, false, false));
        _ = @import("src/Build.zig").Testing.configure(b, fuzz_zx, .{
            .target = target,
            .optimize = optimize,
            .app = b.path("test/fuzz/app.zig"),
            .manifest = b.path("test/server/manifest.zon"),
            .enable_httpz = false,
        });
        const fuzz_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("test/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zx", .module = fuzz_zx }},
        }) });
        test_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
        test_build_step.dependOn(&fuzz_tests.step);
    }

    // --- Steps: e2e (Runs e2e step for site/) --- //
    if (b.isRoot()) {
        const e2e_step = b.step("e2e", "Run the site in development mode");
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
    const zx_host_dep = b.dependencyFromBuildZig(@This(), .{});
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
