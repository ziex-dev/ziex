//! Static registry of server actions and events, built at comptime from `app.modules`.
//!
//! Every `pub fn` returning `void` with a server handler signature in a listed
//! module is an endpoint, callable from any route. Its key hashes the module
//! path, decl name and signature, so the server and the browser agree without
//! runtime state. Handlers declared in a `.zig` file are registered by
//! re-exporting them from a `.zx` file: `pub const save = handlers.save;`.
//!
//! On the wire an id is `<build>-<key>` (`IdString`): a request from another
//! build is stale, and the client reloads instead of calling the wrong handler.
const std = @import("std");
const zx = @import("../../root.zig");
const app = @import("app");

const Action = zx.server.Action;
const Event = zx.server.Event;
const StateContext = zx.StateContext;
const ClientAction = zx.client.Action;
const ClientEvent = zx.client.Event;
const File = @import("../core/http/File.zig");

pub const ActionFn = *const fn (*Action) void;
pub const EventFn = *const fn (*Event) void;

pub const Kind = enum { action, event };

/// Identifies the build, so ids from another deploy are rejected; see `InitOptions.skew`.
pub const build_id: u32 = if (@hasDecl(app, "build_id")) app.build_id else 0;
pub const build_hex = std.fmt.comptimePrint("{x:0>8}", .{build_id});

/// A handler id on the wire: `<build>-<key>`, each 8 lowercase hex digits.
pub const IdString = [17]u8;

/// Formats an `id`. It carries its build, so this needs no `app` module.
pub fn idString(handler_id: u64) IdString {
    var out: IdString = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>8}-{x:0>8}", .{ handler_id >> 32, @as(u32, @truncate(handler_id)) }) catch unreachable;
    return out;
}

/// The key of an id from this build; null for another build's or a malformed one.
pub fn parseId(wire: []const u8) ?u32 {
    if (wire.len != @sizeOf(IdString) or wire[8] != '-') return null;
    if (parseHex(wire[0..8]) != build_id) return null;
    return parseHex(wire[9..17]);
}

// Stricter than `std.fmt.parseInt`: exactly lowercase hex digits.
fn parseHex(digits: *const [8]u8) ?u32 {
    var value: u32 = 0;
    for (digits) |c| value = value << 4 | switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => return null,
    };
    return value;
}

// `.{ .{ "path.zig", module, has_client_components }, ... }`, generated into `app.zig`.
const modules = if (@hasDecl(app, "modules")) app.modules else .{};

const components = if (@hasDecl(app, "components")) app.components else .{};

// The browser build only compiles modules rendering or defining `@client`
// components, so it resolves ids from those alone; any id of a handler
// dispatches on the server.
fn scanned(comptime m: anytype) bool {
    return zx.platform.role != .client or m[2] or definesClient(m[1]);
}

// Whether `M` declares a `@client` component rendered from another module.
fn definesClient(comptime M: type) bool {
    for (components) |c| {
        if (!@hasDecl(M, c.name)) continue;
        for (modules) |r| {
            if (!r[2] or !std.mem.eql(u8, r[0], c.path) or !@hasDecl(r[1], c.name)) continue;
            if (Key(@field(M, c.name)) == Key(@field(r[1], c.name))) return true;
        }
    }
    return false;
}

/// Whether `F` is a server action or event handler, by signature.
pub fn kind(comptime F: type) ?Kind {
    return comptime kindOf(F);
}

fn kindOf(comptime F: type) ?Kind {
    const info = switch (@typeInfo(F)) {
        .@"fn" => |f| f,
        else => return null,
    };
    if (info.is_generic or info.return_type != void) return null;
    const params = info.param_types;
    if (params.len == 0 or params.len > 2) return null;
    const arg = params[0] orelse return null;

    if (params.len == 2) {
        if (params[1] != *StateContext) return null;
        return if (arg == Action or isFormData(arg)) .action else null;
    }
    if (arg == *Action or arg == Action or arg == *Action.Stateful) return .action;
    if (arg == *Event or arg == Event or arg == *Event.Stateful) return .event;
    // `fn(struct { ... }) void` receives typed form data.
    return if (isFormData(arg)) .action else null;
}

// A struct `ctx.data()` can decode: one or more string, bool, int, float or file fields.
fn isFormData(comptime T: type) bool {
    const info = switch (@typeInfo(T)) {
        .@"struct" => |s| s,
        else => return false,
    };
    if (info.is_tuple or info.field_types.len == 0) return false;
    for (info.field_types) |F| {
        const V = switch (@typeInfo(F)) {
            .optional => |o| o.child,
            else => F,
        };
        switch (@typeInfo(V)) {
            .bool, .int, .float => {},
            else => if (V != []const u8 and V != File) return false,
        }
    }
    return true;
}

/// The id of `handler`: this build in the high half, its `key` in the low half.
pub fn id(comptime handler: anytype) u64 {
    return comptime @as(u64, build_id) << 32 | key(handler);
}

/// The registered key of `handler`; a compile error when it is not registered.
pub fn key(comptime handler: anytype) u32 {
    return comptime find(fnOf(handler));
}

fn find(comptime h: anytype) u32 {
    @setEvalBranchQuota(100_000);
    for (modules) |m| {
        if (!scanned(m)) continue;
        for (@typeInfo(m[1]).@"struct".decl_names) |name| {
            const T = @TypeOf(@field(m[1], name));
            if (kind(T) == null or T != @TypeOf(h)) continue;
            if (Key(@field(m[1], name)) == Key(h)) return hash(m[0], name, T);
        }
    }
    @compileError("server handler `" ++ @typeName(@TypeOf(h)) ++ "` is not registered: declare it as a `pub fn` " ++
        "in a .zx file, or re-export it there with `pub const name = module.name;` " ++
        "(in a `@client` component's own .zx file when bound from one)");
}

/// The action registered under `handler_key`, if any.
pub fn action(handler_key: u32) ?ActionFn {
    @setEvalBranchQuota(1_000_000);
    inline for (modules) |m| {
        inline for (comptime @typeInfo(m[1]).@"struct".decl_names) |name| {
            if (comptime kind(@TypeOf(@field(m[1], name))) == .action) {
                if (handler_key == comptime hash(m[0], name, @TypeOf(@field(m[1], name)))) return comptime actionFn(@field(m[1], name));
            }
        }
    }
    return null;
}

/// The event registered under `handler_key`, if any.
pub fn event(handler_key: u32) ?EventFn {
    @setEvalBranchQuota(1_000_000);
    inline for (modules) |m| {
        inline for (comptime @typeInfo(m[1]).@"struct".decl_names) |name| {
            if (comptime kind(@TypeOf(@field(m[1], name))) == .event) {
                if (handler_key == comptime hash(m[0], name, @TypeOf(@field(m[1], name)))) return comptime eventFn(@field(m[1], name));
            }
        }
    }
    return null;
}

/// Adapts any action signature to `fn(*Action) void`.
pub fn actionFn(comptime handler: anytype) ActionFn {
    const h = fnOf(handler);
    const params = @typeInfo(@TypeOf(h)).@"fn".param_types;
    const arg = params[0].?;

    if (params.len == 2) return &struct {
        fn w(ctx: *Action) void {
            const sc = StateContext.init(ctx.arena, ctx._internal.inputs orelse &.{}) orelse return;
            ctx._internal.state_ctx = sc;
            if (comptime arg == Action) h(ctx.*, sc) else h(ctx.data(arg), sc);
        }
    }.w;
    if (arg == *Action) return &h;
    if (arg == Action) return &struct {
        fn w(ctx: *Action) void {
            h(ctx.*);
        }
    }.w;
    if (arg == *Action.Stateful) return &struct {
        fn w(ctx: *Action) void {
            const sc = StateContext.init(ctx.arena, ctx._internal.inputs orelse &.{}) orelse return;
            ctx._internal.state_ctx = sc;
            var sf = Action.Stateful{ .inner = ctx };
            h(&sf);
        }
    }.w;
    return &struct {
        fn w(ctx: *Action) void {
            h(ctx.data(arg));
        }
    }.w;
}

/// Adapts any event signature to `fn(*Event) void`.
pub fn eventFn(comptime handler: anytype) EventFn {
    const h = fnOf(handler);
    const arg = @typeInfo(@TypeOf(h)).@"fn".param_types[0].?;

    if (arg == *Event) return &h;
    if (arg == Event) return &struct {
        fn w(ctx: *Event) void {
            h(ctx.*);
        }
    }.w;
    return &struct {
        fn w(ctx: *Event) void {
            const sc = StateContext.init(ctx.arena, ctx._internal.payload.states) orelse return;
            ctx._internal.state_ctx = sc;
            var sf = Event.Stateful{ .inner = ctx };
            h(&sf);
        }
    }.w;
}

fn fnOf(comptime handler: anytype) FnOf(@TypeOf(handler)) {
    return if (@typeInfo(@TypeOf(handler)) == .pointer) handler.* else handler;
}

fn FnOf(comptime T: type) type {
    return if (@typeInfo(T) == .pointer) @typeInfo(T).pointer.child else T;
}

// Identity of a function without analyzing its body (which may be server-only).
fn Key(comptime f: anytype) type {
    return struct {
        const fun = f;
    };
}

// Always evaluated at comptime by its callers. The signature is part of the key,
// so a changed handler contract gets a new id even within one build.
fn hash(comptime path: []const u8, comptime name: []const u8, comptime F: type) u32 {
    @setEvalBranchQuota(100_000);
    var h: std.hash.Fnv1a_32 = .init();
    h.update(path ++ ":" ++ name);
    for (@typeInfo(FnOf(F)).@"fn".param_types) |P| {
        // Form data by shape; contexts by name.
        h.update(if (isFormData(P.?)) &std.mem.toBytes(zx.util.zxon.schema(P.?).hash) else @typeName(P.?));
    }
    return h.final();
}
