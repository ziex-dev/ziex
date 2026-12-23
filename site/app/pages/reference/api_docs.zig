// Docs tables built from the framework's own types, so they can't drift from the code.
// Every public field needs a description; a missing or stale one is a compile error.

pub const Field = struct {
    name: []const u8,
    type_name: []const u8,
    default: ?[]const u8 = null,
    doc: []const u8,
};

// Shared descriptions; `overrides` in `fields` wins where a field means something else.
const common = .{
    .request = "Incoming request: headers, cookies, query, route params, and body.",
    .response = "Outgoing response: status, headers, cookies, and body.",
    .allocator = "App-lifetime allocator. Nothing is freed for you; prefer `arena` unless the memory must outlive the request.",
    .arena = "Request-scoped allocator, freed after the response is sent. Use it for most allocations.",
    .io = "The app's `std.Io`, for files, networking, sleeping, and timers.",
    .trace = "Where this request's telemetry spans go: `ctx.trace.start(\"name\", .internal)` for your own spans, `zx.db.traced(ctx.trace)` to record queries under the request.",
    .data = "Request-scoped key/value store (`ctx.data.set` / `ctx.data.get`). Pages run first, so they can set values such as the title for layouts to read.",
    .socket = "WebSocket handle: `upgrade`, `send`, `subscribe`, `unsubscribe`, `publish`.",
    .rendering = "How the route renders: `.prerendered`, `.request`, `.streamed`, or individual fields. Pages inherit it from the nearest layout when null.",
    .caching = "Cache the rendered output, for example `.{ .ttl = .fromSeconds(300) }`. See Caching.",
    .static = "Function that lists the params of a dynamic route to pre-render with `--static` or `--prerender`.",
};

pub const page_context = fields(zx.Page, .{});
pub const route_context = fields(zx.Route, .{});
pub const proxy_context = fields(zx.Proxy, .{
    .chain = "Abort flag, shared state and chain runner. Managed by the router; use `next()`, `abort()` and `state()` instead.",
});
pub const socket_context = fields(zx.SocketMessage(void), .{
    .message = "The received message: `.text` or `.binary`.",
    .data = "The value passed to `ctx.socket.upgrade(data)`. Use `zx.SocketMessage(T)` to type it.",
    .arena = "Allocator freed after this message is handled.",
});

pub const page_options = fields(zx.Page.Options, .{
    .methods = "HTTP methods the page answers. Server actions and events work without `.POST`; add it for forms the page reads itself with `page.request.form()`.",
    .navigation = "How links into the page load: `.native` leaves them to the browser; `.{ .speculative = .{} }` loads full pages sped up with Speculation Rules (`.prefetch` and `.prerender` rules, each with an `eagerness`; null turns one off); `.segment` swaps only the content below the layouts both pages share. Inherits from the nearest layout, else `.native`.",
});
pub const layout_options = fields(zx.Layout.Options, .{
    .rendering = "Default rendering for every page below this layout. A page's own setting wins.",
    .navigation = "Default navigation for every page below this layout. A page's own setting wins.",
});
pub const route_options = fields(zx.Route.Options, .{
    .rendering = "Only `prerender` and `dynamic` apply. Not inherited from layouts.",
});

pub fn fields(comptime T: type, comptime overrides: anytype) []const Field {
    comptime {
        const info = @typeInfo(T).@"struct";
        var out: []const Field = &.{};
        for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
            if (name[0] == '_') continue;
            const doc = if (@hasField(@TypeOf(overrides), name))
                @field(overrides, name)
            else if (@hasField(@TypeOf(common), name))
                @field(common, name)
            else
                @compileError("docs: no description for " ++ @typeName(T) ++ "." ++ name);
            const default: ?[]const u8 = if (attrs.default_value_ptr != null)
                defaultLabel(FieldType, attrs.defaultValue(FieldType).?)
            else
                null;
            out = out ++ [_]Field{.{ .name = name, .type_name = typeLabel(FieldType), .default = default, .doc = doc }};
        }
        for (@typeInfo(@TypeOf(overrides)).@"struct".field_names) |name| {
            if (!@hasField(T, name)) @compileError("docs: " ++ @typeName(T) ++ " has no field '" ++ name ++ "'");
        }
        const frozen = out[0..out.len].*;
        return &frozen;
    }
}

// The name users write for `T`, e.g. `?zx.Page.Options.Rendering` instead of the internal path.
pub fn typeLabel(comptime T: type) []const u8 {
    comptime {
        for (known) |entry| {
            if (entry[0] == T) return entry[1];
        }
        return switch (@typeInfo(T)) {
            .optional => |o| "?" ++ typeLabel(o.child),
            .pointer => |p| switch (p.size) {
                .one => "*" ++ (if (p.attrs.@"const") "const " else "") ++ typeLabel(p.child),
                .slice => "[]" ++ (if (p.attrs.@"const") "const " else "") ++ typeLabel(p.child),
                else => @typeName(T),
            },
            else => @typeName(T),
        };
    }
}

// Stands in for a user's props type.
const Props = struct {};

const known = .{
    .{ Props, "Props" },
    .{ std.mem.Allocator, "std.mem.Allocator" },
    .{ std.Io, "std.Io" },
    .{ zx.Component, "zx.Component" },
    .{ zx.http.Request, "zx.http.Request" },
    .{ zx.http.Response, "zx.http.Response" },
    .{ zx.Page.Store, "zx.Page.Store" },
    .{ zx.websocket.Socket, "zx.websocket.Socket" },
    .{ zx.websocket.Message, "zx.websocket.Message" },
    .{ zx.StaticFn, "zx.StaticFn" },
    .{ zx.Page.Options.Rendering, "zx.Page.Options.Rendering" },
    .{ zx.Page.Options.Method, "zx.Page.Options.Method" },
    .{ zx.attr.Caching, "zx.attr.Caching" },
};

fn defaultLabel(comptime T: type, comptime value: T) []const u8 {
    comptime {
        return switch (@typeInfo(T)) {
            .optional => |o| if (value) |v| defaultLabel(o.child, v) else "null",
            .bool => if (value) "true" else "false",
            .int, .comptime_int => std.fmt.comptimePrint("{d}", .{value}),
            .@"enum" => "." ++ @tagName(value),
            .pointer => |p| if (p.size == .slice) blk: {
                var label: []const u8 = "&.{";
                for (value, 0..) |item, i| label = label ++ (if (i == 0) " " else ", ") ++ defaultLabel(p.child, item);
                break :blk label ++ (if (value.len > 0) " }" else "}");
            } else "…",
            .@"struct" => ".{}",
            else => "…",
        };
    }
}

const std = @import("std");
const zx = @import("zx");
