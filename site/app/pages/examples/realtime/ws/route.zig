pub fn GET(ctx: zx.RouteContext) !void {
    const uname = ctx.request.cookies.get("username") orelse "";
    if (uname.len == 0) {
        ctx.response.setStatus(.bad_request);
        return ctx.response.text("Missing username cookie");
    }

    // Copy username into fixed-size buffer so it's embedded in the struct bytes
    var data = SocketData{};
    const len = @min(uname.len, data.buf.len);
    @memcpy(data.buf[0..len], uname[0..len]);
    data.len = len;

    try ctx.socket.upgrade(data);
}

pub fn SocketOpen(ctx: zx.SocketOpenCtx(SocketData)) !void {
    ctx.socket.configure(.{ .publish_to_self = true });
    ctx.socket.subscribe(CHAT_TOPIC);

    _ = ctx.socket.publish(CHAT_TOPIC, try ctx.fmt(
        "system: {s} joined the chat",
        .{ctx.data.username()},
    ));
}

pub fn Socket(ctx: zx.SocketCtx(SocketData)) !void {
    const raw = ctx.message.bytes();

    // Live typing drafts.
    // Client: `typing:0` clears; `typing:1:` + draft publishes the pending text.
    if (std.mem.eql(u8, raw, "typing:0") or std.mem.startsWith(u8, raw, "typing:1:")) {
        const draft: []const u8 = if (std.mem.eql(u8, raw, "typing:0"))
            ""
        else
            raw["typing:1:".len..];
        _ = ctx.socket.publish(CHAT_TOPIC, try ctx.fmt(
            "typing:{s}:{s}",
            .{ ctx.data.username(), draft },
        ));
        return;
    }

    const formatted = try ctx.fmt(
        "{s}: {s}",
        .{ ctx.data.username(), raw },
    );

    _ = ctx.socket.publish(CHAT_TOPIC, formatted);
}

pub fn SocketClose(ctx: zx.SocketCloseCtx(SocketData)) void {
    const msg = ctx.fmt(
        "system: {s} left the chat",
        .{ctx.data.username()},
    ) catch return;
    _ = ctx.socket.publish(CHAT_TOPIC, msg);
}

const CHAT_TOPIC = "chat-room";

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
