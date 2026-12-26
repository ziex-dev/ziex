const std = @import("std");
const zx = @import("../../root.zig");

const ActionHandle = @import("ActionHandle.zig");
const bound = @import("EventHandler/bound.zig");
const Client = @import("../client/Client.zig");
const handlers = @import("../server/handlers.zig");
const reactivity = @import("../client/reactivity.zig");

const Allocator = std.mem.Allocator;
const zxon = zx.util.zxon;

const is_client = zx.platform.isClient();

pub const Constants = struct {
    /// Header naming the server action or event a request runs.
    pub const handler_id = "handler-id";
    /// The same id as a form field (native posts); prefixed so it can't clash with app fields.
    pub const handler_id_field = "__$" ++ handler_id;
    pub const states_field = "__$states";
};

/// One wire slot of a handler's bound args (see `bound.zig`).
pub const Bound = struct {
    ptr: *anyopaque,
    encode: *const fn (allocator: std.mem.Allocator, ptr: *anyopaque) []const u8,
    // Null for plain values: only states take the server's changes.
    apply: ?*const fn (ptr: *anyopaque, bytes: []const u8) void = null,
};

/// Server event request body: the event's kind, its `dom` properties and the bound states.
pub fn Payload(comptime D: type) type {
    return struct {
        kind: zx.event.Kind,
        dom: D,
        states: []const zxon.Raw = &.{},
    };
}

/// A state the server changed; replies carry only these.
pub const StateChange = struct {
    index: u32,
    value: zxon.Raw,
};

/// Bound states' current values, as sent to the server.
pub fn encodeStates(a: Allocator, bound_states: []const Bound) ![]zxon.Raw {
    const states = try a.alloc(zxon.Raw, bound_states.len);
    for (bound_states, states) |bs, *raw| raw.* = .{ .bytes = bs.encode(a, bs.ptr) };
    return states;
}

/// Applies a server reply to `bound_states`, rendering once.
pub fn applyChanges(bound_states: []const Bound, body: []const u8) !void {
    if (body.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(zx.allocator);
    defer arena.deinit();
    const changes = try zxon.parse([]const StateChange, arena.allocator(), body, .{});
    reactivity.beginBatch();
    defer reactivity.endBatch();
    for (changes) |change| {
        if (change.index >= bound_states.len) continue;
        const bs = bound_states[change.index];
        if (bs.apply) |apply| apply(bs.ptr, change.value.bytes);
    }
}

/// Opaque context stored per-request when bound states need round-tripping.
pub const Context = struct {
    handler_id: u64 = 0,
    bound_states: []const Bound,
};

callback: *const fn (ctx: *anyopaque, event: zx.client.Event) void,
context: *anyopaque,
/// Non-null when created from a form `action={}` handler.
/// Takes a pointer so the server wrapper can write state back after the call.
action_fn: ?*const fn (*zx.server.Action) void = null,
/// Server-side handler; takes *ServerEventContext so the wrapper can set state.
server_event_fn: ?*const fn (*zx.server.Event) void = null,
/// Server handlers: `zx.server.handlers.id`, build and key. Others: the attribute site id.
handler_id: u64 = 0,
/// States to serialize/deserialize for server event round-trips.
bound_states: []const Bound = &.{},
/// Stable, unique id for this handler/action instance, derived from the parent
/// component block's id and the handler's attribute name. `.undef` until set
/// by the creating `Context` (see `x.Context.attr`).
id: zx.x.Id = .undef,
/// Client-only: `*zx.State(bool)` for `ctx.action` pending mirror.
pending_state: ?*anyopaque = null,
/// Client settle hook from `ctx.action(..., .{ .on_settle })`.
on_settle: ?*const fn (ActionHandle.Outcome) void = null,
/// Client form reset policy from `ctx.action(..., .{ .reset })`.
reset_policy: ActionHandle.Reset = .none,

const Self = @This();

fn noopClientCallback(_: *anyopaque, _: zx.client.Event) void {}
fn noopServerAction(_: *zx.server.Action) void {}
fn noopServerEvent(_: *zx.server.Event) void {}

pub fn clientStub() Self {
    return .{
        .callback = &noopClientCallback,
        .context = @as(*anyopaque, @ptrFromInt(1)),
    };
}

pub fn serverEventStub(comptime handler: anytype, allocator: Allocator, bound_states: []const Bound) Self {
    const hid = handlers.id(handler);
    const ctx = allocator.create(Context) catch @panic("OOM");
    ctx.* = .{ .handler_id = hid, .bound_states = bound_states };
    return .{
        .callback = eventHandler(DomOf(@typeInfo(@TypeOf(handler)).@"fn".param_types[0].?)),
        .context = @ptrCast(ctx),
        .server_event_fn = &noopServerEvent,
        .handler_id = hid,
        .bound_states = bound_states,
    };
}

pub fn serverActionStub(comptime handler: anytype, allocator: Allocator, bound_states: []const Bound) Self {
    const hid = handlers.id(handler);
    const ctx = allocator.create(Context) catch @panic("OOM");
    ctx.* = .{ .handler_id = hid, .bound_states = bound_states };
    return .{
        .callback = &actionHandler,
        .context = @ptrCast(ctx),
        .action_fn = &noopServerAction,
        .handler_id = hid,
        .bound_states = bound_states,
    };
}

/// Helper to create an EventHandler from a plain function pointer (no context).
pub fn wrap(comptime func: anytype) Self {
    const FnType = @TypeOf(func);
    const fn_info = @typeInfo(FnType);
    const params = fn_info.@"fn".param_types;
    if (comptime params.len > 1) @compileError("`" ++ @typeName(FnType) ++ "` takes bound args: use `hooks.bind(f, .{...})`");

    // Server action: fn (zx.server.Action) void
    if (comptime params.len == 1) {
        const arg_type = params[0].?;
        if (comptime zx.server.Event.is(arg_type)) return .{
            .callback = eventHandler(DomOf(arg_type)),
            .context = @as(*anyopaque, @ptrFromInt(1)),
            .server_event_fn = &noopServerEvent,
            .handler_id = handlers.id(func),
        };
        switch (arg_type) {
            zx.server.Action, *zx.server.Action => {
                const Wrap = struct {
                    fn w(ctx: *zx.server.Action) void {
                        func(if (arg_type == zx.server.Action) ctx.* else ctx);
                    }
                };
                return .{
                    .callback = &actionHandler,
                    .context = @as(*anyopaque, @ptrFromInt(1)),
                    .action_fn = &Wrap.w,
                    .handler_id = handlers.id(func),
                };
            },
            zx.client.Action => {
                return actionClient(struct {
                    fn w(ctx: *zx.client.Action) void {
                        func(ctx.*);
                    }
                }.w);
            },
            else => {
                if (comptime @typeInfo(arg_type) == .pointer) {
                    const child = @typeInfo(arg_type).pointer.child;
                    if (comptime child == zx.client.Action) {
                        return actionClient(func);
                    }
                }
                if (comptime @typeInfo(arg_type) == .@"struct" and !zx.client.Event.is(arg_type)) {
                    @compileError(
                        "A struct-typed handler `" ++ @typeName(@TypeOf(func)) ++ "` can only be used " ++
                            "as a form `action={}` attribute, not as an event handler.",
                    );
                }
            },
        }
    }

    // Browser code: leave the body out of server builds.
    if (comptime !is_client) return clientStub();

    const Wrapper = struct {
        fn wrapper(ctx: *anyopaque, event: zx.client.Event) void {
            _ = ctx;
            if (comptime params.len == 0) {
                func();
            } else {
                var args: std.meta.ArgsTuple(FnType) = undefined;
                callFirst(func, &args, clientEvent(params[0].?, event));
            }
        }
    };
    return .{
        .callback = &Wrapper.wrapper,
        .context = @as(*anyopaque, @ptrFromInt(1)),
    };
}

/// Helper to create an EventHandler from a form `action={}` attribute.
pub fn action(comptime func: anytype) Self {
    const FnType = @TypeOf(func);
    const fn_info = @typeInfo(FnType);
    const params = fn_info.@"fn".param_types;

    if (comptime params.len == 1) {
        const arg_type = params[0].?;
        if (comptime @typeInfo(arg_type) == .@"struct" and
            arg_type != zx.server.Action and
            arg_type != zx.client.Action and
            !zx.client.Event.is(arg_type) and
            !zx.server.Event.is(arg_type))
        {
            if (comptime zx.platform.isClient()) {
                // TODO: decide what will be the default behavior for fn(struct { ... }) void handlers
                // currently we are treating as server fn
                return .{
                    .callback = &actionHandler,
                    .context = @as(*anyopaque, @ptrFromInt(1)),
                    .action_fn = &noopServerAction,
                    .handler_id = handlers.id(func),
                };
            }
            const DirectTyped = struct {
                fn w(ctx: *zx.server.Action) void {
                    func(ctx.form(arg_type));
                }
            };
            return .{
                .callback = &actionHandler,
                .context = @as(*anyopaque, @ptrFromInt(1)),
                .action_fn = &DirectTyped.w,
                .handler_id = handlers.id(func),
            };
        }
    }
    return wrap(func);
}

/// Helper to create an EventHandler from a runtime function pointer (no context)
pub fn runtime(func: *const fn (zx.client.Event) void) Self {
    return .{
        .callback = &struct {
            fn w(ctx: *anyopaque, event: zx.client.Event) void {
                const f: *const fn (zx.client.Event) void = @ptrCast(@alignCast(ctx));
                f(event);
            }
        }.w,
        .context = @ptrCast(@constCast(func)),
    };
}

/// Helper to create an EventHandler from a runtime function pointer with pointer receiver
pub fn runtimePtr(func: *const fn (*zx.client.Event) void) Self {
    return .{
        .callback = &struct {
            fn w(ctx: *anyopaque, event: zx.client.Event) void {
                const f: *const fn (*zx.client.Event) void = @ptrCast(@alignCast(ctx));
                var e = event;
                f(&e);
            }
        }.w,
        .context = @ptrCast(@constCast(func)),
    };
}

/// What a bound handler's first param receives.
const First = enum { none, client_event, client_action, server_event, server_action };

fn firstOf(comptime F: type, comptime n_bound: usize) First {
    const params = @typeInfo(F).@"fn".param_types;
    if (params.len == n_bound) return .none;
    if (params.len != n_bound + 1) @compileError(std.fmt.comptimePrint(
        "`{s}` takes {d} param(s) but {d} are bound: bind all of them, or all but a first event/action",
        .{ @typeName(F), params.len, n_bound },
    ));
    const P = params[0] orelse @compileError("handler params can't be `anytype`");
    if (zx.client.Event.is(P)) return .client_event;
    if (P == zx.client.Action or P == *zx.client.Action) return .client_action;
    if (zx.server.Event.is(P)) return .server_event;
    if (P == zx.server.Action or P == *zx.server.Action or handlers.kind(F) == .action) return .server_action;
    @compileError("`" ++ @typeName(F) ++ "`: the first param must be a zx.client/zx.server Event or Action, " ++
        "or form data followed by bound states, unless every param is bound");
}

/// `handler` with `args` bound after its event (`hooks.bind`).
pub fn bind(comptime handler: anytype, allocator: Allocator, args: anytype) Self {
    const h = comptime fnOf(handler);
    const F = @TypeOf(h);
    const first = comptime firstOf(F, @typeInfo(@TypeOf(args)).@"struct".field_types.len);
    const R = bound.Rest(F, if (first == .none) 0 else 1);
    const rest = bound.pack(allocator, R, F, args);
    return switch (first) {
        .none, .client_event, .client_action => if (is_client)
            clientBound(h, first, R, rest)
        else
            clientStub(),
        .server_event => serverEventStub(h, allocator, bound.collect(allocator, R, rest)),
        .server_action => serverActionStub(h, allocator, bound.collect(allocator, R, rest)),
    };
}

fn fnOf(comptime handler: anytype) FnOf(@TypeOf(handler)) {
    return if (@typeInfo(@TypeOf(handler)) == .pointer) handler.* else handler;
}

fn FnOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .@"fn" => T,
        .pointer => |p| if (@typeInfo(p.child) == .@"fn") p.child else @compileError("expected a handler function, got " ++ @typeName(T)),
        else => @compileError("expected a handler function, got " ++ @typeName(T)),
    };
}

fn clientBound(comptime handler: anytype, comptime first: First, comptime R: type, rest: *const R) Self {
    const n = @typeInfo(R).@"struct".field_types.len;
    const Wrap = struct {
        fn w(ctx: *anyopaque, event: zx.client.Event) void {
            const F = @TypeOf(handler);
            var args: std.meta.ArgsTuple(F) = undefined;
            if (n > 0) {
                // A re-render inside the handler can recycle the arena `rest` lives in.
                const copy = @as(*const R, @ptrCast(@alignCast(ctx))).*;
                const off = if (first == .none) 0 else 1;
                inline for (0..n) |i| args[off + i] = copy[i];
            }
            switch (first) {
                .none => @call(.auto, handler, args),
                .client_event => callFirst(handler, &args, clientEvent(@typeInfo(F).@"fn".param_types[0].?, event)),
                .client_action => {
                    event.preventDefault();
                    callFirst(handler, &args, zx.client.Action.fromEvent(event, zx.allocator));
                },
                else => comptime unreachable,
            }
        }
    };
    return .{ .callback = &Wrap.w, .context = if (n > 0) @ptrCast(@constCast(rest)) else @ptrFromInt(1) };
}

// `event` as the client event type `P` asks for, `Event.Of(T)` read from the DOM.
fn clientEvent(comptime P: type, event: zx.client.Event) Deref(P) {
    const E = Deref(P);
    return if (E == zx.client.Event) event else E.from(event);
}

fn Deref(comptime P: type) type {
    return if (@typeInfo(P) == .pointer) @typeInfo(P).pointer.child else P;
}

/// The `dom` properties a server event param `P` sends.
fn DomOf(comptime P: type) type {
    return @FieldType(Deref(P), "dom");
}

// Passes `value` by value or by pointer, as the handler's first param asks.
fn callFirst(comptime handler: anytype, args: *std.meta.ArgsTuple(@TypeOf(handler)), value: anytype) void {
    if (comptime @typeInfo(@TypeOf(handler)).@"fn".param_types[0].? == @TypeOf(value)) {
        args[0] = value;
        @call(.auto, handler, args.*);
    } else {
        var v = value;
        args[0] = &v;
        @call(.auto, handler, args.*);
    }
}

/// Stateless client form action: fn(*zx.client.Action) void / fn(zx.client.Action) void
pub fn actionClient(comptime handler: anytype) Self {
    const Wrap = struct {
        fn w(_: *anyopaque, event: zx.client.Event) void {
            event.preventDefault();
            var action_ctx = zx.client.Action.fromEvent(event, zx.allocator);
            const params = @typeInfo(@TypeOf(handler)).@"fn".param_types;
            const arg0 = params[0].?;
            if (comptime arg0 == zx.client.Action) {
                handler(action_ctx);
            } else {
                handler(&action_ctx);
            }
        }
    };
    return .{
        .callback = &Wrap.w,
        .context = @as(*anyopaque, @ptrFromInt(1)),
    };
}

/// Minimal server action handler (POSTs to current page).
pub fn actionServer() Self {
    return .{
        .callback = &actionHandler,
        .context = @as(*anyopaque, @ptrFromInt(1)),
    };
}

/// Stamp the attribute site id onto a handler created in `x.Context.attr`.
/// Server handlers keep their registry id and only get a `Context` to carry it.
pub fn stampId(self: *Self, allocator: Allocator, id: zx.x.Id) void {
    self.id = id;
    const sends_to_server = self.action_fn != null or self.server_event_fn != null;
    if (!sends_to_server) {
        self.handler_id = id.short();
        return;
    }
    const hid = self.handler_id;

    if (@intFromPtr(self.context) == 1) {
        // Stateless action/event handler: allocate a Context to carry the id.
        const ec = allocator.create(Context) catch return;
        ec.* = .{ .handler_id = hid, .bound_states = self.bound_states };
        self.context = @ptrCast(ec);
    } else {
        const ec: *Context = @ptrCast(@alignCast(self.context));
        ec.handler_id = hid;
    }
}

pub fn actionHandler(ctx: *anyopaque, event: zx.client.Event) void {
    if (!is_client) return;
    event.preventDefault();
    const target = serverTarget(ctx);
    sendToServer(.action, target, null);
}

/// Sends a server event with its `D` properties, read from the DOM event.
fn eventHandler(comptime D: type) *const fn (*anyopaque, zx.client.Event) void {
    return &struct {
        fn w(ctx: *anyopaque, event: zx.client.Event) void {
            if (comptime (!is_client)) return;
            event.preventDefault();
            var arena: std.heap.ArenaAllocator = .init(zx.allocator);
            defer arena.deinit();
            const dom = encodeDom(D, arena.allocator(), event) catch return;
            sendToServer(.event, serverTarget(ctx), .{ .kind = event.kind(), .dom = .{ .bytes = dom } });
        }
    }.w;
}

fn encodeDom(comptime D: type, a: Allocator, event: zx.client.Event) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(a);
    if (D == zx.server.Event.Dom) {
        const value = event.value();
        defer if (value) |v| zx.allocator.free(v);
        try zxon.serialize(D{ .value = value }, &aw.writer, .{});
    } else {
        try zxon.serialize(event.as(D, a), &aw.writer, .{});
    }
    return aw.written();
}

/// What a server event/action handler sends. Stateless handlers have no `Context`.
fn serverTarget(ctx: *anyopaque) Context {
    if (@intFromPtr(ctx) == 1) return .{ .bound_states = &.{} };
    const ec: *const Context = @ptrCast(@alignCast(ctx));
    return ec.*;
}

/// POST bound states (and, for events, the encoded event) to the current page;
/// the reply carries the states the server changed.
fn sendToServer(kind: handlers.Kind, target: Context, event: ?Payload(zxon.Raw)) void {
    var arena: std.heap.ArenaAllocator = .init(zx.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const id = handlers.idString(target.handler_id);
    const headers = [_]zx.http.Header{
        .{ .name = Constants.handler_id, .value = &id },
        .{ .name = "Content-Type", .value = "application/json" },
    };
    var request: zx.http.Client.FetchOptions = .{ .url = "", .method = .POST, .headers = headers[0..1] };
    var page = pageClient();

    // Stateless actions only notify the server.
    if (kind == .action and target.bound_states.len == 0) return page.fetchThen(request, {}, reloadIfStale);

    const states = encodeStates(a, target.bound_states) catch return;
    var aw = std.Io.Writer.Allocating.init(a);
    const serialized = if (kind == .event)
        zxon.serialize(Payload(zxon.Raw){ .kind = event.?.kind, .dom = event.?.dom, .states = states }, &aw.writer, .{})
    else
        zxon.serialize(states, &aw.writer, .{});
    serialized catch return;
    request.headers = &headers;
    request.payload = aw.written();

    if (target.bound_states.len == 0) return page.fetchThen(request, {}, reloadIfStale);
    // The handler's states live in a render arena; the response may come later.
    const pending = PendingReply.create(target.bound_states) orelse return;
    page.fetchThen(request, pending, PendingReply.apply);
}

/// Client for requests back to the current page (`url = ""`), on the browser's `Io`.
fn pageClient() zx.http.Client {
    return .{ .io = zx.io.Web.io(), .allocator = zx.allocator };
}

fn reloadIfStale(_: void, result: zx.http.Client.Error!zx.http.Client.Result) void {
    const resp = result catch return;
    if (resp.status == .conflict) Client.reloadStale();
}

/// Owns a copy of the bound states until the server's reply is applied to them.
const PendingReply = struct {
    bound_states: []Bound,

    fn create(bound_states: []const Bound) ?*PendingReply {
        const gpa = zx.allocator;
        const reply = gpa.create(PendingReply) catch return null;
        reply.bound_states = gpa.dupe(Bound, bound_states) catch {
            gpa.destroy(reply);
            return null;
        };
        return reply;
    }

    fn apply(reply: *PendingReply, result: zx.http.Client.Error!zx.http.Client.Result) void {
        const gpa = zx.allocator;
        defer {
            gpa.free(reply.bound_states);
            gpa.destroy(reply);
        }
        reloadIfStale({}, result);
        const resp = result catch return;
        applyChanges(reply.bound_states, resp.body) catch {};
    }
};
