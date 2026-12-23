const std = @import("std");
const ziex = @import("ziex");

const Transport = enum { std, httpz };

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info and symbols");
    const transport = b.option(Transport, "transport", "Server transport: std (default), httpz") orelse .std;

    const app_exe = b.addExecutable(.{
        .name = "ziex_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{},
        }),
    });

    var zx = try ziex.init(b, app_exe, .{
        .cli = .{ .optimize = .debug },
        .app = .{
            .features = .{
                // .sqlite = .enabled,
            },
            .client = .{
                .bindings = .{
                    .build = .enabled,
                },
            },
        },
    });

    const bench_opts = b.addOptions();
    bench_opts.addOption(bool, "use_httpz", transport == .httpz);
    zx.addImport("bench_opts", bench_opts.createModule());
    if (transport == .httpz) {
        const httpz = b.dependency("ziex", .{}).builder.dependency("server_httpz", .{ .target = target, .optimize = optimize }).module("server_httpz");
        httpz.addImport("zx", zx.zx_module);
        zx.platform(.server).?.addImport("server_httpz", httpz);
    }
}
