const std = @import("std");

/// The dependency whose build.zig is `build_zig`, which must be a direct dependency of `b`'s package.
pub fn dependencyFromBuildZig(b: *std.Build, comptime build_zig: type, args: anytype) *std.Build.Dependency {
    const pkg_hash = comptime hash: {
        const packages = @import("root").dependencies.packages;
        const names = @typeInfo(packages).@"struct".decl_names;
        @setEvalBranchQuota(names.len * 10 + 1000);
        for (names) |name| {
            const pkg = @field(packages, name);
            if (@hasDecl(pkg, "build_zig") and pkg.build_zig == build_zig) break :hash name;
        }
        @compileError(@typeName(build_zig) ++ " is not the build.zig of a dependency");
    };
    for (b.package.available_deps) |dep| {
        if (std.mem.eql(u8, dep[1], pkg_hash)) return b.dependency(dep[0], args);
    }
    std.debug.panic("{s} is not a dependency in {f}/build.zig.zon", .{ pkg_hash, b.root() });
}

/// The `Build` that `dep`'s own build.zig ran with.
pub fn builderOf(dep: *std.Build.Dependency) *std.Build {
    return dep.package.install_tls.step.owner;
}

// A lazy dependency of `plugin`. With `step` it's only fetched if that step runs, null until then.
pub fn toolDependency(plugin: *std.Build.Dependency, name: []const u8, step: ?*std.Build.Step) ?*std.Build.Dependency {
    const b = builderOf(plugin);
    return if (step) |s| b.dependencyStep(s, name, .{}) else b.dependency(name, .{});
}
