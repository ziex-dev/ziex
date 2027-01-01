/// Passed to a page: `pub fn Page(page: zx.Page) zx.Component`.
const Page = @This();

const std = @import("std");
const zx = @import("../../../../root.zig");

const routing = @import("routing.zig");

const Allocator = std.mem.Allocator;
const Request = zx.http.Request;
const Response = zx.http.Response;
const Telemetry = zx.Telemetry;
const Static = zx.Static;

// Anchors the wasm exports: every app reaches `Page.Options` through its routes.
comptime {
    _ = @import("../../../wasm/exports.zig");
}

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

pub fn init(request: Request, response: Response, allocator: Allocator, io: std.Io) Page {
    return .{
        .request = request,
        .response = response,
        .allocator = allocator,
        .arena = request.arena,
        .io = io,
        .trace = routing.traceOf(request, io),
        .store = Store.init(request.arena),
    };
}

pub const Options = struct {
    pub const Method = enum {
        GET,
        POST,
        PUT,
        DELETE,
        PATCH,
        OPTIONS,
        HEAD,
        CONNECT,
        TRACE,
        ALL,
    };

    /// How and when a page or route is rendered. Set it on a page, or on a layout to
    /// apply it to every page below that layout; the nearest setting wins.
    ///
    /// ```zig
    /// pub const options = zx.Page.Options{ .rendering = .prerendered };
    /// ```
    pub const Rendering = struct {
        /// Pre-render next to the server/edge app in `zx build --prerender` builds.
        prerender: bool = false,
        /// Never pre-render; always render per request (also skipped by `zx build --static`).
        dynamic: bool = false,
        /// Send the response in parts: async components of a page as they resolve,
        /// and what a route writes as it writes it.
        stream: bool = false,

        pub const default: Rendering = .{};
        /// Pre-rendered in every build that pre-renders.
        pub const prerendered: Rendering = .{ .prerender = true };
        /// Rendered for every request, never pre-rendered.
        pub const request: Rendering = .{ .dynamic = true };
        /// Rendered for every request and streamed.
        pub const streamed: Rendering = .{ .dynamic = true, .stream = true };
    };

    /// How links into this page are followed. Set it on a page, or on a layout to
    /// apply it to every page below that layout; the nearest setting wins.
    pub const Navigation = union(enum) {
        /// Plain browser navigation; nothing is injected.
        native,
        /// Full page loads, sped up with Speculation Rules.
        speculative: Speculative,
        /// Swap only the content below the deepest layout both pages share; layouts
        /// and their islands stay mounted. Links are prefetched by the client router.
        /// Pages without a layout load in full, as `.speculative`.
        segment,

        /// Speculation Rules actions, named as in the spec; null turns one off.
        pub const Speculative = struct {
            /// Links to paths (`/about`), except API routes and `[data-reload]` links.
            prefetch: ?Rule = .{ .eagerness = .moderate },
            /// Links to pre-rendered pages.
            prerender: ?Rule = .{ .eagerness = .conservative },

            pub const Rule = struct {
                eagerness: Eagerness,
            };
            pub const Eagerness = enum { immediate, eager, moderate, conservative };
        };
    };

    /// Inherits from the nearest layout when null.
    rendering: ?Rendering = null,
    /// Inherits from the nearest layout when null, else `.native`.
    navigation: ?Navigation = null,
    /// Inherits from the nearest layout when null, unless `rendering` is dynamic.
    caching: ?zx.attr.Caching = null,
    methods: []const Method = &.{.GET},
    static: ?Static.Fn = null,
};
