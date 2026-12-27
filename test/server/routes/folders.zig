const zx = @import("zx");

fn wrap(arena: zx.Allocator, comptime tag: zx.Element.Tag, child: zx.Component) zx.Component {
    var _zx = zx.x.allocInit(arena, .{ .src = @src() });
    return _zx.ele(tag, .{ .allocator = arena, .children = _zx.chs(.{child}) });
}

// /folders/:name and /folders/plain/page
pub const name = struct {
    pub fn Page(ctx: zx.Page) zx.Component {
        return wrap(ctx.arena, .p, .{ .text = ctx.request.pathname });
    }
};

pub const broken = struct {
    pub fn Page(_: zx.Page) !zx.Component {
        return error.Broken;
    }
};

// /folders/plain has no page or route of its own.
pub const plain = struct {
    pub fn Layout(ctx: zx.Layout, children: zx.Component) zx.Component {
        return wrap(ctx.arena, .section, children);
    }

    pub fn NotFound(ctx: zx.Page) zx.Component {
        return wrap(ctx.arena, .p, .{ .text = "plain not found" });
    }

    pub fn Error(ctx: zx.Page, _: anyerror) zx.Component {
        return wrap(ctx.arena, .p, .{ .text = "plain error" });
    }

    pub fn Proxy(proxy: *zx.Proxy) void {
        proxy.response.headers.set("x-plain", "1");
    }
};
