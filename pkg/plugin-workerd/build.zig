const std = @import("std");
const plugin_system = @import("plugin_system");
const host_workerd = @import("src/host_workerd.zig");
const build_zon = @import("build.zig.zon");

pub const Runner = struct {
    name: []const u8 = "workerd-runner",
    // `wrangler.json`, `wrangler.jsonc` or `.capnp` file to serve.
    config: std.Build.LazyPath,
    // esbuild that bundles the config's `main` [default: from node_modules or PATH]
    esbuild: ?std.Build.LazyPath = null,
};

pub var workerd_path: ?std.Build.LazyPath = null;

// Override the Zig-managed workerd binary.
pub fn setWorkerdPath(p: std.Build.LazyPath) void {
    workerd_path = p;
}

// Zig-managed workerd binary (or the `setWorkerdPath` override); null on unsupported hosts.
pub fn workerdPath(b: *std.Build) ?std.Build.LazyPath {
    if (workerd_path) |p| return p;
    const dep = b.dependencyFromBuildZig(@This(), .{});
    const host = dep.builder.dependencyLazy(host_workerd.depName() orelse return null, .{}) catch return null;
    return host.path(host_workerd.exe_name);
}

// A host executable that serves `config` on workerd. Its arguments go to `workerd serve`.
// Listens on `PORT` (default 3000), or where `zx dev --runner` tells it to.
pub fn addRunner(b: *std.Build, runner: Runner) *std.Build.Step.Compile {
    const dep = b.dependencyFromBuildZig(@This(), .{});
    // Untracked: the runner reads these when it starts.
    const options = b.addOptions();
    options.addOption([]const u8, "version", build_zon.version);
    options.addOptionPathUntracked("config", runner.config);
    if (workerdPath(b)) |p| options.addOptionPathUntracked("workerd", p);
    if (runner.esbuild) |p| options.addOptionPathUntracked("esbuild", p);

    return b.addExecutable(.{
        .name = runner.name,
        .root_module = b.createModule(.{
            .root_source_file = dep.path("src/main.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .imports = &.{.{ .name = "options", .module = options.createModule() }},
        }),
    });
}

pub fn build(b: *std.Build) void {
    const sync_deps = b.option(bool, "sync-deps", "Sync optionalDependencies via zig fetch") orelse false;
    if (sync_deps) {
        const workerd_dep = b.lazyDependency("workerd", .{}) orelse return;
        plugin_system.addOptionalDependencyFetches(b, b.getInstallStep(), plugin_system.readNpmPackageJson(b, workerd_dep));
    }
}
