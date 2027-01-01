const std = @import("std");
const ziex = @import("ziex");

pub fn build(b: *std.Build) !void {
    const exe = b.addExecutable(.{
        .name = "server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
        }),
    });
    _ = try ziex.init(b, exe, .{
        .app = .{ .features = .{
            .sqlite = .{ .server = .{} },
            .kv = .{ .server = .{} },
            .cache = .{ .server = .{} },
            .bucket = .{ .server = .{ .provider = .wasm } },
            .queue = .{ .server = .{} },
            .email = .{ .server = .{ .provider = .wasm } },
            .flag = .{ .server = .{ .provider = .kv } },
        } },
    });
}
