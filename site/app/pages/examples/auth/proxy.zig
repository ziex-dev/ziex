/// Runs before every page and route in /examples/auth/*
pub fn Proxy(proxy: *zx.Proxy) !void {
    const session = proxy.request.cookies.get("session");
    proxy.state(AuthState{
        .username = session,
        .is_authenticated = session != null,
    });

    if (isProtectedRoute(proxy.request.pathname) and session == null) {
        proxy.response.redirect("/examples/auth?msg=You must be logged in to access /examples/auth/protected route", .found);
        return proxy.abort();
    }
}

const protected_routes: []const []const u8 = &.{"/examples/auth/protected"};
fn isProtectedRoute(path: []const u8) bool {
    for (protected_routes) |route|
        if (std.mem.eql(u8, path, route))
            return true;

    return false;
}

pub const AuthState = struct {
    username: ?[]const u8,
    is_authenticated: bool = false,
};

const zx = @import("zx");
const std = @import("std");
