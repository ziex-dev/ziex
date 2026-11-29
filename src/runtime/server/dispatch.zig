const std = @import("std");
const zx = @import("../../root.zig");
const handlers = @import("handlers.zig");

const Constants = zx.EventHandler.Constants;
const Raw = zx.util.zxon.Raw;

pub const DispatchResult = union(enum) {
    /// Not a server action or event request - continue normal handling.
    not_triggered,
    /// Handler was invoked successfully. `body` holds the changed states, null if none.
    ok: struct { body: ?[]u8 = null },
    /// Action was invoked natively (form POST). Continue rendering the page.
    ok_native,
    /// No handler is registered under the id.
    not_found,
    /// The id is from another build: the client must reload.
    stale,
    /// Like `stale`, for a native form post.
    stale_native,
};

/// Runs the server action or event named by the request's handler id.
pub fn dispatch(
    request: zx.server.Request,
    response: zx.server.Response,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    pagectx: zx.PageContext,
) !DispatchResult {
    const id = handlerId(request) orelse return .not_triggered;
    const is_progressive = request.headers.has(Constants.handler_id);
    const key = handlers.parseId(id) orelse return if (is_progressive) .stale else .stale_native;

    if (handlers.action(key)) |af| {
        var ctx = zx.server.Action{
            .request = request,
            .response = response,
            .allocator = allocator,
            .arena = arena,
            .io = pagectx.io,
            ._internal = .{ .inputs = actionStates(request, arena) },
        };
        af(&ctx);
        const body = if (ctx._internal.state_ctx) |sc| try sc.reply() else null;
        return if (is_progressive) .{ .ok = .{ .body = body } } else .ok_native;
    }

    // Events only come from the client runtime, never as a native post.
    const ef = (if (is_progressive) handlers.event(key) else null) orelse return .not_found;
    const payload = zx.util.zxon.parse(zx.EventHandler.Payload, arena, request.text() orelse return .not_found, .{}) catch return .not_found;
    var ctx = zx.server.Event{
        .allocator = allocator,
        .arena = arena,
        .io = pagectx.io,
        ._internal = .{ .payload = payload },
    };
    ef(&ctx);
    const body = if (ctx._internal.state_ctx) |sc| try sc.reply() else null;
    return .{ .ok = .{ .body = body } };
}

// The header wins: the client runtime knows the form's current handler, while the
// server-rendered field (for native posts) is never updated after hydration.
fn handlerId(request: zx.server.Request) ?[]const u8 {
    if (request.headers.get(Constants.handler_id)) |id| return id;
    if (isMultipart(request)) {
        if (request.multiFormData().getValue(Constants.handler_id_field)) |id| return id;
    }
    return request.formData().get(Constants.handler_id_field);
}

// Forms send them as `__$states`; actions bound to other events as the JSON body.
fn actionStates(request: zx.server.Request, arena: std.mem.Allocator) ?[]const Raw {
    const encoded = if (isMultipart(request))
        request.multiFormData().getValue(Constants.states_field)
    else if (std.mem.startsWith(u8, request.headers.get("content-type") orelse "", "application/json"))
        request.text()
    else
        null;
    return zx.util.zxon.parse([]const Raw, arena, encoded orelse return null, .{}) catch null;
}

fn isMultipart(request: zx.server.Request) bool {
    const content_type = request.headers.get("content-type") orelse return false;
    return std.mem.find(u8, content_type, "multipart/form-data") != null;
}
