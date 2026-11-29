const std = @import("std");
const zx = @import("../../root.zig");
const handlers = @import("handlers.zig");

const EventHandler = zx.EventHandler;
const Constants = EventHandler.Constants;

pub const DispatchResult = union(enum) {
    /// Request did not match this handler type - continue normal handling.
    not_triggered,
    /// Handler was invoked successfully. `body` holds the changed states, null if none.
    ok: struct { body: ?[]u8 = null },
    /// Action was invoked natively (form POST). Continue rendering the page.
    ok_native,
    /// Handler was triggered but no handler is registered under its id.
    not_found,
    /// The id is from another build: the client must reload.
    stale,
    /// Like `stale`, for a native form post.
    stale_native,
};

// The form field wins: hydrated forms send both, and the field matches the page.
fn actionId(request: zx.server.Request) ?[]const u8 {
    const content_type = request.headers.get("content-type") orelse "";
    if (std.mem.find(u8, content_type, "multipart/form-data") != null) {
        if (request.multiFormData().getValue(Constants.action_form_name)) |id| return id;
    }
    return request.formData().get(Constants.action_form_name) orelse
        request.headers.get(Constants.action_header_name);
}

/// The handler registered under wire id `id`.
fn lookup(comptime F: type, comptime find: fn (u32) ?F, id: []const u8) error{ Stale, NotFound }!F {
    const key = handlers.parseId(id) orelse return error.Stale;
    return find(key) orelse error.NotFound;
}

/// Dispatches a server action request through the static handler registry.
/// Returns `not_triggered` if the request is not a server action.
pub fn dispatchAction(
    request: zx.server.Request,
    response: zx.server.Response,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    pagectx: zx.PageContext,
) !DispatchResult {
    const id = actionId(request) orelse return .not_triggered;
    const is_progressive = request.headers.has(Constants.action_header_name);
    const af = lookup(handlers.ActionFn, handlers.action, id) catch |err| return switch (err) {
        error.Stale => if (is_progressive) .stale else .stale_native,
        error.NotFound => .not_found,
    };
    const mfd = request.multiFormData();

    const action_states: ?[]const zx.util.zxon.Raw = if (mfd.getValue(Constants.states_form_name)) |raw|
        zx.util.zxon.parse([]const zx.util.zxon.Raw, arena, raw, .{}) catch null
    else
        null;

    var action_ctx = zx.server.Action{
        .request = request,
        .response = response,
        .allocator = allocator,
        .arena = arena,
        .io = pagectx.io,
        ._internal = .{ .inputs = action_states },
    };
    af(&action_ctx);
    const body = if (action_ctx._internal.state_ctx) |sc| try sc.reply() else null;
    return if (is_progressive) .{ .ok = .{ .body = body } } else .ok_native;
}

/// Dispatches a server event request through the static handler registry.
/// Returns `not_triggered` if the request is not a server event.
pub fn dispatchServerEvent(
    request: zx.server.Request,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    pagectx: zx.PageContext,
) !DispatchResult {
    const id = request.headers.get(Constants.event_header_name) orelse return .not_triggered;
    const ef = lookup(handlers.EventFn, handlers.event, id) catch |err| return switch (err) {
        error.Stale => .stale,
        error.NotFound => .not_found,
    };
    const payload = zx.util.zxon.parse(zx.EventHandler.Payload, arena, request.text() orelse return .not_found, .{}) catch return .not_found;

    var event_ctx = zx.server.Event{
        .allocator = allocator,
        .arena = arena,
        .io = pagectx.io,
        ._internal = .{ .payload = payload },
    };
    ef(&event_ctx);
    const body = if (event_ctx._internal.state_ctx) |sc| try sc.reply() else null;
    return .{ .ok = .{ .body = body } };
}
