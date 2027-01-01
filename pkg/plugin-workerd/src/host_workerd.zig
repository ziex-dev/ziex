const std = @import("std");
const builtin = @import("builtin");

// build.zig.zon dependency name for the host's workerd, null if unsupported.
pub fn depName() ?[]const u8 {
    return switch (builtin.os.tag) {
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => "cloudflare_workerd_darwin_arm64",
            .x86_64 => "cloudflare_workerd_darwin_64",
            else => null,
        },
        .linux => switch (builtin.cpu.arch) {
            .aarch64 => "cloudflare_workerd_linux_arm64",
            .x86_64 => "cloudflare_workerd_linux_64",
            else => null,
        },
        .windows => switch (builtin.cpu.arch) {
            // Windows on Arm runs it emulated.
            .aarch64, .x86_64 => "cloudflare_workerd_windows_64",
            else => null,
        },
        else => null,
    };
}

pub const exe_name = if (builtin.os.tag == .windows) "bin/workerd.exe" else "bin/workerd";

// The files of a platform's package that are needed.
pub fn paths(dep_name: []const u8) []const []const u8 {
    return if (std.mem.find(u8, dep_name, "windows") != null) &.{"bin/workerd.exe"} else &.{"bin/workerd"};
}
