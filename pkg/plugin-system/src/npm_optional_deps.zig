const std = @import("std");
const Dep = @import("sync_deps.zig").Dep;
const dependencyFromBuildZig = @import("package.zig").dependencyFromBuildZig;

/// Read `package.json` from an npm package dependency (root or `package/` prefix).
pub fn readNpmPackageJson(b: *std.Build, dep: *std.Build.Dependency) []const u8 {
    const dir = dep.package.root.root_dir.handle;
    const io = b.graph.io;
    const arena = b.graph.arena;
    return dir.readFileAlloc(io, "package.json", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => dir.readFileAlloc(io, "package/package.json", arena, .unlimited) catch |e| {
            std.debug.panic("failed to read package.json: {s}", .{@errorName(e)});
        },
        else => std.debug.panic("failed to read package.json: {s}", .{@errorName(err)}),
    };
}

// Syncs the `optionalDependencies` of an npm package, with `pathsOf` each dependency.
pub fn addSyncOptionalDeps(
    b: *std.Build,
    parent: *std.Build.Step,
    package_json: []const u8,
    pathsOf: *const fn (dep_name: []const u8) []const []const u8,
) void {
    const parsed = std.json.parseFromSlice(std.json.Value, b.allocator, package_json, .{}) catch |err| {
        std.debug.panic("failed to parse package.json: {s}", .{@errorName(err)});
    };
    defer parsed.deinit();

    const optional = parsed.value.object.get("optionalDependencies") orelse {
        std.log.warn("package.json has no optionalDependencies; nothing to fetch", .{});
        return;
    };
    if (optional != .object) std.debug.panic("optionalDependencies must be an object", .{});

    var deps: std.ArrayList(Dep) = .empty;
    var it = optional.object.iterator();
    while (it.next()) |entry| {
        const pkg_name = entry.key_ptr.*;
        const version = switch (entry.value_ptr.*) {
            .string => |s| s,
            else => std.debug.panic("optionalDependencies[{s}] must be a string version", .{pkg_name}),
        };
        const name = depNameForNpmPackage(b, pkg_name);
        deps.append(b.allocator, .{
            .name = name,
            .url = npmTarballUrl(b, pkg_name, version),
            .version = version,
            .paths = pathsOf(name),
        }) catch @panic("OOM");
    }
    addSyncDeps(b, parent, deps.items);
}

// Sets `deps` in the package's build.zig.zon, with their hashes.
pub fn addSyncDeps(b: *std.Build, parent: *std.Build.Step, deps: []const Dep) void {
    const self = dependencyFromBuildZig(b.createNamespace(), @import("../build.zig"), .{});
    const run = b.addRunArtifact(b.addExecutable(.{
        .name = "sync-deps",
        .root_module = b.createModule(.{ .root_source_file = self.path("src/sync_deps.zig"), .target = b.graph.host }),
    }));
    run.addArg(b.graph.zig_exe);
    run.addFileArg(b.path("build.zig.zon"));
    _ = run.addOutputDirectoryArg2("sync", .{});
    run.setStdIn(.{ .bytes = std.json.Stringify.valueAlloc(b.allocator, deps, .{}) catch @panic("OOM") });
    run.has_side_effects = true;
    parent.dependOn(&run.step);
}

fn depNameForNpmPackage(b: *std.Build, npm_name: []const u8) []const u8 {
    const raw = blk: {
        if (std.mem.startsWith(u8, npm_name, "@")) {
            if (std.mem.findScalar(u8, npm_name, '/')) |slash| {
                const scope = npm_name[1..slash];
                const pkg = npm_name[slash + 1 ..];
                const scope_dash = b.fmt("{s}-", .{scope});
                break :blk if (std.mem.startsWith(u8, pkg, scope_dash))
                    pkg
                else
                    b.fmt("{s}-{s}", .{ scope, pkg });
            }
        }
        break :blk npm_name;
    };

    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(b.allocator, raw.len) catch @panic("OOM");
    for (raw) |c| {
        out.append(b.allocator, switch (c) {
            '-', '.', '/' => '_',
            else => c,
        }) catch @panic("OOM");
    }
    return out.toOwnedSlice(b.allocator) catch @panic("OOM");
}

fn npmTarballUrl(b: *std.Build, npm_name: []const u8, version: []const u8) []const u8 {
    const basename = if (std.mem.findScalarLast(u8, npm_name, '/')) |i|
        npm_name[i + 1 ..]
    else
        npm_name;
    return b.fmt("https://registry.npmjs.org/{s}/-/{s}-{s}.tgz", .{ npm_name, basename, version });
}
