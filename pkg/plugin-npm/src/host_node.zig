const std = @import("std");
const builtin = @import("builtin");

pub const Platform = struct { dep_name: []const u8, dist: []const u8, ext: []const u8 };

/// Node.js dist archives fetched via `-Dsync-deps`.
pub const platforms = [_]Platform{
    .{ .dep_name = "node_darwin_arm64", .dist = "darwin-arm64", .ext = "tar.xz" },
    .{ .dep_name = "node_darwin_x64", .dist = "darwin-x64", .ext = "tar.xz" },
    .{ .dep_name = "node_linux_arm64", .dist = "linux-arm64", .ext = "tar.xz" },
    .{ .dep_name = "node_linux_x64", .dist = "linux-x64", .ext = "tar.xz" },
    .{ .dep_name = "node_linux_ppc64le", .dist = "linux-ppc64le", .ext = "tar.xz" },
    .{ .dep_name = "node_linux_s390x", .dist = "linux-s390x", .ext = "tar.xz" },
    .{ .dep_name = "node_win_arm64", .dist = "win-arm64", .ext = "zip" },
    .{ .dep_name = "node_win_x64", .dist = "win-x64", .ext = "zip" },
};

/// build.zig.zon dependency name for the host's Node.js archive, null if unsupported.
pub fn depName() ?[]const u8 {
    return switch (builtin.os.tag) {
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => "node_darwin_arm64",
            .x86_64 => "node_darwin_x64",
            else => null,
        },
        .linux => if (builtin.abi.isMusl()) null else switch (builtin.cpu.arch) {
            .aarch64 => "node_linux_arm64",
            .x86_64 => "node_linux_x64",
            .powerpc64le => "node_linux_ppc64le",
            .s390x => "node_linux_s390x",
            else => null,
        },
        .windows => switch (builtin.cpu.arch) {
            .aarch64 => "node_win_arm64",
            .x86_64 => "node_win_x64",
            else => null,
        },
        else => null,
    };
}

// zig fetch strips the archive's top-level `node-vX-<platform>/` directory.
pub const node_exe = if (builtin.os.tag == .windows) "node.exe" else "bin/node";
pub const npm_cli = if (builtin.os.tag == .windows)
    "node_modules/npm/bin/npm-cli.js"
else
    "lib/node_modules/npm/bin/npm-cli.js";

// The files of a platform's archive that are needed. npm and npx are for lifecycle scripts.
pub fn paths(p: Platform) []const []const u8 {
    return if (std.mem.startsWith(u8, p.dist, "win"))
        &.{ "node.exe", "npm", "npm.cmd", "npx", "npx.cmd", "node_modules/npm", "LICENSE" }
    else
        &.{ "bin", "lib/node_modules/npm", "LICENSE" };
}
