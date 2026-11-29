const std = @import("std");
const zx = @import("../../root.zig");

/// A handle to a single state value.
/// Returned by `e.state(T)` or `sc.state(T)` - call `.get()` to read, `.set(val)` to write back.
pub fn StateHandle(comptime T: type) type {
    return struct {
        _internal: Internal,

        pub const Internal = struct {
            ctx: *StateContext,
            index: usize,
            value: T,
        };

        pub fn get(self: @This()) T {
            return self._internal.value;
        }

        pub fn set(self: @This(), val: T) void {
            const sc = self._internal.ctx;
            const i = self._internal.index;
            if (i >= sc._internal.changes.len) return;
            var aw = std.Io.Writer.Allocating.init(sc.arena);
            zx.util.zxon.serialize(val, &aw.writer, .{}) catch return;
            const unchanged = std.mem.eql(u8, aw.written(), sc._internal.inputs[i].bytes);
            sc._internal.changes[i] = if (unchanged) null else .{ .bytes = aw.written() };
        }
    };
}

/// Server-side accessor for component states round-tripped through a server event.
///
/// Call `sc.state(T)` in the same order as `ctx.state(T)` in the render function
/// to access each bound state - no index needed.
pub const StateContext = struct {
    arena: std.mem.Allocator,
    _internal: Internal = .{},

    pub const Internal = struct {
        /// One value per bound state, as the client sent it.
        inputs: []const zx.util.zxon.Raw = &.{},
        /// New values by state index; null where unchanged.
        changes: []?zx.util.zxon.Raw = &.{},
        /// Auto-incremented by each call to state().
        index: usize = 0,
    };

    pub fn init(arena: std.mem.Allocator, inputs: []const zx.util.zxon.Raw) ?*StateContext {
        const changes = arena.alloc(?zx.util.zxon.Raw, inputs.len) catch return null;
        @memset(changes, null);
        const sc = arena.create(StateContext) catch return null;
        sc.* = .{ .arena = arena, ._internal = .{ .inputs = inputs, .changes = changes } };
        return sc;
    }

    /// The reply body: `[[index, value], ...]` for changed states, null if none changed.
    pub fn reply(self: *const StateContext) !?[]u8 {
        var list: std.ArrayList(zx.EventHandler.StateChange) = .empty;
        for (self._internal.changes, 0..) |change, i| {
            if (change) |value| try list.append(self.arena, .{ .index = @intCast(i), .value = value });
        }
        if (list.items.len == 0) return null;
        var aw = std.Io.Writer.Allocating.init(self.arena);
        try zx.util.zxon.serialize(list.items, &aw.writer, .{});
        return aw.written();
    }

    /// Access the next bound state in call order, deserializing it to type `T`.
    /// Returns a StateHandle with `.get()` / `.set()` - same ergonomics as Event.Stateful.state().
    pub fn state(self: *StateContext, comptime T: type) StateHandle(T) {
        const i = self._internal.index;
        self._internal.index += 1;
        const val: T = if (i < self._internal.inputs.len)
            zx.util.zxon.parse(T, self.arena, self._internal.inputs[i].bytes, .{}) catch std.mem.zeroes(T)
        else
            std.mem.zeroes(T);
        return .{ ._internal = .{ .ctx = self, .index = i, .value = val } };
    }

    pub fn fmt(self: StateContext, comptime format: []const u8, args: anytype) ![]u8 {
        return self.arena.print(format, args);
    }
};
