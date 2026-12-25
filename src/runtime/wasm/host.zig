const std = @import("std");
const zx = @import("../../root.zig");

const is_client = zx.platform.isClient();

const fetch = @import("../client/fetch.zig");
const websocket = @import("../client/websocket.zig");
const Client = @import("../client/Client.zig");
const Web = @import("../core/io/Web.zig");

// Must match CallbackType_* in `pkg/ziex/src/runtime/constants.ts`.
pub const Message = enum(u8) {
    /// id: vnode, a: `delegation.Event`, b: JS event handle.
    event = 0,
    fetch_success = 1,
    fetch_error = 2,
    ws_open = 3,
    ws_message = 4,
    ws_error = 5,
    ws_close = 6,
    /// id: an `io.Web.concurrent` task to run.
    task = 7,
};

// JS passes empty payloads as (0, 0) and `@ptrFromInt(0)` panics.
fn hostBytes(addr: u64, len: usize) []const u8 {
    if (len == 0) return &.{};
    const ptr: [*]const u8 = @ptrFromInt(@as(usize, @truncate(addr)));
    return ptr[0..len];
}

/// Host-to-guest callback (`__zx_cb`); a, b and c depend on `msg`.
pub fn callback(msg: Message, id: u64, a: u64, b: u64, c: u64) callconv(.c) void {
    switch (msg) {
        .fetch_success, .fetch_error => {
            fetch.onFetchComplete(id, a, hostBytes(b, @truncate(c)), msg == .fetch_error);
        },
        .task => Web.runTask(id),
        // Browser-only callbacks.
        else => if (comptime is_client) clientCallback(msg, id, a, b, c),
    }
}

fn clientCallback(msg: Message, id: u64, a: u64, b: u64, c: u64) void {
    switch (msg) {
        .event => if (comptime zx.platform.hasDom()) {
            Client.dispatchEvent(id, @fromBackingInt(@as(u8, @truncate(a))), @truncate(b));
        },
        .ws_open => websocket.onOpen(id, hostBytes(a, @truncate(b))),
        .ws_message => websocket.onMessage(id, hostBytes(a, @truncate(b)), c != 0),
        .ws_error => websocket.onError(id, hostBytes(a, @truncate(b))),
        // c: reason length (low 32 bits) | wasClean (high bits).
        .ws_close => websocket.onClose(id, @truncate(a), hostBytes(b, @truncate(c)), c >> 32 != 0),
        .fetch_success, .fetch_error, .task => unreachable,
    }
}
