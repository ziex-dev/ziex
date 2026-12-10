const Event = @This();

const std = @import("std");
const builtin = @import("builtin");
const zx = @import("../../root.zig");

const generated_events = @import("events/generated.zig");

const Allocator = zx.Allocator;
const js = zx.client.js;
const platform_role = zx.platform.role;

pub const Kind = generated_events.Kind;

/// The browser's `Io`, like a component's `io: std.Io`.
io: std.Io = if (platform_role == .client) zx.io.Web.io() else .failing,
// The DOM event and component instance it came from, set by the runtime.
source: Source = .{},

pub const Source = struct {
    ref: u32 = 0,
};

pub fn init(event_ref: u32) Event {
    return .{ .source = .{ .ref = event_ref } };
}

// JS owns the handle and releases it after dispatch.
fn object(self: Event) js.Object {
    return .{ .value = @fromBackingInt(self.source.ref) };
}

pub fn preventDefault(self: Event) void {
    if (platform_role == .client) self.object().call(void, "preventDefault", .{}) catch {};
}

pub fn stopPropagation(self: Event) void {
    if (platform_role == .client) self.object().call(void, "stopPropagation", .{}) catch {};
}

pub fn stopImmediatePropagation(self: Event) void {
    if (platform_role == .client) self.object().call(void, "stopImmediatePropagation", .{}) catch {};
}

/// The live DOM event as a `zx.client.web` interface, e.g. `ctx.native(web.DragEvent)`.
/// Valid during the handler; `.h.dup()` to keep it longer.
pub fn native(self: Event, comptime T: type) T {
    return .{ .h = @fromBackingInt(self.source.ref) };
}

/// Get the input/button value for the element that owns the handler.
pub fn value(self: Event) ?[]const u8 {
    if (platform_role != .client) return null;
    if (self.currentTarget()) |owner| {
        defer owner.deinit();
        if (owner.getAlloc(js.String, zx.allocator, "value") catch null) |v| return v;
    }
    // A handler on a container reads the input the event came from.
    const target = self.object().get(js.Object, "target") catch return null;
    defer target.deinit();
    return target.getAlloc(js.String, zx.allocator, "value") catch null;
}

/// The element whose handler is running (the DOM's `currentTarget` is the delegation
/// root), e.g. the button when the click landed on an icon inside it. Release with `deinit`.
pub fn currentTarget(self: Event) ?js.Object {
    if (platform_role != .client) return null;
    const event = self.object();
    if (event.get(?js.Object, "__zx_currentTarget") catch null) |owner| return owner;
    return event.get(?js.Object, "target") catch null;
}

/// Get the key from keyboard event
pub fn key(self: Event) ?[]const u8 {
    if (platform_role != .client) return null;
    return self.object().getAlloc(js.String, zx.allocator, "key") catch null;
}

// `Event{ type: "input", value: "hi", key: "a" }`; `{f}` in a handler for debugging.
pub fn format(self: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (platform_role != .client) return w.writeAll("Event{}");
    const fields = [_]?[]const u8{
        self.object().getAlloc(js.String, zx.allocator, "type") catch null,
        self.value(),
        self.key(),
    };
    defer for (fields) |f| if (f) |s| zx.allocator.free(s);
    try w.writeAll("Event{");
    var sep: []const u8 = " ";
    for (fields, [_][]const u8{ "type", "value", "key" }) |f, name| {
        const s = f orelse continue;
        try w.print("{s}{s}: \"{s}\"", .{ sep, name, s });
        sep = ", ";
    }
    try w.writeAll(" }");
}

/// Get the event data by providing zx.client.events.<Type>.
pub fn as(self: Event, comptime T: type, allocator: Allocator) T {
    _ = allocator;
    if (platform_role != .client) return std.mem.zeroInit(T, .{});
    const event = self.object();
    if (comptime (builtin.optimize == .debug)) assertType(T, event);
    return readStruct(T, scratchAllocator(), event);
}

var scratch_arena: std.heap.ArenaAllocator = undefined;
var scratch_ready: bool = false;

fn scratchAllocator() Allocator {
    if (!scratch_ready) {
        scratch_arena = .init(zx.allocator);
        scratch_ready = true;
    } else {
        _ = scratch_arena.reset(.retain_capacity);
    }
    return scratch_arena.allocator();
}

/// Debug-only guard: validates that requested struct `T` matches the live event.
inline fn assertType(comptime T: type, event: js.Object) void {
    if (comptime T == generated_events.Event) return;

    const type_str = event.getAlloc(js.String, zx.allocator, "type") catch return;
    defer zx.allocator.free(type_str);

    const kind = generated_events.kindForType(type_str) orelse return; // custom event
    switch (kind) {
        inline else => |k| {
            if (generated_events.Data(k) != T) {
                std.log.err(
                    \\Event.as, incorrect type requested for '{s}' event
                    \\
                    \\  Requested: {s}
                    \\  Expected: {s}
                    \\
                ,
                    .{ type_str, @typeName(T), @typeName(generated_events.Data(k)) },
                );
            }
        },
    }
}

fn readStruct(comptime T: type, allocator: Allocator, obj: js.Object) T {
    const info = @typeInfo(T).@"struct";
    var result: T = std.mem.zeroInit(T, .{});
    inline for (info.field_types, info.field_names) |field_type, field_name| {
        if (readField(field_type, allocator, obj, field_name)) |v| {
            @field(result, field_name) = v;
        }
    }
    return result;
}

// One boundary crossing per field; type mismatches read as null.
fn readField(comptime F: type, allocator: Allocator, obj: js.Object, comptime name: []const u8) ?F {
    const finfo = @typeInfo(F);
    const Child = if (finfo == .optional) finfo.optional.child else F;
    const js_name = comptime generated_events.jsName(name);

    switch (@typeInfo(Child)) {
        .@"struct" => {
            const sub = (obj.get(?js.Object, js_name) catch return null) orelse return null;
            defer sub.deinit();
            return readStruct(Child, allocator, sub);
        },
        .pointer => |p| {
            if (p.size != .slice or p.child != u8) @compileError("unsupported pointer field type in Event.as: " ++ @typeName(F));
            return obj.getAlloc(?js.String, allocator, js_name) catch null;
        },
        .int => {
            const v = (obj.get(?f64, js_name) catch return null) orelse return null;
            return std.math.lossyCast(Child, v);
        },
        .float => {
            const v = (obj.get(?f64, js_name) catch return null) orelse return null;
            return @floatCast(v);
        },
        .bool => return obj.get(?bool, js_name) catch null,
        else => @compileError("unsupported field type in Event.as: " ++ @typeName(F)),
    }
}
