const std = @import("std");
const esbuild = @import("esbuild");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // Bundles the CLI and its npm dependencies (`npm install` first) into one file.
    const cli = esbuild.addBuild(b, .{
        .name = "create-ziex",
        .config = .{
            .entrypoints = &.{b.path("src/index.js")},
            .bundle = true,
            .platform = .node,
            .format = .esm,
            .minify = optimize != .debug,
        },
    });
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = cli.dir,
        .install_dir = .prefix,
        .install_subdir = "",
    }).step);
}
