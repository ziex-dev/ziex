const plugin_system = @import("plugin_system");
const InstallConfig = @import("NpmInstallConfig.zig");

pub const Options = plugin_system.ExcludeFields(InstallConfig, &.{"cwd"});

pub fn options(config: InstallConfig) Options {
    return plugin_system.options(Options, config);
}
