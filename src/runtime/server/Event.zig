const Event = @This();

const std = @import("std");
const zx = @import("../../root.zig");

const Request = @import("../core/http/Request.zig");
const Response = @import("../core/http/Response.zig");

const Allocator = zx.Allocator;

request: Request = undefined,
response: Response = undefined,
allocator: Allocator = undefined,
arena: Allocator = undefined,
io: std.Io = undefined,
/// The DOM event this ran for, e.g. `.keydown` or `.{ .custom = "my-event" }`.
kind: zx.event.Kind,
dom: Dom = .{},

/// What an untyped event sends: the value of the input that owns the handler.
pub const Dom = struct {
    value: ?[]const u8 = null,
};

/// The input/button value for the element that owns the handler.
pub fn value(self: Event) ?[]const u8 {
    return self.dom.value;
}

// `Event{ kind: .input, value: "hi" }`.
pub fn format(self: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("Event{{ kind: {f}", .{self.kind});
    if (self.value()) |v| try w.print(", value: \"{s}\"", .{v});
    try w.writeAll(" }");
}

/// An event whose `dom` properties the browser reads from the DOM event as `T` and sends.
/// `T` takes the fields `zx.client.Event.as` can read, as the `zx.event` structs have them.
pub fn Of(comptime T: type) type {
    return struct {
        request: Request = undefined,
        response: Response = undefined,
        allocator: Allocator = undefined,
        arena: Allocator = undefined,
        io: std.Io = undefined,
        kind: zx.event.Kind,
        /// The DOM event's properties, read in the browser.
        dom: T,

        pub const Interface = T;

        // `Event{ kind: .keydown }`, as `zx.client.Event.Of(T)` prints.
        pub fn format(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("Event{{ kind: {f} }}", .{self.kind});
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
pub fn is(comptime P: type) bool {
    const E = if (@typeInfo(P) == .pointer and @typeInfo(P).pointer.size == .one) @typeInfo(P).pointer.child else P;
    if (E == Event) return true;
    if (@typeInfo(E) != .@"struct" or !@hasDecl(E, "Interface") or @TypeOf(E.Interface) != type) return false;
    return E == Of(E.Interface);
}
