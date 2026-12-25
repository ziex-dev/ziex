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
        .imports = &.{ self, .{ .name = "std_tls", .module = b.createModule(.{ .root_source_file = patchedStd(b) }) } },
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

// `std.crypto.tls` of the Zig in use, with `tls.patch` applied: it answers a server that asks
// for a client certificate, which std rejects. Drop the patch once std does.
fn patchedStd(b: *std.Build) std.Build.LazyPath {
    const lib: std.Build.LazyPath = .zig_lib;
    const patch = b.addRunArtifact(b.addExecutable(.{
        .name = "patch",
        .root_module = b.createModule(.{ .root_source_file = b.path("../../src/build/patch.zig"), .target = b.graph.host }),
    }));
    patch.setName("patch std.crypto.tls");
    patch.addDirectoryArg2(lib, .{});
    patch.addFileArg(b.path("tls.patch"));
    const patched = patch.addOutputDirectoryArg2("tls", .{});
    for ([_][]const u8{ "std/crypto/tls.zig", "std/crypto/tls/Client.zig" }) |path| patch.addFileInput(lib.path(b, path));
    return patched.path(b, "std/crypto/tls.zig");
}
