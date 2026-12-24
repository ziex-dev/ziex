const std = @import("std");
const ziex = @import("ziex");
const kit = @import("kit");

pub fn build(b: *std.Build) !void {
    const exe = b.addExecutable(.{
        .name = "ziex_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
        }),
    });

    const ui = kit.init(b, .{});
    const app = try ziex.init(b, exe, .{
        .app = .{ .styles = &.{ui.styles()} },
    });
    ui.addImport(app);
}
