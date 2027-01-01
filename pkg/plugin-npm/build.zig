const std = @import("std");
const plugin_system = @import("plugin_system");
const util = @import("src/util.zig");
const host_node = @import("src/host_node.zig");

pub const InstallConfig = @import("src/InstallConfig.zig");

pub const node_version = "26.13.1";

pub const Install = struct {
    name: ?[]const u8 = null,
    config: InstallConfig,
};

pub const Output = struct {
    /// `<cwd>/node_modules`; depend on `step` before reading it.
    node_modules: std.Build.LazyPath,
    step: *std.Build.Step,
    run: *std.Build.Step.Run,

    /// Make `step` wait for the install (e.g. an esbuild run that resolves node_modules).
    pub fn dependOn(self: Output, step: *std.Build.Step) void {
        step.dependOn(self.step);
    }
};

pub var node_path: ?std.Build.LazyPath = null;
pub var npm_cli_path: ?std.Build.LazyPath = null;

/// Override the Zig-managed Node.js binary.
pub fn setNodePath(path: std.Build.LazyPath) void {
    node_path = path;
}

/// Override the Zig-managed `npm-cli.js`.
pub fn setNpmCliPath(path: std.Build.LazyPath) void {
    npm_cli_path = path;
}

/// Zig-managed Node.js binary (or the `setNodePath` override); null on unsupported hosts.
pub fn nodePath(b: *std.Build) ?std.Build.LazyPath {
    if (node_path) |p| return p;
    const dep = plugin_system.dependencyFromBuildZig(b, @This(), .{});
    const host = resolveHostNode(dep, null) orelse return null;
    return host.path(host_node.node_exe);
}

pub fn addInstall(b: *std.Build, item: Install) Output {
    return innerInit(b, item) catch @panic("addInstall");
}

fn innerInit(b: *std.Build, item: Install) !Output {
    const dep = plugin_system.dependencyFromBuildZig(b, @This(), .{});
    const plugin_exe = dep.artifact("npm");
    const cfg = item.config;

    const json_buf = try std.json.Stringify.valueAlloc(b.allocator, util.options(cfg), .{});

    const run = b.addRunArtifact(plugin_exe);
    const name = item.name orelse "npm";
    run.setName(b.fmt("{s} install", .{name}));
    run.setStdIn(.{ .bytes = json_buf });

    run.addArg("--name");
    run.addArg(name);

    // Without these the runner falls back to `npm` on PATH.
    const host = if (node_path == null or npm_cli_path == null) resolveHostNode(dep, &run.step) else null;
    if (node_path orelse if (host) |h| h.path(host_node.node_exe) else null) |p| {
        run.addArg("--node");
        run.addFileArg(p);
    }
    if (npm_cli_path orelse if (host) |h| h.path(host_node.npm_cli) else null) |p| {
        run.addArg("--npm-cli");
        run.addFileArg(p);
    }

    run.addArg("--package-json");
    run.addFileArg(cfg.cwd.path(b, "package.json"));

    // Lockfile, .npmrc and node_modules/.package-lock.json; a change or deletion reinstalls.
    run.addArg("--dep-file");
    _ = run.addDepFileOutputArg2("node_modules.d", .{});

    return .{
        .node_modules = cfg.cwd.path(b, "node_modules"),
        .step = &run.step,
        .run = run,
    };
}

fn resolveHostNode(plugin_dep: *std.Build.Dependency, step: ?*std.Build.Step) ?*std.Build.Dependency {
    const name = host_node.depName() orelse return null;
    return plugin_system.toolDependency(plugin_dep, name, step);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sync_deps = b.option(bool, "sync-deps", "Sync Node.js dist archives and their hashes") orelse false;

    const plugin_system_dep = b.dependency("plugin_system", .{ .target = target, .optimize = optimize });
    const plugin_system_mod = plugin_system_dep.module("plugin_system");

    const exe = b.addExecutable(.{
        .name = "npm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "plugin_system", .module = plugin_system_mod },
            },
        }),
    });
    b.installArtifact(exe);

    {
        const run_cmd = b.addRunArtifact(exe);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();
        const run_step = b.step("run", "Run the plugin");
        run_step.dependOn(&run_cmd.step);
    }

    if (sync_deps) {
        var items: [host_node.platforms.len]plugin_system.Dep = undefined;
        for (host_node.platforms, 0..) |p, i| {
            items[i] = .{
                .name = p.dep_name,
                .url = b.fmt("https://nodejs.org/dist/v{0s}/node-v{0s}-{1s}.{2s}", .{ node_version, p.dist, p.ext }),
                .version = node_version,
                .paths = host_node.paths(p),
            };
        }
        plugin_system.addSyncDeps(b, b.getInstallStep(), &items);
    }
}
