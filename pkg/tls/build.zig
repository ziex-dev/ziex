const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tls = b.addModule("tls", .{ .root_source_file = b.path("src/tls.zig"), .target = target, .optimize = optimize });
    const self: std.Build.Module.Import = .{ .name = "tls", .module = tls };

    // The default. `ziex.init` replaces it for `.tls = .{ .openssl = ... }` or `.custom`.
    tls.addImport("tls_backend", b.createModule(.{
        .root_source_file = b.path("src/std.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{self},
    }));

    // Linked by whoever uses it.
    const openssl = b.addModule("openssl", .{
        .root_source_file = b.path("src/openssl.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{self},
    });
    openssl.addCSourceFile(.{ .file = b.path("src/openssl.c") });
}
