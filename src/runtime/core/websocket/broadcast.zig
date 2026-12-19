// Publishing from outside a socket: a route, a job, an MCP tool. `ctx.socket.publish`
// only works inside a socket's own handlers, which is where its pub/sub lives.
const std = @import("std");
const zx = @import("../../../root.zig");

/// Sends `message` to every socket subscribed to `topic`, from any server code,
/// and returns how many it reached.
///
/// `path` is the route the sockets were upgraded at, e.g. `/api/live`. Natively
/// every socket shares one hub and it's ignored. On Cloudflare, sockets live in
/// the Durable Object named by that path (see `stateful`), so that's where the
/// message is sent; this waits until it's delivered.
///
/// ```zig
/// _ = zx.websocket.broadcast(route.io, "/chat", "room:1", "{\"t\":\"refresh\"}");
/// ```
pub fn broadcast(io: std.Io, path: []const u8, topic: []const u8, message: []const u8) usize {
    if (comptime zx.platform.role != .server) return 0;
    if (comptime zx.platform.isWasm()) {
        return @import("../../server/wasm/extern.zig").ws.broadcast(path, topic, message);
    }
    return @import("../App/Server/PubSub.zig").publishAll(io, topic, message);
}
