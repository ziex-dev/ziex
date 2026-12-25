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
const Socket = @This();

const std = @import("std");
const Transport = @import("../http/Transport.zig");
const websocket = @import("../websocket.zig");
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
pub fn upgrade(socket: Socket, data: anytype) !void {
    if (!socket.attached) return;
    if (@TypeOf(data) == void) {
        try socket.transport.wsUpgrade(null);
    } else {
        try socket.transport.wsUpgrade(std.mem.asBytes(&data));
    }
}

/// Sends a text or binary message to the client.
///
/// ```zig
/// try socket.send(.{ .text = "Hello!" });
/// ```
pub fn send(socket: Socket, message: Message) !void {
    if (!socket.attached) return;
    try socket.transport.wsSend(message);
}

/// Returns whether `message` was a `zx.websocket.ping`, which handlers don't get.
pub fn answerPing(socket: Socket, message: Message) bool {
    if (message != .text or !std.mem.eql(u8, message.text, websocket.ping)) return false;
    socket.send(.{ .text = websocket.pong }) catch {};
    return true;
}

pub fn read(socket: Socket) ?Message {
    if (!socket.attached) return null;
    return socket.transport.wsRead();
}

pub fn close(socket: Socket) void {
    if (!socket.attached) return;
    socket.transport.wsClose(1000);
}

pub fn isUpgraded(socket: Socket) bool {
    return socket.attached;
}

/// Subscribes to `topic`; many sockets can share one.
///
/// ```zig
/// socket.subscribe("chat-room");
/// ```
pub fn subscribe(socket: Socket, topic: []const u8) void {
    if (!socket.attached) return;
    socket.transport.wsSubscribe(topic);
}

pub fn unsubscribe(socket: Socket, topic: []const u8) void {
    if (!socket.attached) return;
    socket.transport.wsUnsubscribe(topic);
}

/// Sends `message` to every subscriber of `topic` except this socket (see
/// `Options.publish_to_self`). Returns how many sockets it was sent to.
///
/// ```zig
/// const sent = socket.publish("chat-room", "Hello everyone!");
/// ```
pub fn publish(socket: Socket, topic: []const u8, message: []const u8) usize {
    if (!socket.attached) return 0;
    return socket.transport.wsPublish(topic, message);
}

pub fn isSubscribed(socket: Socket, topic: []const u8) bool {
    if (!socket.attached) return false;
    return socket.transport.wsIsSubscribed(topic);
}

/// ```zig
/// socket.configure(.{ .publish_to_self = true });
/// ```
pub fn configure(socket: Socket, options: Options) void {
    if (!socket.attached) return;
    socket.transport.wsSetPublishToSelf(options.publish_to_self);
}
