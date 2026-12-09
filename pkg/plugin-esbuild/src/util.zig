const plugin_system = @import("plugin_system");
const BuildConfig = @import("BuildConfig.zig");

pub const Options = plugin_system.ExcludeFields(BuildConfig, &.{ "entrypoints", "alias" });

pub fn options(config: BuildConfig) Options {
    return plugin_system.options(Options, config);
}
