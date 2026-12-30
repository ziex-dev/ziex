/// The body of a route with `.rendering = .streamed`, sent as the handler writes it.
/// Status and headers go out with the first flush; a body never flushed is sent whole.
const Live = @This();

const std = @import("std");
const Conn = @import("Conn.zig");

interface: std.Io.Writer,
conn: *Conn,
backend: Backend,
started: bool = false,

pub const Backend = struct {
    ptr: *anyopaque,
    // Sends the status and headers on `conn`.
    start: *const fn (ptr: *anyopaque, conn: *Conn) anyerror!void,
    send: *const fn (ptr: *anyopaque, bytes: []const u8) anyerror!void,
    end: *const fn (ptr: *anyopaque) anyerror!void,
};

pub fn init(conn: *Conn, backend: Backend, buffer: []u8) Live {
    return .{ .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .conn = conn, .backend = backend };
}

pub fn write(live: *Live, data: []const u8) !void {
    try live.interface.writeAll(data);
    try live.interface.flush();
}

// After the handler. False when nothing was sent yet: the body, if any, is then on `conn`.
pub fn finish(live: *Live) !bool {
    if (live.started) {
        try live.interface.flush();
        try live.backend.end(live.backend.ptr);
        return true;
    }
    live.conn.live = null;
    const body = live.interface.buffered();
    if (body.len > 0) try live.conn.deferred_aw.writer.writeAll(body);
    return false;
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const live: *Live = @alignCast(@fieldParentPtr("interface", w));
    const pattern = data[data.len - 1];
    const count = std.Io.Writer.countSplat(data, splat);
    if (w.end == 0 and count == 0) return 0;
    live.start() catch return error.WriteFailed;
    try live.send(w.buffered());
    w.end = 0;
    for (data[0 .. data.len - 1]) |bytes| try live.send(bytes);
    for (0..splat) |_| try live.send(pattern);
    return count;
}

fn start(live: *Live) !void {
    if (live.started) return;
    // Its length isn't known, whatever the route set.
    const headers = &live.conn.resp_headers;
    var i: usize = 0;
    while (i < headers.items.len) {
        if (std.ascii.eqlIgnoreCase(headers.items[i].name, "Content-Length")) {
            _ = headers.orderedRemove(i);
        } else i += 1;
    }
    live.conn.defaultCacheControl();
    live.started = true;
    try live.backend.start(live.backend.ptr, live.conn);
}

fn send(live: *Live, bytes: []const u8) std.Io.Writer.Error!void {
    if (bytes.len == 0) return;
    live.backend.send(live.backend.ptr, bytes) catch return error.WriteFailed;
}
