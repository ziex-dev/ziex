/// Server side of a WebSocket: `route.socket` in `route.zig`, where it is upgraded.
/// The `Socket*` handlers get it wrapped as `zx.Route.Socket`. Outbound connections use `zx.websocket.Client`.
///
/// ```zig
/// pub fn GET(route: zx.Route) !void {
///     try route.socket.upgrade({});
/// }
///
/// pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
///     try socket.send(message);
/// }
/// ```
const Conn = @This();

const std = @import("std");
const Transport = @import("../http/Transport.zig");
const Message = @import("Client.zig").Message;

transport: Transport = .{},
// False until a backend attaches; every call is then a no-op.
attached: bool = false,

pub const Options = struct {
    /// When true, `publish` also sends the message to the sender.
    publish_to_self: bool = false,
};

/// Completes the upgrade. `data` is copied and handed to the `Socket*`
/// handlers as their last parameter.
pub fn upgrade(conn: Conn, data: anytype) !void {
    if (!conn.attached) return;
    if (@TypeOf(data) == void) {
        try conn.transport.wsUpgrade(null);
    } else {
        try conn.transport.wsUpgrade(std.mem.asBytes(&data));
    }
}

/// Sends a text or binary message to the client.
///
/// ```zig
/// try socket.send(.{ .text = "Hello!" });
/// ```
pub fn send(conn: Conn, message: Message) !void {
    if (!conn.attached) return;
    try conn.transport.wsSend(message);
}

pub fn read(conn: Conn) ?Message {
    if (!conn.attached) return null;
    return conn.transport.wsRead();
}

pub fn close(conn: Conn) void {
    if (!conn.attached) return;
    conn.transport.wsClose(1000);
}

pub fn isUpgraded(conn: Conn) bool {
    return conn.attached;
}

/// Subscribes to `topic`; many sockets can share one.
///
/// ```zig
/// socket.subscribe("chat-room");
/// ```
pub fn subscribe(conn: Conn, topic: []const u8) void {
    if (!conn.attached) return;
    conn.transport.wsSubscribe(topic);
}

pub fn unsubscribe(conn: Conn, topic: []const u8) void {
    if (!conn.attached) return;
    conn.transport.wsUnsubscribe(topic);
}

/// Sends `message` to every subscriber of `topic` except this socket (see
/// `Options.publish_to_self`). Returns how many sockets it was sent to.
///
/// ```zig
/// const sent = socket.publish("chat-room", "Hello everyone!");
/// ```
pub fn publish(conn: Conn, topic: []const u8, message: []const u8) usize {
    if (!conn.attached) return 0;
    return conn.transport.wsPublish(topic, message);
}

pub fn isSubscribed(conn: Conn, topic: []const u8) bool {
    if (!conn.attached) return false;
    return conn.transport.wsIsSubscribed(topic);
}

/// ```zig
/// socket.configure(.{ .publish_to_self = true });
/// ```
pub fn configure(conn: Conn, options: Options) void {
    if (!conn.attached) return;
    conn.transport.wsSetPublishToSelf(options.publish_to_self);
}
