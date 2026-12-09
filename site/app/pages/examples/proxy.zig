pub fn Proxy(proxy: *zx.Proxy) !void {
    if (std.mem.eql(u8, proxy.request.pathname, "/old")) {
        proxy.response.redirect("/new", null);
        proxy.abort();
    } else {
        proxy.next();
    }
}

const std = @import("std");
const zx = @import("zx");
