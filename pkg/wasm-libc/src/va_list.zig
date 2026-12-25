//! C's variadic arguments in the wasm ABI: a pointer to them in memory, each at its natural
//! alignment and at least 4 bytes.
const std = @import("std");

pub const VaList = ?[*]const u8;

pub const Reader = struct {
    addr: usize,

    pub fn init(args: VaList) Reader {
        return .{ .addr = @intFromPtr(args) };
    }

    pub fn next(r: *Reader, comptime T: type) T {
        const at = std.mem.alignForward(usize, r.addr, @max(4, @alignOf(T)));
        r.addr = at + @max(4, @sizeOf(T));
        return @as(*const T, @ptrFromInt(at)).*;
    }
};
