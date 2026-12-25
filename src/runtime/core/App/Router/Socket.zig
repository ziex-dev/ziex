/// A WebSocket connection, as passed to the `Socket*` handlers in `route.zig`:
///
/// ```zig
/// pub fn GET(route: zx.Route) !void {
///     try route.socket.upgrade(User{ .id = 1 });
/// }
///
/// pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message, user: User) !void {
///     try socket.send(message);
/// }
/// ```
///
/// The last parameter is a copy of the value given to `upgrade`; leave it out if unused.
/// `SocketOpen` and `SocketClose` take the same parameters without `message`.
const Socket = @This();

const std = @import("std");
const websocket = @import("../../websocket.zig");

pub const Message = websocket.Message;
pub const Options = websocket.Socket.Options;

conn: websocket.Socket,
// Lives as long as the app.
allocator: std.mem.Allocator,
// Freed when the handler returns.
arena: std.mem.Allocator,
io: std.Io,

pub fn send(socket: Socket, message: Message) !void {
    return socket.conn.send(message);
}

pub fn read(socket: Socket) ?Message {
    return socket.conn.read();
}

pub fn close(socket: Socket) void {
    socket.conn.close();
}

pub fn subscribe(socket: Socket, topic: []const u8) void {
    socket.conn.subscribe(topic);
}

pub fn unsubscribe(socket: Socket, topic: []const u8) void {
    socket.conn.unsubscribe(topic);
}

// Reaches every subscriber but this socket, unless `publish_to_self` is set. Returns how many.
pub fn publish(socket: Socket, topic: []const u8, message: []const u8) usize {
    return socket.conn.publish(topic, message);
}

pub fn isSubscribed(socket: Socket, topic: []const u8) bool {
    return socket.conn.isSubscribed(topic);
}

pub fn configure(socket: Socket, options: Options) void {
    socket.conn.configure(options);
}
