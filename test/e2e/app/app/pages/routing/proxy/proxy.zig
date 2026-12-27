pub fn Proxy(proxy: *zx.Proxy) !void {
    proxy.next();
    proxy.response.headers.set("X-Served-By", "ziex");
}

const zx = @import("zx");
