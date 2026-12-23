//! Reactive state: `zx.State(T)` cells and `zx.States(T)` groups of them.
//! Cells live in the client's per-instance store (`client/reactivity.zig`);
//! on the server they last one render, or one handler call.

const std = @import("std");
const zx = @import("../../root.zig");

const reactivity = @import("../client/reactivity.zig");

/// One reactive value. A component gets it from `hooks.state`; handlers take
/// `*zx.State(T)` params bound with `hooks.bind`.
pub fn State(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const ValueType = T;

        value: T,
        /// The owning component ID - used to call scheduleRender on mutation.
        component_id: []const u8,

        pub fn init(value: T, component_id: []const u8) Self {
            return .{ .value = value, .component_id = component_id };
        }

        // `State(i32){ 3 }`.
        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (T == []const u8) return w.print("State({s}){{ \"{s}\" }}", .{ @typeName(T), self.value });
            try w.print("State({s}){{ {any} }}", .{ @typeName(T), self.value });
        }

        /// Get the current value.
        pub inline fn get(self: *const Self) T {
            return self.value;
        }

        /// Set a new value and trigger a component re-render.
        pub fn set(self: *Self, new_value: T) void {
            self.value = new_value;
            reactivity.scheduleRender(self.component_id);
        }

        /// The value as ZXON, for server round-trips.
        pub fn encode(a: std.mem.Allocator, ptr: *anyopaque) []const u8 {
            const self: *const Self = @ptrCast(@alignCast(ptr));
            var aw = std.Io.Writer.Allocating.init(a);
            zx.util.zxon.serialize(self.value, &aw.writer, .{}) catch return "null";
            return aw.written();
        }

        /// Sets the value from ZXON a server sent back.
        pub fn apply(ptr: *anyopaque, bytes: []const u8) void {
            // Replies arrive only in the browser.
            if (comptime zx.platform.role != .client) return;
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.set(zx.util.zxon.parse(T, zx.allocator, bytes, .{}) catch return);
        }

        /// Update the value using a transform function `fn(T) T` and trigger a re-render.
        /// Example: `count.update(struct { fn f(x: i32) i32 { return x + 1; } }.f)`
        pub fn update(self: *Self, transform: *const fn (T) T) void {
            self.value = transform(self.value);
            reactivity.scheduleRender(self.component_id);
        }

        /// A handler param that sets the state but can't read it. Bound to a server
        /// handler, the value stays in the browser.
        pub const Setter = struct {
            state: *Self,
            // Tells the server which states to send back.
            is_set: ?*bool = null,

            pub fn set(self: Setter, new_value: T) void {
                if (self.is_set) |is_set| is_set.* = true;
                self.state.set(new_value);
            }
        };

        /// Create an event handler that updates the state using a transform function.
        pub fn bind(self: *Self, comptime transform: *const fn (T) T) zx.EventHandler {
            return .{
                .callback = &struct {
                    fn handler(ctx: *anyopaque, _: zx.client.Event) void {
                        const s: *Self = @ptrCast(@alignCast(ctx));
                        s.set(transform(s.get()));
                    }
                }.handler,
                .context = self,
            };
        }
    };
}

/// One `*State` per field of `T`, as `hooks.states(T)` returns them.
pub fn States(comptime T: type) type {
    const s = @typeInfo(T).@"struct";
    var types: [s.field_types.len]type = undefined;
    for (s.field_types, &types) |F, *P| P.* = *State(F);
    return @Struct(.auto, null, s.field_names, &types, &@splat(.{}));
}
