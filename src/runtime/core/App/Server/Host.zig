/// Where a WASI server's response goes. With `.bindings` (the WASI default), through the `__zx`
/// `http_*` host ops. With `app.server.transport = .stdio`, to stdout as HTTP/1.1 (status
/// line, headers, body until exit), so any WASI runtime can host it.
const Host = @This();

const std = @import("std");
const ext = @import("../../../server/wasm/extern.zig");
const Conn = @import("../../http/Conn.zig");
const zx_io = @import("../../io.zig");

/// Plain WASI: no `__zx` imports; request in argv/stdin, response on stdout, data in the preopened dir.
pub const stdio = @import("../../../wasm/imports.zig").stdio;

buf: [4096]u8 = undefined,
writer: std.Io.Writer = undefined,

pub fn init(self: *Host) void {
    self.writer = .{
        .buffer = &self.buf,
        .vtable = &vtable,
    };
}

const vtable: std.Io.Writer.VTable = .{
    .drain = drain,
    .flush = flush,
};

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    try flush(w);
    for (data[0 .. data.len - 1]) |slice| try write(slice);
    const pattern = data[data.len - 1];
    for (0..splat) |_| try write(pattern);
    return std.Io.Writer.countSplat(data, splat);
}

fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try write(w.buffer[0..w.end]);
    w.end = 0;
}

fn write(bytes: []const u8) std.Io.Writer.Error!void {
    if (comptime stdio) {
        if (bytes.len > 0) std.Io.File.stdout().writeStreamingAll(zx_io.default(), bytes) catch return error.WriteFailed;
    } else ext.http.write(bytes);
}

pub fn commit(allocator: std.mem.Allocator, conn: *Conn, streaming: bool) !void {
    conn.defaultCacheControl();
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    if (comptime stdio) {
        try writeHead(&aw.writer, conn);
        try write(aw.written());
        return;
    }
    try writeMetaJson(&aw.writer, conn, streaming);
    ext.http.commit(conn.status, aw.written());
}

pub fn end() void {
    if (comptime !stdio) ext.http.end();
}

fn writeHead(writer: *std.Io.Writer, conn: *const Conn) !void {
    const status: std.http.Status = @fromBackingInt(@intCast(conn.status));
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{ conn.status, status.phrase() orelse "" });
    for (conn.resp_headers.items) |entry| try writer.print("{s}: {s}\r\n", .{ entry.name, entry.value });
    try writer.writeAll("\r\n");
}

fn writeMetaJson(writer: *std.Io.Writer, conn: *const Conn, streaming: bool) !void {
    try writer.writeAll("{\"streaming\":");
    try writer.writeAll(if (streaming) "true" else "false");
    try writer.writeAll(",\"headers\":[");
    for (conn.resp_headers.items, 0..) |entry, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("[");
        try writeJsonString(writer, entry.name);
        try writer.writeAll(",");
        try writeJsonString(writer, entry.value);
        try writer.writeAll("]");
    }
    try writer.writeAll("]}");
}

fn writeJsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try std.json.Stringify.encodeJsonString(value, .{}, writer);
}
