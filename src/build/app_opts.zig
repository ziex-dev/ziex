const std = @import("std");

/// `zx.platform.role`.
pub const Role = enum { server, client };

/// The options `zx` reads outside an app, where nothing replaces them.
pub fn addDefault(b: *std.Build, zx: *std.Build.Module, role: Role) void {
    const app_opts = b.addOptions();
    app_opts.addOption(Role, "role", role);
    app_opts.addOption(bool, "server_wasi_stdio", false);
    app_opts.addOption(bool, "feat_cache_server", false);
    zx.addOptions("app_opts", app_opts);
}
