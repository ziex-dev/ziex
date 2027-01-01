const std = @import("std");
const npm = @import("npm");

pub fn build(b: *std.Build) !void {
    const install = npm.addInstall(b, .{
        .config = .{ .cwd = b.path("") },
    });
    b.package.default_step.dependOn(install.step);

    // Steps that read node_modules wait for the install.
    const install_dep = b.addInstallFile(install.node_modules.path(b, "is-number/index.js"), "is-number.js");
    install.dependOn(&install_dep.step);
    b.package.default_step.dependOn(&install_dep.step);
}
