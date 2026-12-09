pub fn Proxy(proxy: *zx.Proxy) !void {
    proxy.state(UserState{ .count = 5 });
    proxy.next();
}

pub const UserState = struct {
    count: usize,
};

const std = @import("std");
const zx = @import("zx");
