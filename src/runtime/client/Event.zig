const Event = @This();

const std = @import("std");
const builtin = @import("builtin");
const zx = @import("../../root.zig");

const Allocator = zx.Allocator;
const js = zx.client.js;
const platform_role = zx.platform.role;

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

/// The event's `zx.event.Kind`, e.g. `.keydown`; a custom event's name is valid during the handler.
pub fn kind(self: Event) zx.event.Kind {
    if (platform_role != .client) return .{ .custom = "" };
    const name = self.object().getAlloc(js.String, scratchAllocator(), "type") catch return .{ .custom = "" };
    return .parse(name);
}

/// Get the key from keyboard event
pub fn key(self: Event) ?[]const u8 {
    if (platform_role != .client) return null;
    return self.object().getAlloc(js.String, zx.allocator, "key") catch null;
}

// `Event{ kind: .input, value: "hi" }`, as `zx.server.Event` prints; `{f}` in a handler for debugging.
pub fn format(self: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (platform_role != .client) return w.writeAll("Event{}");
    const val = self.value();
    defer if (val) |v| zx.allocator.free(v);
    try w.print("Event{{ kind: {f}", .{self.kind()});
    if (val) |v| try w.print(", value: \"{s}\"", .{v});
    try w.writeAll(" }");
}

/// Get the event data by providing a `zx.event` struct, e.g. `zx.event.Keyboard`.
pub fn as(self: Event, comptime T: type, allocator: Allocator) T {
    _ = allocator;
    if (platform_role != .client) return std.mem.zeroInit(T, .{});
    const event = self.object();
    if (comptime (builtin.optimize == .debug)) assertType(T, event);
    return readStruct(T, scratchAllocator(), event);
}

/// An event whose `dom` properties are read from the DOM event as `T` before the handler runs,
/// e.g. `fn(e: zx.client.Event.Keyboard) void`. `dom` is a copy, valid during the handler;
/// `base().native(T)` is the live event.
pub fn Of(comptime T: type) type {
    return struct {
        const Self = @This();

        io: std.Io = if (platform_role == .client) zx.io.Web.io() else .failing,
        source: Source = .{},
        /// The DOM event's properties, read before the handler runs.
        dom: T,

        pub const Interface = T;

        pub fn from(event: Event) Self {
            return .{ .io = event.io, .source = event.source, .dom = event.as(T, zx.allocator) };
        }

        /// The untyped event, for the rest of its API.
        pub fn base(self: Self) Event {
            return .{ .io = self.io, .source = self.source };
        }

        pub fn kind(self: Self) zx.event.Kind {
            return self.base().kind();
        }

        pub fn preventDefault(self: Self) void {
            self.base().preventDefault();
        }

        pub fn stopPropagation(self: Self) void {
            self.base().stopPropagation();
        }

        pub fn stopImmediatePropagation(self: Self) void {
            self.base().stopImmediatePropagation();
        }

        // `Event{ kind: .keydown }`, as `zx.server.Event.Of(T)` prints.
        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (platform_role != .client) return w.writeAll("Event{}");
            try w.print("Event{{ kind: {f} }}", .{self.kind()});
        }
    };
}

pub const Mouse = Of(zx.event.Mouse);
pub const Pointer = Of(zx.event.Pointer);
pub const Keyboard = Of(zx.event.Keyboard);
pub const Input = Of(zx.event.Input);
pub const Focus = Of(zx.event.Focus);
pub const Wheel = Of(zx.event.Wheel);
pub const Drag = Of(zx.event.Drag);
pub const Touch = Of(zx.event.Touch);
pub const Clipboard = Of(zx.event.Clipboard);
pub const Composition = Of(zx.event.Composition);

/// Whether `P` is `Event`, an `Event.Of(T)` or a pointer to either.
pub fn isEvent(comptime P: type) bool {
    const E = if (@typeInfo(P) == .pointer and @typeInfo(P).pointer.size == .one) @typeInfo(P).pointer.child else P;
    if (E == Event) return true;
    if (@typeInfo(E) != .@"struct" or !@hasDecl(E, "Interface") or @TypeOf(E.Interface) != type) return false;
    return E == Of(E.Interface);
}

// What `as` and `kind` read; freed when the next top-level DOM event starts.
var scratch_arena: std.heap.ArenaAllocator = undefined;
var scratch_ready: bool = false;

fn scratchAllocator() Allocator {
    if (!scratch_ready) {
        scratch_arena = .init(zx.allocator);
        scratch_ready = true;
    }
    return scratch_arena.allocator();
}

/// Frees what earlier events read; the runtime calls it outside any handler.
pub fn resetScratch() void {
    if (scratch_ready) _ = scratch_arena.reset(.retain_capacity);
}

/// Debug-only guard: validates that requested struct `T` matches the live event.
inline fn assertType(comptime T: type, event: js.Object) void {
    if (comptime T == zx.event.Base) return;

    const type_str = event.getAlloc(js.String, zx.allocator, "type") catch return;
    defer zx.allocator.free(type_str);

    const tag = std.meta.activeTag(zx.event.Kind.parse(type_str));
    if (tag == .custom) return;
    switch (tag) {
        inline else => |k| {
            if (zx.event.Interface(k) != T) {
                std.log.err(
                    \\Event.as, incorrect type requested for '{s}' event
                    \\
                    \\  Requested: {s}
                    \\  Expected: {s}
                    \\
                ,
                    .{ type_str, @typeName(T), @typeName(zx.event.Interface(k)) },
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
    const js_name = zx.event.propertyName(name);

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
