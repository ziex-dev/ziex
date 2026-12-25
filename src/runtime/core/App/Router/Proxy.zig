/// Proxies run as an onion, root first:
///
///     pub fn Proxy(proxy: *zx.Proxy) !void {
///         // before: runs ahead of child proxies and the handler
///         proxy.next(); // runs the rest of the chain, handler included
///         // after: the handler has run; status and headers can still change
///     }
///
/// Returning without `next()` continues the chain once the proxy returns;
/// `abort()` stops it and sends the response as it stands. Aborting after
/// `next()` discards a page that has not been rendered yet.
const Proxy = @This();

const std = @import("std");
const zx = @import("../../../../root.zig");

const Request = @import("../../http/Request.zig");
const Response = @import("../../http/Response.zig");

const Allocator = zx.Allocator;

request: Request,
response: Response,
allocator: Allocator,
arena: Allocator,
io: std.Io,
// Where spans for this request go: `ctx.trace.start(...)`, `zx.db.traced(ctx.trace)`.
trace: zx.Telemetry.Trace = .none,

// Proxy chain control, managed by the router.
chain: ChainState = .{},

pub const Handler = *const fn (ctx: *Proxy) anyerror!void;

pub const ChainState = struct {
    aborted: bool = false,
    state: ?*const anyopaque = null,
    runner: ?*Chain = null,
};

pub fn init(request: Request, response: Response, allocator: Allocator, arena: Allocator, io: std.Io) Proxy {
    return .{ .request = request, .response = response, .allocator = allocator, .arena = arena, .io = io, .trace = request.trace orelse zx.telemetry.trace(io) };
}

pub fn state(self: *Proxy, value: anytype) void {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .optional) {
        if (value) |v| self.state(v) else self.chain.state = null;
        return;
    }
    const ptr = self.arena.create(T) catch return;
    ptr.* = value;
    self.chain.state = @ptrCast(ptr);
}

pub fn abort(self: *Proxy) void {
    self.chain.aborted = true;
}

// Runs the remaining proxies and the handler now; later calls do nothing.
pub fn next(self: *Proxy) void {
    const chain = self.chain.runner orelse return;
    chain.run(self);
}

pub fn isAborted(self: *const Proxy) bool {
    return self.chain.aborted;
}

pub const Chain = struct {
    handlers: []const Handler,
    terminal: Terminal,
    index: usize = 0,
    // The terminal has run.
    done: bool = false,
    // First error a proxy returned; stops the chain.
    err: ?anyerror = null,

    pub const Terminal = struct {
        userdata: *anyopaque,
        call: *const fn (userdata: *anyopaque, ctx: *Proxy) void,
    };

    pub fn run(self: *Chain, ctx: *Proxy) void {
        while (self.index < self.handlers.len) {
            if (self.halted(ctx)) return;
            const handler = self.handlers[self.index];
            self.index += 1;
            handler(ctx) catch |e| {
                if (self.err == null) self.err = e;
                return;
            };
            // The handler called next(), so the rest has already run.
            if (self.done) return;
        }
        if (self.done or self.halted(ctx)) return;
        self.done = true;
        self.terminal.call(self.terminal.userdata, ctx);
    }

    fn halted(self: *const Chain, ctx: *const Proxy) bool {
        return ctx.chain.aborted or self.err != null;
    }
};
