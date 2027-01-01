const std = @import("std");
const ziex = @import("ziex");
const esbuild = @import("esbuild");
const workerd = @import("workerd");

const Transport = enum { std, httpz, workerd };

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info and symbols");
    const transport = b.option(Transport, "transport", "Server transport: std (default), httpz") orelse .workerd;

    const app_exe = b.addExecutable(.{
        .name = "ziex_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{},
        }),
        .use_llvm = if (transport == .workerd and target.result.cpu.arch == .wasm32) false else true,
    });

    var zx = try ziex.init(b, app_exe, .{
        .cli = .{ .optimize = .debug },
        .app = .{},
    });

    const bench_opts = b.addOptions();
    bench_opts.addOption(bool, "use_httpz", transport == .httpz);
    zx.addImport("bench_opts", bench_opts.createModule());

    if (transport == .httpz) {
        const httpz = b.dependency("ziex", .{}).package.install_tls.step.owner.dependency("server_httpz", .{ .target = target, .optimize = optimize }).module("server_httpz");
        httpz.addImport("zx", zx.zx_module);
        zx.platform(.server).?.addImport("server_httpz", httpz);
    }

    if (transport == .workerd) {
        // `zig build workerd -- serve` or `-- dev`
        const workerd_runner = workerd.addRunner(b, .{
            .config = b.path("wrangler.json"),
            .esbuild = esbuild.esbuildPath(b),
        });
        _ = zx.addRunner(.{
            .name = "workerd",
            .description = "Run the app on workerd with `-- serve` or `-- dev`",
            .path = workerd_runner.getEmittedBin(),
            .target = "wasm32-freestanding",
        });
    }
}
