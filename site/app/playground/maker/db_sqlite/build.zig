// Stands in for `pkg/db-sqlite`: zig.wasm can't compile C.
const std = @import("std");

pub fn build(b: *std.Build) void {
    _ = b.addModule("sqlite", .{
        .root_source_file = b.path("src/sqlite.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
}
