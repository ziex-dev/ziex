const std = @import("std");
const zx = @import("../../../../root.zig");

const bake = @import("../../bake.zig");

const Request = zx.http.Request;
const Telemetry = zx.Telemetry;
const Page = zx.Page;
const Layout = zx.Layout;

// The request's trace, or a new one on `zx.telemetry` outside a server request.
pub fn traceOf(request: Request, io: std.Io) Telemetry.Trace {
    return request.trace orelse zx.telemetry.trace(io);
}

// `cast` copies by `To`'s fields, so one only on `Page` would be dropped silently.
comptime {
    for (@typeInfo(Page).@"struct".field_names) |name| {
        if (!@hasField(Layout, name)) @compileError("zx.Layout is missing zx.Page's field: " ++ name);
    }
}

/// The same request as another route kind, e.g. a page's handed to its layouts.
pub fn cast(comptime To: type, from: anytype) To {
    var to: To = undefined;
    inline for (@typeInfo(To).@"struct".field_names) |name| @field(to, name) = @field(from, name);
    return to;
}

/// A page module's entry: its `Page`, or, for a file struct with `render`
/// (e.g. MDZX), one built from `init(ctx)` or `.{}` and rendered.
pub fn pageFn(comptime T: type) @TypeOf(if (@hasDecl(T, "Page")) T.Page else StructPage(T).entry) {
    return if (@hasDecl(T, "Page")) T.Page else StructPage(T).entry;
}

fn StructPage(comptime T: type) type {
    const comptime_render = @typeInfo(@TypeOf(T.render)).@"fn".param_types.len == 1;
    return struct {
        pub const entry = if (@hasDecl(T, "init"))
            (if (comptime_render) initThenBuilt else initThenRender)
        else if (comptime_render) built else perRequest;

        fn built() zx.Component {
            return (T{}).render();
        }

        fn perRequest(ctx: Page) zx.Component {
            return (T{}).render(ctx.arena);
        }

        fn initThenRender(ctx: Page) anyerror!zx.Component {
            return (try init(ctx)).render(ctx.arena);
        }

        // No fields: `init` only gates the request; the tree is built at comptime.
        fn initThenBuilt(ctx: Page) anyerror!zx.Component {
            _ = try init(ctx);
            return comptime bake.apply(zx.x.callComptime(built, .{}));
        }

        fn init(ctx: Page) anyerror!T {
            const R = @typeInfo(@TypeOf(T.init)).@"fn".return_type.?;
            return if (@typeInfo(R) == .error_union) try T.init(ctx) else T.init(ctx);
        }
    };
}

// `Page()` (built at compile time) or `Page(ctx)`; app/state forms are the server's.
pub fn callPage(comptime func: anytype, ctx: Page) anyerror!zx.Component {
    const info = @typeInfo(@TypeOf(func)).@"fn";
    if (info.param_types.len == 0) return comptime bake.apply(zx.x.callComptime(func, .{}));
    return if (info.return_type.? == zx.Component) func(ctx) else try func(ctx);
}

// `Layout(children)` (built at compile time, `children` filled per render) or `Layout(ctx, children)`.
pub fn callLayout(comptime func: anytype, ctx: Layout, children: zx.Component) zx.Component {
    if (@typeInfo(@TypeOf(func)).@"fn".param_types.len == 1) return zx.x.fillSlot(ctx.arena, comptime zx.x.slotted(func), children);
    return func(ctx, children);
}
