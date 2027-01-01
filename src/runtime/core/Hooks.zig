/// Per-instance hooks for a component that asks for `hooks: *zx.Hooks`:
/// state, actions, event handlers and lifecycle. Each needs this instance's
/// identity, which the renderer sets before every call.
const Hooks = @This();

const std = @import("std");
const zx = @import("../../root.zig");

const reactivity = @import("../client/reactivity.zig");

const Allocator = zx.Allocator;

allocator: Allocator,
// Set by the renderer before each call.
// This instance's id, in `allocator`.
id: []const u8 = "",
// `state` / `action` calls so far this render.
slots: u32 = 0,
actions: u32 = 0,
// `once` / `cleanup` calls so far this render.
onces: u32 = 0,
cleanups: u32 = 0,
// The enclosing `@async={.stream}` section, for `flush`.
section: ?*zx.server.render.Section = null,

// Shows `component` in the enclosing @async={.stream} section until this
// component finishes; a no-op anywhere else.
pub fn flush(self: *Hooks, component: zx.Component) void {
    const section = self.section orelse return;
    section.flush(component);
}

/// This instance's next state slot, `initial` on first render.
/// Call in the same order every render; `states` avoids the ordering.
pub fn state(self: *Hooks, comptime T: type, initial: T) *zx.State(T) {
    const slot = (1 << 20) + self.slots;
    self.slots += 1;
    return reactivity.getOrCreate(T, self.allocator, self.id, slot, initial) catch @panic("OOM");
}

/// One state per field of `T`, initialised from its defaults.
///
/// ```zig
/// const s = hooks.states(struct { count: i32 = 0, open: bool = false });
/// s.count.set(s.count.get() + 1);
/// ```
pub fn states(self: *Hooks, comptime T: type) zx.States(T) {
    const initial: T = .{};
    var out: zx.States(T) = undefined;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, F|
        @field(out, name) = self.state(F, @field(initial, name));
    return out;
}

// Runs `function` with `args` once per component instance, in the browser,
// after its first render is on the page. Matched by call order, like `state`.
pub fn once(self: *Hooks, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) void {
    if (zx.platform.role != .client) return;
    defer self.onces += 1;
    reactivity.once(self.id, self.onces, function, args);
}

// Runs `function` with the latest render's `args` when this component instance
// leaves the page. Several run last to first, like `defer`.
pub fn cleanup(self: *Hooks, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) void {
    if (zx.platform.role != .client) return;
    defer self.cleanups += 1;
    reactivity.cleanup(self.id, self.cleanups, function, args);
}

// Old name of `cleanup`, until kit has moved.
pub fn onUnmount(self: *Hooks, comptime hook: fn () void) void {
    self.cleanup(hook, .{});
}

/// `handler` with `args` passed after its event, like `std.Thread.spawn`.
/// A server handler gets bound states' current values and its changes are
/// sent back; other bound values only go to the server.
///
/// ```zig
/// const count = hooks.state(i32, 0);
/// <button onclick={hooks.bind(increment, .{count})}>{count}</button>
///
/// fn increment(_: zx.client.Event, count: *zx.State(i32)) void { ... }
/// ```
pub fn bind(self: *Hooks, comptime handler: anytype, args: anytype) zx.EventHandler {
    // Rebuilt every render, so bound args live in the render arena like attributes.
    return zx.EventHandler.bind(handler, self.allocator, args);
}

/// `bind` for a form action, with a pending flag and settle options.
///
/// ```zig
/// const create = hooks.action(handleCreate, .{items}, .{ .reset = .on_success });
/// <form action={create}>
///   <input disabled={create.pending} name="title" />
/// </form>
/// ```
pub fn action(self: *Hooks, comptime handler: anytype, args: anytype, options: anytype) zx.ActionHandle {
    const resolved = zx.ActionHandle.normalizeOptions(options);
    const alloc = if (zx.platform.role == .client) zx.allocator else self.allocator;

    const action_idx = self.actions;
    self.actions += 1;
    const pending_state = reactivity.actionPendingState(alloc, self.id, action_idx);

    var eh = self.bind(handler, args);
    if (comptime zx.platform.role == .client) {
        eh.pending_state = @ptrCast(pending_state);
        eh.on_settle = resolved.on_settle;
        eh.reset_policy = resolved.reset;
    }

    return .{
        .handler = eh,
        .pending = pending_state.get(),
    };
}
