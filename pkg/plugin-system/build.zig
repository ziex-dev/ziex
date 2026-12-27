const std = @import("std");

pub const ExcludeFields = @import("src/exclude_fields.zig").ExcludeFields;
pub const options = @import("src/exclude_fields.zig").options;
pub const writeDepFile = @import("src/dep_file.zig").writeDepFile;
pub const addSyncOptionalDeps = @import("src/npm_optional_deps.zig").addSyncOptionalDeps;
pub const readNpmPackageJson = @import("src/npm_optional_deps.zig").readNpmPackageJson;
pub const Dep = @import("src/sync_deps.zig").Dep;
pub const dependencyFromBuildZig = @import("src/package.zig").dependencyFromBuildZig;
pub const toolDependency = @import("src/package.zig").toolDependency;
pub const builderOf = @import("src/package.zig").builderOf;
pub const addSyncDeps = @import("src/npm_optional_deps.zig").addSyncDeps;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    _ = b.addModule("plugin_system", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
