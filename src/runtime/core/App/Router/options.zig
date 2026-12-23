const std = @import("std");
const zx = @import("../../../../root.zig");

const Client = @import("../../../client/Client.zig");
const Edge = @import("../Server/Wasm.zig");
comptime {
    _ = @import("../../../wasm/exports.zig");
}

const attr = @import("../../../../attributes.zig").builtin;

pub const StaticParam = struct {
    key: []const u8,
    value: []const u8,
};

pub const StaticParams = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList([]const StaticParam) = .empty,

    /// Add one parameter combination to pre-render. Pass an anonymous struct
    /// whose fields name the dynamic segments:
    /// ```zig
    /// try ctx.params.add(.{ .slug = "hello-world" });
    /// try ctx.params.add(.{ .category = "zig", .slug = "intro" });
    /// ```
    pub fn add(self: *StaticParams, params: anytype) !void {
        const T = @TypeOf(params);
        const field_names = @typeInfo(T).@"struct".field_names;
        const set = try self.allocator.alloc(StaticParam, field_names.len);
        inline for (field_names, 0..) |field_name, i| {
            set[i] = .{ .key = field_name, .value = @field(params, field_name) };
        }
        try self.entries.append(self.allocator, set);
    }

    /// Add a raw key/value parameter set. Use this when segment names are not
    /// known at comptime; otherwise prefer `add`.
    pub fn addRaw(self: *StaticParams, set: []const StaticParam) !void {
        try self.entries.append(self.allocator, set);
    }
};

/// Context passed to a page or route's `static` function during `zx build --static` or `zx build --prerender`.
/// Use `ctx.params.add(...)` to declare which dynamic parameter combinations
/// should be pre-rendered to static HTML.
///
/// ```zig
/// pub const options = zx.Page.Options{
///     .static = staticParams,
/// };
///
/// fn staticParams(ctx: *zx.Static) !void {
///     try ctx.params.add(.{ .slug = "hello-world" });
///     try ctx.params.add(.{ .slug = "intro" });
/// }
/// ```
pub const Static = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    params: StaticParams,

    pub fn init(arena: std.mem.Allocator, io: std.Io) Static {
        return .{ .arena = arena, .io = io, .params = .{ .allocator = arena } };
    }
};

/// A `static` function: receives a `Static` and declares the dynamic
/// parameter combinations to pre-render via `ctx.params.add(...)`.
pub const StaticFn = *const fn (ctx: *Static) anyerror!void;

pub const Page = struct {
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
        /// Stream HTML, flushing async components as they resolve. Pages only.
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
            /// Same-origin links, except API routes and `[data-reload]` links.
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
    caching: ?attr.Caching = null,
    methods: []const Method = &.{.GET},
    static: ?StaticFn = null,
};

pub const Layout = struct {
    /// Default for every page below this layout.
    rendering: ?Page.Rendering = null,
    /// Default for every page below this layout.
    navigation: ?Page.Navigation = null,
    caching: ?attr.Caching = null,
};
pub const Route = struct {
    /// Only `prerender` and `dynamic` apply; not inherited from layouts.
    rendering: ?Page.Rendering = null,
    caching: ?attr.Caching = null,
    static: ?StaticFn = null,
};

/// Default std_options for zx apps.
/// Re-export this in your main.zig:
/// ```zig
/// pub const std_options = zx.std_options;
/// ```
pub const std_options: std.Options = .{
    .logFn = switch (zx.platform.os) {
        .freestanding => if (zx.platform.isWasm()) Client.logFn else std.log.defaultLog,
        .wasi => Edge.logFn,
        else => std.log.defaultLog,
    },
    .log_scope_levels = &.{
        .{ .scope = .websocket, .level = .warn },
    },
    // Only the segfault handler runs on it, and it costs every thread 256 KiB resident.
    .signal_stack_size = if (std.debug.default_enable_segfault_handler) 1 << 18 else null,
};
