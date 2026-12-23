const std = @import("std");

/// The app adds its own `zx` to the module; see the README.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("server_httpz", .{
        .root_source_file = b.path("src/Httpz.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("httpz", b.dependency("httpz", .{ .target = target, .optimize = optimize }).module("httpz"));
}
