pub fn GET(route: zx.Route) !void {
    const uname = route.request.cookies.get("username") orelse "";
    if (uname.len == 0) {
        route.response.setStatus(.bad_request);
        return route.response.text("Missing username cookie");
    }

    // Copy username into fixed-size buffer so it's embedded in the struct bytes
    var user = User{};
    const len = @min(uname.len, user.buf.len);
    @memcpy(user.buf[0..len], uname[0..len]);
    user.len = len;

    try route.socket.upgrade(user);
}

pub fn SocketOpen(socket: zx.Route.Socket, user: User) !void {
    socket.configure(.{ .publish_to_self = true });
    socket.subscribe(chat_topic);

    _ = socket.publish(chat_topic, try socket.arena.print(
        "system: {s} joined the chat",
        .{user.name()},
    ));
}

pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message, user: User) !void {
    const raw = message.bytes();

    // Live typing drafts.
    // Client: `typing:0` clears; `typing:1:` + draft publishes the pending text.
    if (std.mem.eql(u8, raw, "typing:0") or std.mem.startsWith(u8, raw, "typing:1:")) {
        const draft: []const u8 = if (std.mem.eql(u8, raw, "typing:0"))
            ""
        else
            raw["typing:1:".len..];
        _ = socket.publish(chat_topic, try socket.arena.print(
            "typing:{s}:{s}",
            .{ user.name(), draft },
        ));
        return;
    }

    const formatted = try socket.arena.print(
        "{s}: {s}",
        .{ user.name(), raw },
    );

    _ = socket.publish(chat_topic, formatted);
}

pub fn SocketClose(socket: zx.Route.Socket, user: User) void {
    const msg = socket.arena.print(
        "system: {s} left the chat",
        .{user.name()},
    ) catch return;
    _ = socket.publish(chat_topic, msg);
}

const chat_topic = "chat-room";

// Fixed-size buffer: `upgrade` copies the struct, not what it points to.
const User = struct {
    buf: [32]u8 = @splat(0),
    len: usize = 0,

    pub fn name(self: *const User) []const u8 {
        return self.buf[0..self.len];
    }
};

const std = @import("std");
const zx = @import("zx");
