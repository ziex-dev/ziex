const std = @import("std");
const zx = @import("zx");

const Request = zx.server.Request;
const Response = zx.server.Response;
const Page = zx.Page;
const Layout = zx.Layout;
const ServerApp = zx.server.App;
const tryExtractParams = zx.Router.tryExtractParams;
const patternMatchScore = zx.Router.patternMatchScore;
const RouteMatch = zx.Router.RouteMatch;

const AppCtx = struct { port: u16 };
const StateCtx = struct { count: i32 };

var seen_page_app_port: u16 = 0;
var seen_page_state_count: i32 = 0;

var seen_layout_app_port: u16 = 0;
var seen_layout_state_count: i32 = 0;

const PageModule = struct {
    pub fn Page(page: zx.Page, app: AppCtx, state: StateCtx) zx.Component {
        _ = page;
        seen_page_app_port = app.port;
        seen_page_state_count = state.count;
        return .{ .text = "ok" };
    }
};

const LayoutModule = struct {
    pub fn Layout(layout: zx.Layout, child: zx.Component, app: AppCtx, state: StateCtx) zx.Component {
        _ = layout;
        seen_layout_app_port = app.port;
        seen_layout_state_count = state.count;
        return child;
    }
};

const OptionalPageModule = struct {
    pub var saw_null: bool = false;

    pub fn Page(page: zx.Page, app: ?*const AppCtx) zx.Component {
        _ = page;
        saw_null = (app == null);
        return .{ .text = "ok" };
    }
};

fn makeReqRes(alloc: std.mem.Allocator) struct { req: Request, res: Response } {
    const req = Request.init(.{ .url = "/", .arena = alloc });
    const res = Response.init(.{ .arena = alloc });
    return .{ .req = req, .res = res };
}

// --- Context Type Aliases --- //

test "page ctx > layout is its own type with the same fields" {
    try std.testing.expect(Page != Layout);
    const a = @typeInfo(Page).@"struct".field_names;
    const b = @typeInfo(Layout).@"struct".field_names;
    try std.testing.expectEqual(a.len, b.len);
    inline for (a, b) |x, y| try std.testing.expectEqualStrings(x, y);
}

// --- Page --- //

test "page ctx > has request field" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const req = Request.init(.{
        .url = "/test",
        .method = .POST,
        .arena = alloc,
    });

    const res = Response.init(.{ .arena = alloc });

    const ctx = Page.init(req, res, alloc, std.testing.io);

    try std.testing.expectEqualStrings("/test", ctx.request.url);
    try std.testing.expectEqual(Request.Method.POST, ctx.request.method);
}

test "page ctx > has response field" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const req = Request.init(.{ .arena = alloc });
    const res = Response.init(.{ .arena = alloc });

    const ctx = Page.init(req, res, alloc, std.testing.io);

    try std.testing.expect(ctx.response.headers.get("Content-Type") == null);
}

test "page ctx > has allocator and arena fields" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const req = Request.init(.{ .arena = alloc });
    const res = Response.init(.{ .arena = alloc });
    const ctx = Page.init(req, res, alloc, std.testing.io);

    // Verify fields are accessible
    _ = ctx.allocator;
    _ = ctx.arena;
    _ = ctx.io;
    _ = ctx.store;
}

test "page store > get returns null when unset" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const store = zx.Page.Store.init(alloc);
    try std.testing.expect(store.get("title") == null);
}

test "page store > set then get round-trips and overwrites" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const store = zx.Page.Store.init(alloc);
    store.set("title", "Hello");
    try std.testing.expectEqualStrings("Hello", store.get("title").?);

    store.set("title", "World");
    try std.testing.expectEqualStrings("World", store.get("title").?);
}

test "page store > shared store visible across page and layout contexts" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const rr = makeReqRes(alloc);
    const page_ctx = Page.init(rr.req, rr.res, alloc, std.testing.io);
    const layout_ctx = zx.Router.cast(Layout, page_ctx);

    page_ctx.store.set("title", "From page");
    page_ctx.store.set("description", "Meta");

    try std.testing.expectEqualStrings("From page", layout_ctx.store.get("title").?);
    try std.testing.expectEqualStrings("Meta", layout_ctx.store.get("description").?);
}

test "page store > separate init contexts do not share" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const rr = makeReqRes(alloc);
    const a = Page.init(rr.req, rr.res, alloc, std.testing.io);
    const b = Page.init(rr.req, rr.res, alloc, std.testing.io);

    a.store.set("title", "only-a");
    try std.testing.expect(b.store.get("title") == null);
}

test "meta > page injects app/state positional values" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const rr = makeReqRes(alloc);
    const page_fn = ServerApp.page(PageModule);
    const ctx = zx.Page.init(rr.req, rr.res, alloc, std.testing.io);

    var app = AppCtx{ .port = 5588 };
    var state = StateCtx{ .count = 42 };

    _ = try page_fn(ctx, @ptrCast(&app), @ptrCast(&state));

    try std.testing.expectEqual(@as(u16, 5588), seen_page_app_port);
    try std.testing.expectEqual(@as(i32, 42), seen_page_state_count);
}

test "meta > layout injects app/state positional values" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    const rr = makeReqRes(alloc);
    const layout_fn = ServerApp.layout(LayoutModule);
    const ctx = zx.Router.cast(zx.Layout, zx.Page.init(rr.req, rr.res, alloc, std.testing.io));

    var app = AppCtx{ .port = 9000 };
    var state = StateCtx{ .count = 7 };
    const child = zx.Component{ .text = "child" };

    _ = try layout_fn(ctx, child, @ptrCast(&app), @ptrCast(&state));

    try std.testing.expectEqual(@as(u16, 9000), seen_layout_app_port);
    try std.testing.expectEqual(@as(i32, 7), seen_layout_state_count);
}

test "meta > page injects null for optional app param" {
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fba.allocator();

    OptionalPageModule.saw_null = false;

    const rr = makeReqRes(alloc);
    const page_fn = ServerApp.page(OptionalPageModule);
    const ctx = zx.Page.init(rr.req, rr.res, alloc, std.testing.io);

    _ = try page_fn(ctx, null, null);

    try std.testing.expect(OptionalPageModule.saw_null);
}

fn Seen(comptime App: type, comptime State: type) type {
    return struct {
        var app: App = undefined;
        var state: State = undefined;

        pub fn Page(_: zx.Page, a: App, s: State) zx.Component {
            app = a;
            state = s;
            return .{ .text = "ok" };
        }
    };
}

test "meta > optional app and state wrap the value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const rr = makeReqRes(alloc);
    const page: zx.Page = .init(rr.req, rr.res, alloc, std.testing.io);
    const app: AppCtx = .{ .port = 5588 };

    var proxy: zx.Proxy = .init(rr.req, rr.res, alloc, alloc, std.testing.io);

    const Value = Seen(?AppCtx, ?StateCtx);
    proxy.state(StateCtx{ .count = 42 });
    _ = try ServerApp.page(Value)(page, &app, proxy.chain.state);
    try std.testing.expectEqual(5588, Value.app.?.port);
    try std.testing.expectEqual(42, Value.state.?.count);

    // An optional passed to `state` arrives the same way.
    proxy.state(@as(?StateCtx, .{ .count = 7 }));
    _ = try ServerApp.page(Value)(page, &app, proxy.chain.state);
    try std.testing.expectEqual(7, Value.state.?.count);
    proxy.state(@as(?StateCtx, null));
    _ = try ServerApp.page(Value)(page, null, proxy.chain.state);
    try std.testing.expectEqual(null, Value.app);
    try std.testing.expectEqual(null, Value.state);

    const Pointer = Seen(?*const AppCtx, ?*const StateCtx);
    proxy.state(StateCtx{ .count = 9 });
    _ = try ServerApp.page(Pointer)(page, &app, proxy.chain.state);
    try std.testing.expectEqual(&app, Pointer.app.?);
    try std.testing.expectEqual(9, Pointer.state.?.count);
}

test "params > glob_all catch-all matches nested paths" {
    var m = RouteMatch{ .route = undefined };
    try std.testing.expect(tryExtractParams("/:*", "/anything/everything", &m));
    try std.testing.expectEqual(@as(usize, 1), m.param_count);
    try std.testing.expectEqualStrings("anything", m.getParam("*").?);
}

test "params > glob_all catch-all matches single segment" {
    var m = RouteMatch{ .route = undefined };
    try std.testing.expect(tryExtractParams("/:*", "/anything", &m));
    try std.testing.expectEqualStrings("anything", m.getParam("*").?);
}

test "params > static route does not match extra segments" {
    var m = RouteMatch{ .route = undefined };
    try std.testing.expect(!tryExtractParams("/search.json", "/search.json/extra", &m));
}

test "params > static route matches exactly" {
    var m = RouteMatch{ .route = undefined };
    try std.testing.expect(tryExtractParams("/search.json", "/search.json", &m));
}

test "score > static routes outrank catch-all params" {
    try std.testing.expect(patternMatchScore("/search.json") > patternMatchScore("/:*"));
}

test "score > root route is specific" {
    try std.testing.expect(patternMatchScore("/") > patternMatchScore("/:*"));
}
