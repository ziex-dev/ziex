/// Passed to a route handler: `pub fn GET(route: zx.Route) !void`.
const Route = @This();

const std = @import("std");
const zx = @import("../../../../root.zig");

const routing = @import("routing.zig");

const websocket = zx.websocket;
const Allocator = std.mem.Allocator;
const Request = zx.http.Request;
const Response = zx.http.Response;
const Telemetry = zx.Telemetry;
const Page = zx.Page;
const Static = zx.Static;

pub const Socket = @import("Socket.zig");
pub const Schema = @import("schema.zig").Schema;

request: Request,
response: Response,
socket: websocket.Conn = .{},
allocator: Allocator,
arena: Allocator,
io: std.Io,
// Where spans for this request go: `ctx.trace.start(...)`, `zx.db.traced(ctx.trace)`.
trace: Telemetry.Trace = .none,

pub fn init(request: Request, response: Response, allocator: Allocator, io: std.Io) Route {
    return .{
        .request = request,
        .response = response,
        .allocator = allocator,
        .arena = request.arena,
        .io = io,
        .trace = routing.traceOf(request, io),
    };
}

pub const Options = struct {
    /// Not inherited from layouts. With `.streamed`, each `response.write` is sent right away,
    /// as is each flush of `response.writer()`; set the status and headers before the first.
    rendering: ?Page.Options.Rendering = null,
    caching: ?zx.attr.Caching = null,
    static: ?Static.Fn = null,
};
