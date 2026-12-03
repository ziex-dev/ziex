//! Terminal queries `std.Io.Terminal` does not cover.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// Width of the terminal behind `file` in columns; null when it is not one.
pub fn columns(io: Io, file: Io.File) ?u16 {
    switch (builtin.os.tag) {
        .windows => {
            var info = std.os.windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
            const status = info.operate(io, file) catch return null;
            if (status != .SUCCESS) return null;
            return positive(info.Data.dwWindowSize.X);
        },
        .wasi => return null,
        else => {
            var size: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
            const result = io.operate(.{ .device_io_control = .{
                .file = file,
                .code = std.posix.T.IOCGWINSZ,
                .arg = &size,
            } }) catch return null;
            if (result.device_io_control < 0) return null;
            return positive(size.col);
        },
    }
}

fn positive(n: anytype) ?u16 {
    return if (n > 0) @intCast(n) else null;
}
