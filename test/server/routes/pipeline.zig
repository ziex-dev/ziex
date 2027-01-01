const std = @import("std");
const zx = @import("zx");

fn text(arena: std.mem.Allocator, value: []const u8) zx.Component {
    var _zx = zx.x.allocInit(arena, .{ .src = @src() });
    return _zx.ele(.p, .{ .allocator = arena, .children = _zx.chs(.{_zx.txt(value)}) });
}

// /pipeline/cached: the body counts renders, so a cached reply repeats it.
pub const cached = struct {
    pub const options: zx.Page.Options = .{ .caching = .{ .ttl = .fromSeconds(60) } };

    pub var renders: std.atomic.Value(u32) = .init(0);

    pub fn Page(ctx: zx.Page) !zx.Component {
        const n = renders.fetchAdd(1, .monotonic);
        return text(ctx.arena, try std.fmt.allocPrint(ctx.arena, "render {d}", .{n}));
    }
};

// /pipeline/cached/*: the layout's `caching` applies to the pages below.
pub const cached_layout = struct {
    pub const options: zx.Layout.Options = .{ .caching = .{ .ttl = .fromSeconds(60) } };

    pub fn Layout(_: zx.Layout, children: zx.Component) zx.Component {
        return children;
    }
};

fn Counted(comptime page_options: zx.Page.Options) type {
    return struct {
        pub const options = page_options;

        pub fn Page(ctx: zx.Page) !zx.Component {
            const n = cached.renders.fetchAdd(1, .monotonic);
            return text(ctx.arena, try std.fmt.allocPrint(ctx.arena, "render {d}", .{n}));
        }
    };
}

pub const inherited = Counted(.{});
pub const uncached = Counted(.{ .caching = .none });
pub const dynamic = Counted(.{ .rendering = .request });

// Reads a cookie, sent or not.
pub const account = struct {
    pub fn Page(ctx: zx.Page) !zx.Component {
        return text(ctx.arena, ctx.request.cookies.get("user") orelse "nobody");
    }
};

// The proxy decides who gets in; the page itself doesn't look.
pub const members = struct {
    pub fn Page(ctx: zx.Page) !zx.Component {
        return text(ctx.arena, "members only");
    }

    pub fn PageProxy(ctx: *zx.Proxy) void {
        if (ctx.request.headers.get("authorization") == null) {
            ctx.response.setStatus(.unauthorized);
            ctx.response.text("no");
            ctx.abort();
        }
    }
};

pub const set_cookie = struct {
    pub fn Page(ctx: zx.Page) !zx.Component {
        ctx.response.cookies.set("session", "s", null);
        return text(ctx.arena, "hello");
    }
};

// The page function succeeds; the component fails while rendering.
fn Failing(comptime err: anyerror) type {
    return struct {
        fn Broken(_: std.mem.Allocator) anyerror!zx.Component {
            return err;
        }

        pub fn Page(ctx: zx.Page) zx.Component {
            var _zx = zx.x.allocInit(ctx.arena, .{ .src = @src() });
            return _zx.cmp(Broken, .{ .src = @src(), .name = "Broken" }, .{});
        }
    };
}

pub const broken = Failing(error.Broken);
pub const missing = Failing(error.NotFound);

pub const streamed = struct {
    pub const options: zx.Page.Options = .{ .rendering = .streamed };

    pub fn Page(ctx: zx.Page) zx.Component {
        return text(ctx.arena, "streamed");
    }
};

pub const post_only = struct {
    pub fn POST(route: zx.Route) void {
        route.response.text("posted");
    }
};

pub const declared = struct {
    pub fn HEAD(route: zx.Route) void {
        route.response.headers.set("Content-Length", "1234");
    }
};

pub const referrer = struct {
    pub fn GET(route: zx.Route) void {
        route.response.text(route.request.referrer);
    }
};

// /nav/*: one layout whose links follow the page, `Docs` for the section and the rest for the page.
pub const nav = struct {
    pub const options: zx.Layout.Options = .{ .navigation = .segment };

    pub fn Layout(ctx: zx.Layout, children: zx.Component) zx.Component {
        var _zx = zx.x.allocInit(ctx.arena, .{ .src = @src() });
        const path = ctx.request.pathname;
        return _zx.ele(.html, .{ .allocator = ctx.arena, .children = _zx.chs(.{
            _zx.ele(.head, .{ .children = _zx.chs(.{_zx.ele(.title, .{ .children = _zx.chs(.{_zx.txt("Nav")}) })}) }),
            _zx.ele(.body, .{ .children = _zx.chs(.{
                _zx.cmp(Link, .{ .src = @src(), .name = "Link" }, .{ .href = "/nav/a", .current = "true" }),
                _zx.cmp(Link, .{ .src = @src(), .name = "Link" }, .{ .href = "/nav/a", .current = pageIf(path, "/nav/a") }),
                _zx.cmp(Link, .{ .src = @src(), .name = "Link" }, .{ .href = "/nav/b", .current = pageIf(path, "/nav/b") }),
                children,
            }) }),
        }) });
    }

    fn Link(allocator: zx.Allocator, props: struct { href: []const u8, current: ?[]const u8 }) zx.Component {
        var _zx = zx.x.allocInit(allocator, .{ .src = @src() });
        return _zx.ele(.a, .{ .allocator = allocator, .attributes = _zx.attrs(.{
            _zx.attr(@src(), "href", props.href),
            _zx.attr(@src(), "aria-current", props.current),
        }) });
    }

    fn pageIf(path: []const u8, href: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, path, href)) "page" else null;
    }
};

pub const nav_page = struct {
    pub fn Page(ctx: zx.Page) zx.Component {
        var _zx = zx.x.allocInit(ctx.arena, .{ .src = @src() });
        return _zx.cmp(nav.Link, .{ .src = @src(), .name = "Link" }, .{ .href = "/in-page", .current = "page" });
    }
};

pub const nav_prerendered = struct {
    pub const options: zx.Page.Options = .{ .rendering = .prerendered };
    pub const Page = nav_page.Page;
};

pub const nav_cached = struct {
    pub const options: zx.Page.Options = .{ .rendering = .prerendered, .caching = .{ .ttl = .fromSeconds(60) } };
    pub const Page = nav_page.Page;
};

pub const routed = struct {
    pub fn GET(route: zx.Route) void {
        route.response.text("route");
    }
};

// /pipeline/data: replies with the data given to `upgrade`, then `done`.
pub const data = struct {
    const Data = struct { bytes: [1000]u8 };

    pub fn GET(route: zx.Route) !void {
        var value: Data = undefined;
        for (&value.bytes, 0..) |*b, i| b.* = @truncate(i *% 31);
        try route.socket.upgrade(value);
    }

    pub fn Socket(socket: zx.Route.Socket, _: zx.Route.Socket.Message, value: Data) !void {
        try socket.send(.{ .binary = &value.bytes });
        try socket.send(.{ .text = "done" });
    }
};
