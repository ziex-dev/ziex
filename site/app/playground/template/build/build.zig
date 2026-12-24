const std = @import("std");
const ziex = @import("ziex");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) !void {
    const exe = b.addExecutable(.{
        .name = "ziex_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
        }),
    });

    // Pages import these as `@import("config")`.
    const config = b.addOptions();
    config.addOption([]const u8, "version", manifest.version);
    config.addOption(i32, "step", 5);

    const app = try ziex.init(b, exe, .{});
    app.addImport("config", config.createModule());
}
