const std = @import("std");
const zx = @import("../../../root.zig");
const builtin = @import("builtin");

const host = @import("../../wasm/imports.zig");

const zx_ext = struct {
    extern "__zx" fn log(level: u8, ptr: [*]const u8, len: usize) void;
};

pub const ws = struct {
    pub fn upgrade() void {
        if (zx.platform.isWasm()) _ = host.call(.ws_upgrade, .{});
    }

    /// The socket of the request being served, which has no id of its own yet.
    pub const current: u32 = 0;

    /// False when the host doesn't deliver events to `__zx_ws_event`: read with `recv` instead.
    pub fn accept(data: []const u8) bool {
        return zx.platform.isWasm() and host.call(.ws_accept, .{data}) > 0;
    }

    fn call(id: u32, op: host.Op, args: anytype) i32 {
        if (!zx.platform.isWasm()) return 0;
        _ = host.call(.ws_select, .{id});
        return host.call(op, args);
    }

    pub fn write(id: u32, data: []const u8, binary: bool) void {
        _ = call(id, .ws_write, .{ data, binary });
    }

    pub fn close(id: u32, code: u16, reason: []const u8) void {
        _ = call(id, .ws_close, .{ code, reason });
    }

    // Null once the socket is closed.
    pub fn recv(buf: []u8) ?usize {
        if (!zx.platform.isWasm()) return null;
        const n = host.wait(.ws_recv, .{buf});
        return if (n < 0) null else @intCast(n);
    }

    pub fn subscribe(id: u32, topic: []const u8) void {
        _ = call(id, .ws_subscribe, .{topic});
    }

    pub fn unsubscribe(id: u32, topic: []const u8) void {
        _ = call(id, .ws_unsubscribe, .{topic});
    }

    pub fn publish(id: u32, topic: []const u8, data: []const u8) usize {
        return @intCast(@max(0, call(id, .ws_publish, .{ topic, data })));
    }

    // From any handler, to the sockets upgraded at `path` (on Cloudflare, the
    // Durable Object that holds them). May suspend while the host delivers it.
    pub fn broadcast(path: []const u8, topic: []const u8, data: []const u8) usize {
        return if (zx.platform.isWasm()) @intCast(@max(0, host.wait(.ws_broadcast, .{ path, topic, data }))) else 0;
    }

    pub fn isSubscribed(id: u32, topic: []const u8) bool {
        return call(id, .ws_is_subscribed, .{topic}) > 0;
    }

    pub fn setPublishToSelf(id: u32, value: bool) void {
        _ = call(id, .ws_set_publish_to_self, .{value});
    }
};

pub const http = struct {
    // meta: {"streaming":bool,"headers":[[name,value],...]}
    pub fn commit(status: u16, meta: []const u8) void {
        if (zx.platform.isWasm()) _ = host.call(.http_commit, .{ status, meta });
    }

    pub fn write(bytes: []const u8) void {
        if (zx.platform.isWasm() and bytes.len > 0) _ = host.call(.http_write, .{bytes});
    }

    pub fn end() void {
        if (zx.platform.isWasm()) _ = host.call(.http_end, .{});
    }
};

/// The request being served. Results are owned: release them with `imports.free`.
pub const req = struct {
    /// NUL-terminated method, pathname, search and url, then a name and a value per header.
    pub fn head() ![]u8 {
        return take(.req_head);
    }

    pub fn body() ![]u8 {
        return take(.req_body);
    }

    fn take(op: host.Op) ![]u8 {
        var out: [*]u8 = undefined;
        const n = host.call(op, .{&out});
        if (n == host.unsupported) return error.OutdatedHost;
        if (n < 0) return error.OutOfMemory;
        return if (n == 0) &.{} else host.owned(out, n);
    }
};

pub const sys = struct {
    /// Whether the host keeps this instance for more requests, through `park`.
    pub fn reuse() bool {
        return zx.platform.isWasm() and host.call(.sys_reuse, .{}) > 0;
    }

    // Never resumes; the host then serves requests via `__zx_serve`.
    pub fn park() void {
        if (zx.platform.isWasm()) _ = host.wait(.sys_park, .{});
    }
};

pub fn log(level: std.log.Level, message: []const u8) void {
    if (!zx.platform.isWasm()) return;
    const code: u8 = switch (level) {
        .err => 0,
        .warn => 1,
        .info => 2,
        .debug => 3,
    };
    zx_ext.log(code, message.ptr, message.len);
}
