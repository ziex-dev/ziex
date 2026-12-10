const Action = @This();

const std = @import("std");
const zx = @import("../../root.zig");

const ext = @import("../wasm/browser.zig");

const Allocator = std.mem.Allocator;

const is_wasm = zx.platform.role == .client;

allocator: Allocator = undefined,
/// The browser's `Io`, like a component's `io: std.Io`.
io: std.Io = if (is_wasm) zx.io.Web.io() else .failing,

// The component instance that fired this action, set by the runtime.
source: Source = .{},

pub const Source = struct {
    /// form entries from: `[k1, v1, k2, v2, ...]`.
    entries: []const []const u8 = &.{},
};

/// Build an Action from a submit event: preventDefault is caller's responsibility.
pub fn fromEvent(event: zx.client.Event, alloc: Allocator) Action {
    if (comptime !is_wasm) return .{ .allocator = alloc };

    return .{
        .allocator = alloc,
        .source = .{ .entries = readFormEntries(alloc, event.source.ref) },
    };
}

fn readFormEntries(alloc: Allocator, event_ref: u32) []const []const u8 {
    var ptr: [*]u8 = undefined;
    const len = ext.formData(event_ref, &ptr);
    if (len == 0) return &.{};
    defer std.heap.wasm_allocator.free(ptr[0..len]);
    return zx.util.zxon.parse([]const []const u8, alloc, ptr[0..len], .{}) catch &.{};
}

// `Action{ Form{ email: "a@b.c" } }`.
pub fn format(self: Action, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const fields: zx.http.Form = .{ .arena = self.allocator, .source = .{ .entries = self.source.entries } };
    try w.print("Action{{ {f} }}", .{fields});
}

/// The submitted form as `T`; see `zx.http.Form.parse`.
pub fn form(self: Action, comptime T: type) T {
    const fields: zx.http.Form = .{ .arena = self.allocator, .source = .{ .entries = self.source.entries } };
    return fields.parse(T);
}
