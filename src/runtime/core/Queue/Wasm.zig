const Wasm = @This();

const std = @import("std");
const zx = @import("../../../root.zig");
const Queue = @import("../Queue.zig");
const host = @import("../../wasm/imports.zig");

const Io = std.Io;

gpa: std.mem.Allocator,
// The Cloudflare queue to send to, unless the queue file's `options` name one.
binding: []const u8,

pub const driver: Queue.Driver = .{ .scheme = "binding", .open = &open };

// Without a `QUEUE_URL`: sends only for the queue files that name a binding.
pub const unbound: Queue = .{ .vtable = &vtable };

const vtable: Queue.VTable = .{ .send = &send, .close = &close };
const max_delay_seconds = 24 * 60 * 60;

// `binding://<name>`
fn open(gpa: std.mem.Allocator, _: Io, uri: std.Uri) !Queue {
    const binding = try zx.Db.Wasm.bindingName(gpa, uri);
    errdefer gpa.free(binding);
    const w = try gpa.create(Wasm);
    w.* = .{ .gpa = gpa, .binding = binding };
    return .{ .userdata = w, .vtable = &vtable };
}

fn close(userdata: ?*anyopaque) void {
    const w: *Wasm = @ptrCast(@alignCast(userdata orelse return));
    w.gpa.free(w.binding);
    w.gpa.destroy(w);
}

fn send(userdata: ?*anyopaque, _: Io, message: Queue.Message) Queue.Error!void {
    if (comptime !zx.platform.isWasmServer()) return error.Unavailable;
    const w: ?*Wasm = @ptrCast(@alignCast(userdata));
    const binding = message.binding orelse (w orelse return error.Unavailable).binding;
    const gpa = zx.allocator;

    const args = try encodeArgs(gpa, message);
    defer gpa.free(args);
    var out: [*]u8 = undefined;
    const n = host.wait(.env_call, .{ binding, "send", args, &out });
    if (n == host.missing or n == host.unsupported) return error.Unavailable;
    if (n < 0) return error.SendFailed;
    host.free(host.owned(out, n));
}

// `send(body, options)`. The body goes as text: as JSON, large integers would lose digits.
pub fn encodeArgs(gpa: std.mem.Allocator, message: Queue.Message) Queue.Error![]u8 {
    const seconds = std.math.divCeil(i96, @max(message.delay.nanoseconds, 0), std.time.ns_per_s) catch unreachable;
    if (seconds > max_delay_seconds) return error.DelayTooLong;
    return std.json.Stringify.valueAlloc(gpa, .{
        message.body,
        .{ .contentType = "text", .delaySeconds = if (seconds > 0) @as(?u32, @intCast(seconds)) else null },
    }, .{ .emit_null_optional_fields = false });
}
