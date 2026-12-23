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

// The page function succeeds; the component fails while rendering.
fn Failing(comptime err: anyerror) type {
    return struct {
        fn Broken(_: std.mem.Allocator) anyerror!zx.Component {
            return err;
        }

        pub fn Page(ctx: zx.Page) zx.Component {
            var _zx = zx.x.allocInit(ctx.arena, .{ .src = @src() });
            return _zx.cmp(Broken, .{ .src = @src() }, .{ .name = "Broken" }, .{});
        }
    };
}

pub const broken = Failing(error.Broken);
pub const missing = Failing(error.NotFound);

pub const referrer = struct {
    pub fn GET(route: zx.Route) void {
        route.response.text(route.request.referrer);
    }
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

    pub fn Socket(ctx: zx.SocketMessage(Data)) !void {
        try ctx.socket.send(.{ .binary = &ctx.data.bytes });
        try ctx.socket.send(.{ .text = "done" });
    }
};
