/// Passed to a layout: `pub fn Layout(layout: zx.Layout, children: zx.Component) zx.Component`.
const Layout = @This();

const std = @import("std");
const zx = @import("../../../../root.zig");

const Allocator = std.mem.Allocator;
const Request = zx.http.Request;
const Response = zx.http.Response;
const Telemetry = zx.Telemetry;
const Page = zx.Page;

pub const Store = @import("Store.zig");

/// The incoming request, use this to access request body, headers, query, etc.
request: Request,
/// The outgoing response, use this to populate response body, status, headers, etc.
response: Response,
/// Global allocator passed from the app, only cleared when the app is deinitialized.
allocator: Allocator,
/// Arena allocator cleared automatically after the request is processed.
arena: Allocator,
/// The app's Io: `Config.io`, else `zx.io.of(init)`.
io: std.Io,
// Where spans for this request go: `ctx.trace.start(...)`, `zx.db.traced(ctx.trace)`.
trace: Telemetry.Trace = .none,
/// Request-scoped page metadata shared with layouts (title, description, etc.).
store: Store = .{},

pub const Options = struct {
    /// Default for every page below this layout.
    rendering: ?Page.Options.Rendering = null,
    /// Default for every page below this layout.
    navigation: ?Page.Options.Navigation = null,
    /// Default for every page below this layout, except dynamic ones.
    caching: ?zx.attr.Caching = null,
};
