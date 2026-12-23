const std = @import("std");
const zx = @import("zx");

// Each proxy and handler appends a tag to `x-trace`, so tests can read the run order.
fn trace(res: anytype, arena: std.mem.Allocator, tag: []const u8) void {
    const prev = res.headers.get("x-trace") orelse return res.headers.set("x-trace", tag);
    res.headers.set("x-trace", std.mem.concat(arena, u8, &.{ prev, ",", tag }) catch return);
}

pub const State = struct { user: []const u8 };

// /proxy: wraps everything below it.
pub const root = struct {
    pub fn Proxy(proxy: *zx.Proxy) !void {
        trace(proxy.response, proxy.arena, "root>");
        if (proxy.request.headers.get("x-fail-before") != null) return error.ProxyFailed;
        proxy.next();
        trace(proxy.response, proxy.arena, "<root");
        // The handler's status is visible after next().
        proxy.response.headers.set("x-seen-status", try proxy.arena.print("{d}", .{@backingInt(proxy.response.status())}));
    }

    pub fn GET(route: zx.Route) void {
        trace(route.response, route.arena, "handler");
        route.response.text("root");
    }
};

// /proxy/inner: a proxy without next() still continues, and state reaches the handler.
pub const inner = struct {
    pub fn Proxy(proxy: *zx.Proxy) void {
        trace(proxy.response, proxy.arena, "inner");
    }

    pub fn RouteProxy(proxy: *zx.Proxy) void {
        trace(proxy.response, proxy.arena, "route-proxy");
        proxy.state(State{ .user = "ada" });
    }

    pub fn PageProxy(proxy: *zx.Proxy) void {
        trace(proxy.response, proxy.arena, "page-proxy");
    }

    pub fn GET(route: zx.Route, _: void, state: ?*const State) void {
        trace(route.response, route.arena, "handler");
        route.response.text(if (state) |s| s.user else "none");
    }
};

// /proxy/inner/page: PageProxy of its own route only; ancestors' RouteProxy/PageProxy don't cascade.
pub const page = struct {
    pub fn PageProxy(proxy: *zx.Proxy) void {
        trace(proxy.response, proxy.arena, "page-proxy");
        proxy.next();
        proxy.response.headers.set("x-after-page", "1");
    }

    pub fn RouteProxy(proxy: *zx.Proxy) void {
        trace(proxy.response, proxy.arena, "route-proxy");
    }

    pub fn Page(ctx: zx.Page) zx.Component {
        trace(ctx.response, ctx.arena, "page");
        var _zx = zx.x.allocInit(ctx.arena, .{ .src = @src() });
        return _zx.ele(.p, .{ .allocator = ctx.arena, .children = _zx.chs(.{_zx.txt("proxied page")}) });
    }
};

// /proxy/guard: aborts before the handler unless authorized; the outer proxy still unwinds.
pub const guard = struct {
    pub fn RouteProxy(proxy: *zx.Proxy) void {
        trace(proxy.response, proxy.arena, "guard");
        if (proxy.request.headers.get("authorization") == null) {
            proxy.response.setStatus(.forbidden);
            proxy.response.text("blocked");
            return proxy.abort();
        }
    }

    pub fn GET(route: zx.Route) void {
        trace(route.response, route.arena, "handler");
        route.response.text("allowed");
    }
};

// /proxy/after: rewrites the response after the handler, or replaces it with abort().
pub const after = struct {
    pub fn RouteProxy(proxy: *zx.Proxy) void {
        proxy.next();
        proxy.next(); // a second call does nothing
        proxy.response.setStatus(.created);
        proxy.response.headers.set("x-after", "1");
        if (proxy.request.headers.get("x-replace") != null) {
            proxy.response.text("replaced");
            proxy.abort();
        }
    }

    pub fn GET(route: zx.Route) void {
        trace(route.response, route.arena, "handler");
        route.response.text("original");
    }
};

// /actions/guarded: a page and a route in one folder, where only the page needs a cookie.
pub const members = struct {
    pub fn PageProxy(proxy: *zx.Proxy) void {
        if (proxy.request.cookies.get("visitor") != null) return;
        proxy.response.setStatus(.unauthorized);
        proxy.abort();
    }

    pub fn POST(route: zx.Route) void {
        route.response.text("route");
    }
};

// /proxy/fail: a failing proxy stops the chain and answers 500.
pub const fail = struct {
    pub fn RouteProxy(_: *zx.Proxy) !void {
        return error.ProxyFailed;
    }

    pub fn GET(route: zx.Route) void {
        trace(route.response, route.arena, "handler");
        route.response.text("unreachable");
    }
};

// /proxy/items/:id and /proxy/items/:id/detail: Proxy in a dynamic segment cascades.
pub const item = struct {
    pub fn Proxy(proxy: *zx.Proxy) void {
        trace(proxy.response, proxy.arena, "item");
    }

    pub fn GET(route: zx.Route) void {
        trace(route.response, route.arena, "handler");
        route.response.text("item");
    }
};

pub const item_detail = struct {
    pub fn GET(route: zx.Route) void {
        trace(route.response, route.arena, "handler");
        route.response.text("detail");
    }
};
