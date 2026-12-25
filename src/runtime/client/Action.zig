const Action = @This();

const std = @import("std");
const zx = @import("../../root.zig");

const ext = @import("../wasm/browser.zig");
const host = @import("../wasm/imports.zig");

const Allocator = std.mem.Allocator;

const is_client = zx.platform.isClient();

allocator: Allocator = undefined,
/// The browser's `Io`, like a component's `io: std.Io`.
io: std.Io = if (is_client) zx.io.Web.io() else .failing,

// The component instance that fired this action, set by the runtime.
source: Source = .{},

pub const Source = struct {
    /// form entries from: `[k1, v1, k2, v2, ...]`.
    entries: []const []const u8 = &.{},
};

/// Build an Action from a submit event: preventDefault is caller's responsibility.
pub fn fromEvent(event: zx.client.Event, allocator: Allocator) Action {
    if (comptime !is_client) return .{ .allocator = allocator };

    return .{
        .allocator = allocator,
        .source = .{ .entries = readFormEntries(allocator, event.source.ref) },
    };
}

fn readFormEntries(allocator: Allocator, event_ref: u32) []const []const u8 {
    var ptr: [*]u8 = undefined;
    const len = ext.formData(event_ref, &ptr);
    if (len == 0) return &.{};
    defer host.free(ptr[0..len]);
    return zx.util.zxon.parse([]const []const u8, allocator, ptr[0..len], .{}) catch &.{};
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
