const std = @import("std");
const zx = @import("../../root.zig");

const Client = @import("../client/Client.zig");
const WasmServer = @import("App/Server/Wasm.zig");
comptime {
    _ = @import("../wasm/exports.zig");
}

/// Default std_options for zx apps.
/// Re-export this in your main.zig:
/// ```zig
/// pub const std_options = zx.std_options;
/// ```
pub const std_options: std.Options = .{
    .logFn = if (zx.platform.isClient())
        Client.logFn
    else if (zx.platform.isWasmServer())
        WasmServer.logFn
    else
        std.log.defaultLog,
    .log_scope_levels = &.{
        .{ .scope = .websocket, .level = .warn },
    },
    // Only the segfault handler runs on it, and it costs every thread 256 KiB resident.
    .signal_stack_size = if (std.debug.default_enable_segfault_handler) 1 << 18 else null,
};
