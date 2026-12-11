const std = @import("std");
const ziex = @import("ziex");

const Transport = enum { auto, std, httpz };

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info and symbols");
    const transport = b.option(Transport, "transport", "Server transport (default: auto, which is httpz)") orelse .auto;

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

    _ = try ziex.init(b, app_exe, .{
        .cli = .{ .optimize = .debug },
        .app = .{
            .server = .{
                .transport = switch (transport) {
                    .auto => .auto,
                    .std => .std,
                    .httpz => .httpz,
                },
            },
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
}
