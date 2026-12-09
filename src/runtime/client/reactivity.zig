const std = @import("std");
const zx = @import("../../root.zig");

const Client = @import("Client.zig");

const State = zx.State;

const is_wasm = zx.platform.role == .client;

fn getGlobalAllocator() std.mem.Allocator {
    return zx.allocator;
}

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
    encode: *const fn (alloc: std.mem.Allocator, ptr: *anyopaque) []const u8,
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

/// `ctx.onUnmount` callbacks per component instance; keys are owned copies.
var unmount_hooks: std.StringHashMapUnmanaged(std.ArrayList(*const fn () void)) = .empty;

/// Runs `hook` once when `component_id` unmounts; repeat registrations are ignored.
pub fn onUnmount(component_id: []const u8, hook: *const fn () void) void {
    if (!is_wasm) return;
    const gpa = getGlobalAllocator();
    if (unmount_hooks.getPtr(component_id)) |hooks| {
        for (hooks.items) |h| if (h == hook) return;
        hooks.append(gpa, hook) catch {};
        return;
    }
    const id = gpa.dupe(u8, component_id) catch return;
    var hooks: std.ArrayList(*const fn () void) = .empty;
    hooks.append(gpa, hook) catch {
        gpa.free(id);
        return;
    };
    unmount_hooks.put(gpa, id, hooks) catch {
        hooks.deinit(gpa);
        gpa.free(id);
    };
}

fn runUnmountHooks(component_id: []const u8) void {
    const gpa = getGlobalAllocator();
    var kv = unmount_hooks.fetchRemove(component_id) orelse return;
    defer {
        kv.value.deinit(gpa);
        gpa.free(kv.key);
    }
    for (kv.value.items) |hook| hook();
}

/// Retire the states of an unmounted component instance and run its unmount hooks.
pub fn dropComponentState(component_id: []const u8) void {
    if (!is_wasm) return;
    runUnmountHooks(component_id);
    const gpa = getGlobalAllocator();
    var kv = component_states.fetchRemove(component_id) orelse return;
    defer kv.value.deinit(gpa);
    for (kv.value.items) |key| {
        const removed = state_store.fetchRemove(key) orelse continue;
        retired.append(gpa, .{ .key = removed.key, .entry = removed.value }) catch removed.value.destroy(removed.value.ptr);
    }
}

pub fn freeRetired() void {
    const gpa = getGlobalAllocator();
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
    alloc: std.mem.Allocator,
    component_id: []const u8,
    action_idx: u32,
) *State(bool) {
    return getOrCreate(bool, alloc, component_id, action_pending_slot_base + action_idx, false) catch
        @panic("actionPendingState");
}

/// This instance's state in `slot`, created with `initial` on first use. On the
/// server every render starts from `initial`, in `alloc`.
pub fn getOrCreate(comptime T: type, alloc: std.mem.Allocator, component_id: []const u8, slot: u32, initial: T) !*State(T) {
    const Self = State(T);
    if (is_wasm) {
        const key = StateKey{ .component_id = component_id, .slot = slot };

        if (state_store.get(key)) |entry| {
            return @ptrCast(@alignCast(entry.ptr));
        }

        // The initial value may point into this render's arena.
        if (comptime hasPointers(T)) state_created = true;
        const gpa = getGlobalAllocator();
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
                    getGlobalAllocator().destroy(@as(*Self, @ptrCast(@alignCast(ptr))));
                }
            }.f,
            .encode = &Self.encode,
            .apply = &Self.apply,
        });
        return state_ptr;
    } else {
        // Server SSR: return default state
        const state_ptr = try alloc.create(Self);
        state_ptr.* = Self.init(initial, component_id);
        return state_ptr;
    }
}

/// Re-render every mounted island (VDOM diff, like React).
pub fn rerender() void {
    if (!is_wasm) return;
    if (Client.global_client) |client| client.rerenderAll();
}

/// Re-render the island owning `component_id`. Nested components inside a CSR
/// parent are not islands themselves, so they fall back to re-rendering all.
/// Renders scheduled until the matching `endBatch` run once, after all updates.
pub fn beginBatch() void {
    if (is_wasm) Client.beginBatch();
}

pub fn endBatch() void {
    if (is_wasm) Client.endBatch();
}

pub fn scheduleRender(component_id: []const u8) void {
    if (!is_wasm) return;
    if (Client.global_client) |client| {
        if (!client.rerenderKey(component_id)) client.rerenderAll();
    }
}
