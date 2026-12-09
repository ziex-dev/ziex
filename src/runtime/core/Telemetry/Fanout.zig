/// Sends each span to every exporter that wants it.
const Fanout = @This();

const std = @import("std");
const Telemetry = @import("../Telemetry.zig");

exporters: []const Telemetry,

pub fn telemetry(self: *Fanout) Telemetry {
    for (self.exporters) |e| if (e.vtable.ids) return .{ .userdata = self, .vtable = &vtable_ids };
    return .{ .userdata = self, .vtable = &vtable };
}

const vtable: Telemetry.VTable = .{ .enabled = &enabled, .end = &end };
const vtable_ids: Telemetry.VTable = .{ .enabled = &enabled, .end = &end, .ids = true };

fn fromUserdata(ud: ?*anyopaque) *Fanout {
    return @ptrCast(@alignCast(ud));
}

fn enabled(ud: ?*anyopaque, name: []const u8, kind: Telemetry.Kind) bool {
    for (fromUserdata(ud).exporters) |e| if (e.vtable.enabled(e.userdata, name, kind)) return true;
    return false;
}

fn end(ud: ?*anyopaque, span: *const Telemetry.Span) void {
    for (fromUserdata(ud).exporters) |e| {
        if (e.vtable.enabled(e.userdata, span.name, span.kind)) e.vtable.end(e.userdata, span);
    }
}
