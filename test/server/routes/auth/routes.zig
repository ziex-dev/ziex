const std = @import("std");
const zx = @import("zx");
const app = @import("app.zig");

// Every sign-in endpoint, through `Auth.handle`.
pub const handler = struct {
    pub fn Route(route: zx.Route) !void {
        return (try app.of(route)).handle(route);
    }
};

pub const me = struct {
    pub fn RouteProxy(proxy: *zx.Proxy) void {
        const auth = app.of(proxy) catch return proxy.abort();
        if (auth.guard(proxy, "/auth/login")) |owner| proxy.state(owner);
    }

    pub fn GET(route: zx.Route) !void {
        const owner = (try app.of(route)).account(route.arena) orelse return error.Unreachable;
        route.response.text(owner.name);
    }

    pub fn POST(route: zx.Route) !void {
        return GET(route);
    }
};

// The fake provider: code "good" buys token "tok", which reads user 42.
pub const provider_token = struct {
    pub fn POST(route: zx.Route) !void {
        const form = route.request.formData();
        const verifier: []const u8 = form.get("code_verifier") orelse "";
        const ok = std.mem.eql(u8, form.get("code") orelse "", "good") and
            std.mem.eql(u8, form.get("client_secret") orelse "", "secret") and
            verifier.len == 43;
        if (!ok) return route.response.json(.{ .@"error" = "bad_verification_code" }, .{});
        try route.response.json(.{ .access_token = "tok", .token_type = "bearer" }, .{});
    }
};

pub const provider_user = struct {
    pub fn GET(route: zx.Route) !void {
        if (!std.mem.eql(u8, route.request.headers.get("authorization") orelse "", "Bearer tok")) {
            route.response.setStatus(.unauthorized);
            return route.response.text("unauthorized");
        }
        try route.response.json(.{ .id = 42, .login = "octo" }, .{});
    }
};
