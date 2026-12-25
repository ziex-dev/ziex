//! Replaces the root of Zig's libc (`lib/c.zig`) to build only the modules that need no OS.
//! `build.zig` puts it next to a copy of `lib/c`, whose files import it as `../c.zig`.
const std = @import("std");

pub const panic = std.debug.no_panic;
pub const std_options: std.Options = .{ .page_size_min = 64 * 1024, .page_size_max = 64 * 1024 };

pub inline fn symbol(comptime func: *const anyopaque, comptime name: []const u8) void {
    @export(func, .{ .name = name, .linkage = .weak, .visibility = .hidden });
}

comptime {
    _ = @import("c/ctype.zig");
    _ = @import("c/inttypes.zig");
    _ = @import("c/malloc.zig");
    _ = @import("c/math.zig");
    _ = @import("c/search.zig");
    _ = @import("c/stdlib.zig");
    _ = @import("c/string.zig");
    _ = @import("c/strings.zig");
    _ = @import("c/wchar.zig");
}
