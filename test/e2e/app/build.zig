const std = @import("std");
const ziex = @import("ziex");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const app_exe = b.addExecutable(.{
        .name = "ziex_e2e",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    _ = try ziex.init(b, app_exe, .{
        .app = .{
            .features = .{
                .sqlite = .{ .server = .enabled },
                .kv = .enabled,
                .cache = .enabled,
                .queue = .enabled,
            },
            // The edge spec loads the bindings from zig-out.
            .client = .{ .bindings = .{ .install_subdir = "pkg/ziex", .build = .enabled } },
        },
        .cli = .{ .build = .enabled, .optimize = .debug },
    });
}
