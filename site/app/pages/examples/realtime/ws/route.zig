pub fn GET(route: zx.Route) !void {
    const uname = route.request.cookies.get("username") orelse "";
    if (uname.len == 0) {
        route.response.setStatus(.bad_request);
        return route.response.text("Missing username cookie");
    }

    // Copy username into fixed-size buffer so it's embedded in the struct bytes
    var data = SocketData{};
    const len = @min(uname.len, data.buf.len);
    @memcpy(data.buf[0..len], uname[0..len]);
    data.len = len;

    try route.socket.upgrade(data);
}

pub fn SocketOpen(ctx: zx.SocketOpen(SocketData)) !void {
    ctx.socket.configure(.{ .publish_to_self = true });
    ctx.socket.subscribe(chat_topic);

    _ = ctx.socket.publish(chat_topic, try ctx.arena.print(
        "system: {s} joined the chat",
        .{ctx.data.username()},
    ));
}

pub fn Socket(ctx: zx.SocketMessage(SocketData)) !void {
    const raw = ctx.message.bytes();

    // Live typing drafts.
    // Client: `typing:0` clears; `typing:1:` + draft publishes the pending text.
    if (std.mem.eql(u8, raw, "typing:0") or std.mem.startsWith(u8, raw, "typing:1:")) {
        const draft: []const u8 = if (std.mem.eql(u8, raw, "typing:0"))
            ""
        else
            raw["typing:1:".len..];
        _ = ctx.socket.publish(chat_topic, try ctx.arena.print(
            "typing:{s}:{s}",
            .{ ctx.data.username(), draft },
        ));
        return;
    }

    const formatted = try ctx.arena.print(
        "{s}: {s}",
        .{ ctx.data.username(), raw },
    );

    _ = ctx.socket.publish(chat_topic, formatted);
}

pub fn SocketClose(ctx: zx.SocketClose(SocketData)) void {
    const msg = ctx.arena.print(
        "system: {s} left the chat",
        .{ctx.data.username()},
    ) catch return;
    _ = ctx.socket.publish(chat_topic, msg);
}

const chat_topic = "chat-room";

/// Socket data with fixed-size buffer so username bytes are embedded in struct
const SocketData = struct {
    buf: [32]u8 = @splat(0),
    len: usize = 0,

    pub fn username(self: *const SocketData) []const u8 {
        return self.buf[0..self.len];
    }
};

const std = @import("std");
const zx = @import("zx");
