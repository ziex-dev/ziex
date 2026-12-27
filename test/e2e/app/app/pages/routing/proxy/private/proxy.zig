pub fn RouteProxy(proxy: *zx.Proxy) !void {
    if (proxy.request.headers.get("Authorization") == null) {
        proxy.response.setStatus(.unauthorized);
        return proxy.abort();
    }
}

const zx = @import("zx");
