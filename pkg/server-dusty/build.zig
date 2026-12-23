const std = @import("std");

/// The app adds its own `zx` to the module; see the README.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const use_zio = b.option(bool, "zio", "Run on the zio event loop, exposed as the `zio` module (default: false)") orelse false;

    const dusty = b.dependency("dusty", .{ .target = target, .optimize = optimize, .use_tls = false, .use_zlib = false }).module("dusty");
    if (use_zio) {
        const zio = b.dependency("zio", .{ .target = target, .optimize = optimize }).module("zio");
        dusty.addImport("zio", zio);
        b.modules.put(b.graph.arena, "zio", zio) catch @panic("OOM");
    }

    const mod = b.addModule("server_dusty", .{
        .root_source_file = b.path("src/Dusty.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("dusty", dusty);
}
