//! Every wasm export, except a worker's (`Worker.serve`, generic over its module).
const std = @import("std");
const zx = @import("../../root.zig");
const builtin = @import("builtin");

const host = @import("host.zig");
const imports = @import("imports.zig");
const js = @import("../client/js.zig");
const Client = @import("../client/Client.zig");
const Web = @import("../core/io/Web.zig");
const App = @import("../core/App.zig");
const WasmServer = @import("../core/App/Server/Wasm.zig");

fn alloc(size: usize) callconv(.c) ?[*]u8 {
    if (size == 0) return null;
    const ptr = imports.allocator.alloc(u8, size) catch return null;
    return ptr.ptr;
}

fn free(ptr: [*]u8, size: usize) callconv(.c) void {
    if (size == 0) return;
    imports.allocator.free(ptr[0..size]);
}

fn detectLeaks() callconv(.c) usize {
    return App.detectLeaks();
}

comptime {
    if (zx.platform.isWasm()) {
        @export(&alloc, .{ .name = "__zx_alloc" });
        @export(&free, .{ .name = "__zx_free" });
        @export(&host.callback, .{ .name = "__zx_cb" });
    }
    if (zx.platform.isClient()) {
        @export(&js.Callback.dispatch, .{ .name = "__zx_js_cb" });
        if (Web.has_fs) @export(&Web.fs_marker, .{ .name = "__zx_fs" });
        if (builtin.optimize == .debug) @export(&detectLeaks, .{ .name = "__zx_detect_leaks" });
    }
    if (zx.platform.hasDom()) {
        @export(&Client.main, .{ .name = "__zx_main" });
        @export(&Client.sync, .{ .name = "__zx_sync" });
    }
    if (imports.bindings) {
        @export(&WasmServer.serveCurrent, .{ .name = "__zx_serve" });
        @export(&WasmServer.socketEvent, .{ .name = "__zx_ws_event" });
        @export(&WasmServer.runJob, .{ .name = "__zx_job" });
    }
}
