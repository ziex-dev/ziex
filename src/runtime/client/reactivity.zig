const std = @import("std");
const zx = @import("../../root.zig");

const Client = @import("Client.zig");

const State = zx.State;

const is_client = zx.platform.isClient();

// Set when a render creates state whose initial value may live in the render arena.
pub var state_created: bool = false;

fn hasPointers(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |o| hasPointers(o.child),
        .array => |a| hasPointers(a.child),
        .error_union => |e| hasPointers(e.payload),
        .@"struct" => |st| inline for (st.field_types) |F| {
            if (hasPointers(F)) break true;
        } else false,
        .@"union" => |u| inline for (u.field_types) |F| {
            if (hasPointers(F)) break true;
        } else false,
        else => false,
    };
}

/// Key for the per-component per-slot state store.
const StateKey = struct {
    component_id: []const u8,
    slot: u32,

    const Context = struct {
        pub fn hash(_: Context, k: StateKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.component_id);
            h.update(std.mem.asBytes(&k.slot));
            return h.final();
        }
        pub fn eql(_: Context, a: StateKey, b: StateKey) bool {
            return a.slot == b.slot and std.mem.eql(u8, a.component_id, b.component_id);
        }
    };
};

/// Opaque blob of state with a serialization vtable for server event round-trips.
const StateEntry = struct {
    ptr: *anyopaque,
    destroy: *const fn (ptr: *anyopaque) void,
    encode: *const fn (allocator: std.mem.Allocator, ptr: *anyopaque) []const u8,
    apply: *const fn (ptr: *anyopaque, bytes: []const u8) void,
};

var state_store: std.HashMapUnmanaged(
    StateKey,
    StateEntry,
    StateKey.Context,
    std.hash_map.default_max_load_percentage,
) = .empty;

/// Every state key of a component instance, so unmounting can drop them together.
var component_states: std.StringHashMapUnmanaged(std.ArrayList(StateKey)) = .empty;

/// States of unmounted components. A handler may still hold one while the render
/// it triggered unmounts its component, so they're freed at the next top-level
/// render or event instead (`freeRetired`).
var retired: std.ArrayList(struct { key: StateKey, entry: StateEntry }) = .empty;

// A function and its arguments, boxed until it runs.
const Call = struct {
    args: *anyopaque,
    run: *const fn (args: *anyopaque) void,
    destroy: *const fn (args: *anyopaque) void,

    fn init(comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) Call {
        const Args = @TypeOf(args);
        const boxed = zx.allocator.create(Args) catch @panic("OOM");
        boxed.* = args;
        return .{
            .args = @ptrCast(boxed),
            .run = &struct {
                fn run(ptr: *anyopaque) void {
                    const result = @call(.auto, function, @as(*Args, @ptrCast(@alignCast(ptr))).*);
                    if (@typeInfo(@TypeOf(result)) == .error_union) {
                        _ = result catch |err| Client.report(&.{"zx: component hook"}, err);
                    }
                }
            }.run,
            .destroy = &struct {
                fn destroy(ptr: *anyopaque) void {
                    zx.allocator.destroy(@as(*Args, @ptrCast(@alignCast(ptr))));
                }
            }.destroy,
        };
    }

    fn finish(self: Call) void {
        defer self.destroy(self.args);
        self.run(self.args);
    }
};

const Lifecycle = struct {
    // `once` calls made so far; later renders repeat them.
    once: u32 = 0,
    cleanups: std.ArrayList(Call) = .empty,
};

// Per component instance; keys are owned copies.
var lifecycles: std.StringHashMapUnmanaged(Lifecycle) = .empty;

// `once` calls waiting for their render to reach the page; ids are `lifecycles` keys.
var pending_once: std.ArrayList(struct { component_id: []const u8, call: Call }) = .empty;

fn lifecycle(component_id: []const u8) std.StringHashMapUnmanaged(Lifecycle).Entry {
    if (lifecycles.getEntry(component_id)) |entry| return entry;
    const id = zx.allocator.dupe(u8, component_id) catch @panic("OOM");
    lifecycles.put(zx.allocator, id, .{}) catch @panic("OOM");
    return lifecycles.getEntry(id).?;
}

pub fn once(component_id: []const u8, slot: u32, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) void {
    const entry = lifecycle(component_id);
    if (slot < entry.value_ptr.once) return;
    entry.value_ptr.once = slot + 1;
    pending_once.append(zx.allocator, .{ .component_id = entry.key_ptr.*, .call = .init(function, args) }) catch @panic("OOM");
}

// Replaces the slot's call each render, so its arguments stay current.
pub fn cleanup(component_id: []const u8, slot: u32, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) void {
    const cleanups = &lifecycle(component_id).value_ptr.cleanups;
    const call: Call = .init(function, args);
    if (slot < cleanups.items.len) {
        const old = cleanups.items[slot];
        old.destroy(old.args);
        cleanups.items[slot] = call;
    } else cleanups.append(zx.allocator, call) catch @panic("OOM");
}

/// Runs the `once` calls of finished renders. A call may render and queue more.
pub fn runOnce() void {
    while (pending_once.items.len > 0) pending_once.orderedRemove(0).call.finish();
}

fn endLifecycle(component_id: []const u8) void {
    const gpa = zx.allocator;
    var kv = lifecycles.fetchRemove(component_id) orelse return;
    defer {
        kv.value.cleanups.deinit(gpa);
        gpa.free(kv.key);
    }
    var i: usize = 0;
    while (i < pending_once.items.len) {
        if (pending_once.items[i].component_id.ptr == kv.key.ptr) {
            const call = pending_once.orderedRemove(i).call;
            call.destroy(call.args);
        } else i += 1;
    }
    while (kv.value.cleanups.pop()) |call| call.finish();
}

/// Retire the states of an unmounted component instance and run its cleanups.
pub fn dropComponentState(component_id: []const u8) void {
    if (!is_client) return;
    endLifecycle(component_id);
    const gpa = zx.allocator;
    var kv = component_states.fetchRemove(component_id) orelse return;
    defer kv.value.deinit(gpa);
    for (kv.value.items) |key| {
        const removed = state_store.fetchRemove(key) orelse continue;
        retired.append(gpa, .{ .key = removed.key, .entry = removed.value }) catch removed.value.destroy(removed.value.ptr);
    }
}

pub fn freeRetired() void {
    const gpa = zx.allocator;
    for (retired.items) |r| {
        r.entry.destroy(r.entry.ptr);
        gpa.free(r.key.component_id);
    }
    retired.clearRetainingCapacity();
}

/// Slot base for `ctx.action` pending flags. Kept out of the normal
/// `(1 << 20) + state_idx` range so pending is never round-tripped to the server.
pub const action_pending_slot_base: u32 = 3 << 20;

pub fn actionPendingState(
    allocator: std.mem.Allocator,
    component_id: []const u8,
    action_idx: u32,
) *State(bool) {
    return getOrCreate(bool, allocator, component_id, action_pending_slot_base + action_idx, false) catch
        @panic("actionPendingState");
}

/// This instance's state in `slot`, created with `initial` on first use. On the
/// server every render starts from `initial`, in `allocator`.
pub fn getOrCreate(comptime T: type, allocator: std.mem.Allocator, component_id: []const u8, slot: u32, initial: T) !*State(T) {
    const Self = State(T);
    if (is_client) {
        const key = StateKey{ .component_id = component_id, .slot = slot };

        if (state_store.get(key)) |entry| {
            return @ptrCast(@alignCast(entry.ptr));
        }

        // The initial value may point into this render's arena.
        if (comptime hasPointers(T)) state_created = true;
        const gpa = zx.allocator;
        const state_ptr = try gpa.create(Self);
        const id_copy = try gpa.dupe(u8, component_id);
        state_ptr.* = Self.init(initial, id_copy);
        const stored_key = StateKey{ .component_id = id_copy, .slot = slot };
        const slots = try component_states.getOrPut(gpa, id_copy);
        if (!slots.found_existing) slots.value_ptr.* = .empty;
        try slots.value_ptr.append(gpa, stored_key);
        try state_store.put(gpa, stored_key, .{
            .ptr = @ptrCast(state_ptr),
            .destroy = &struct {
                fn f(ptr: *anyopaque) void {
                    zx.allocator.destroy(@as(*Self, @ptrCast(@alignCast(ptr))));
                }
            }.f,
            .encode = &Self.encode,
            .apply = &Self.apply,
        });
        return state_ptr;
    } else {
        // Server SSR: return default state
        const state_ptr = try allocator.create(Self);
        state_ptr.* = Self.init(initial, component_id);
        return state_ptr;
    }
}

/// Re-render every mounted island (VDOM diff, like React).
pub fn rerender() void {
    if (!is_client) return;
    if (Client.instance) |client| client.rerenderAll();
}

/// Re-render the island owning `component_id`. Nested components inside a CSR
/// parent are not islands themselves, so they fall back to re-rendering all.
/// Renders scheduled until the matching `endBatch` run once, after all updates.
pub fn beginBatch() void {
    if (is_client) Client.beginBatch();
}

pub fn endBatch() void {
    if (is_client) Client.endBatch();
}

pub fn scheduleRender(component_id: []const u8) void {
    if (!is_client) return;
    if (Client.instance) |client| {
        if (!client.rerenderKey(component_id)) client.rerenderAll();
    }
}
