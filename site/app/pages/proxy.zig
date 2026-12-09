const zx = @import("zx");

var _count: usize = 0;
/// Global proxy - cascades to all child routes (like layouts)
/// Called before page/route handlers - can intercept requests
pub fn Proxy(proxy: *zx.Proxy) !void {
    // Example: Log all requests
    // _ = proxy;
    _count += 1;
    // std.log.info("Proxy count: {d}", .{_count});
    // Example: Check authentication for all routes
    // if (proxy.request.headers.get("Authorization") == null) {
    //     proxy.response.setStatus(.unauthorized);
    //     proxy.abort(); // Stop chain - no further handlers will run
    //     return;
    // }
    // proxy.next(); // Continue to next handler (optional, continues by default)

    if (_count > 2) {
        // _count = 0;
        // proxy.response.setStatus(.unauthorized);
        // proxy.response.headers.set("Content-Type", "text/plain");
        // proxy.response.text("Unauthorized");
        // return proxy.abort(); // Stop chain - no further handlers will run
    }
    proxy.next(); // Continue to next handler
}

/// Executed before API route handlers (route.zig) - does NOT cascade
pub fn RouteProxy(proxy: *zx.Proxy) !void {
    // Example: API-specific authentication
    if (proxy.request.headers.get("Authorization") == null) {
        proxy.response.setStatus(.unauthorized);
        // proxy.abort(); // Uncomment to stop the chain
    }
    proxy.next(); // Continue to route handler
}

/// Executed before page handlers (page.zig) - does NOT cascade
pub fn PageProxy(proxy: *zx.Proxy) !void {
    // Example: Log all requests
    // _ = proxy;
    _count += 1;
    // std.log.info("Proxy count: {d}", .{_count});
    // Example: Check authentication for all routes
    // if (proxy.request.headers.get("Authorization") == null) {
    //     proxy.response.setStatus(.unauthorized);
    //     proxy.abort(); // Stop chain - no further handlers will run
    //     return;
    // }
    // proxy.next(); // Continue to next handler (optional, continues by default)

    // if (_count > 2) {
    //     _count = 0;
    //     proxy.response.setStatus(.unauthorized);
    //     proxy.response.headers.set("Content-Type", "text/plain");
    //     proxy.response.text("Unauthorized");
    //     return proxy.abort(); // Stop chain - no further handlers will run
    // }
    proxy.next(); // Continue to next handler
}
