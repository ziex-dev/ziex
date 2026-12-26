//! Comptime validation of route module exports: `page`, `layout`, `notfound`,
//! `error`, `route` and `proxy` files. Errors name the route, the module and the
//! declaration, and show the expected signature:
//!
//!   /about: `pages.about.page.Page` must take `zx.Page` first; expected `pub fn Page(page: zx.Page) zx.Component`
const std = @import("std");
const zx = @import("../../root.zig");

const schema = @import("../core/App/Router/schema.zig");

const Component = zx.Component;

pub fn page(comptime path: []const u8, comptime M: type) void {
    const sig = "pub fn Page(page: zx.Page) zx.Component";
    if (!@hasDecl(M, "Page") and @hasDecl(M, "render")) return structPage(path, M);
    const f = required(path, M, "Page", sig);
    // `pub fn Page() zx.Component` is a comptime page, built once by the compiler.
    if (f.param_types.len == 0) return returns(path, M, "Page", sig, f, .component_or_error);
    params(path, M, "Page", sig, f, 1, 3);
    first(path, M, "Page", sig, f, zx.Page, "zx.Page");
    returns(path, M, "Page", sig, f, .component_or_error);
}

/// A file struct page (e.g. MDZX): `init(ctx)` builds it, or `.{}` when every field has a default.
fn structPage(comptime path: []const u8, comptime M: type) void {
    const sig = "pub fn init(page: zx.Page) !@This()";
    if (optional(path, M, "init", sig)) |f| {
        params(path, M, "init", sig, f, 1, 1);
        first(path, M, "init", sig, f, zx.Page, "zx.Page");
        const R = f.return_type orelse fail(path, M, "init", sig, "must not have a generic return type");
        const payload = if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
        if (payload != M) fail(path, M, "init", sig, "must return `@This()` or `!@This()`, got `" ++ label(R) ++ "`");
        return;
    }
    const info = @typeInfo(M).@"struct";
    for (info.field_names, info.field_attrs) |name, attrs| {
        if (attrs.default_value_ptr == null) fail(path, M, "init", sig, "is missing; field `" ++ name ++ "` has no default, so the page needs `init` (or `Page`) to fill it");
    }
}

pub fn layout(comptime path: []const u8, comptime M: type) void {
    const sig = "pub fn Layout(layout: zx.Layout, children: zx.Component) zx.Component";
    const f = required(path, M, "Layout", sig);
    // `pub fn Layout(children: zx.Component) zx.Component` is a comptime layout.
    if (f.param_types.len == 1 and f.param_types[0] == Component) return returns(path, M, "Layout", sig, f, .component);
    params(path, M, "Layout", sig, f, 2, 4);
    first(path, M, "Layout", sig, f, zx.Layout, "zx.Layout");
    if (f.param_types[1] != Component) fail(path, M, "Layout", sig, "must take `zx.Component` children second");
    returns(path, M, "Layout", sig, f, .component);
}

pub fn notfound(comptime path: []const u8, comptime M: type) void {
    const sig = "pub fn NotFound(page: zx.Page) zx.Component";
    const f = optional(path, M, "NotFound", sig) orelse return;
    params(path, M, "NotFound", sig, f, 1, 1);
    first(path, M, "NotFound", sig, f, zx.Page, "zx.Page");
    returns(path, M, "NotFound", sig, f, .component);
}

pub fn @"error"(comptime path: []const u8, comptime M: type) void {
    const sig = "pub fn Error(page: zx.Page, err: anyerror) zx.Component";
    const f = optional(path, M, "Error", sig) orelse return;
    if (f.param_types.len == 1) fail(path, M, "Error", sig, "now takes the error as its second parameter");
    params(path, M, "Error", sig, f, 2, 2);
    first(path, M, "Error", sig, f, zx.Page, "zx.Page");
    if (f.param_types[1] != anyerror) fail(path, M, "Error", sig, "must take `anyerror` second");
    returns(path, M, "Error", sig, f, .component);
}

pub fn route(comptime path: []const u8, comptime M: type) void {
    @setEvalBranchQuota(100_000);
    for (@typeInfo(M).@"struct".decl_names) |name| {
        // `Route` catch-all, the standard methods and custom ALL-CAPS methods.
        if (std.mem.eql(u8, name, "Route") or isAllUpper(name)) {
            const f = fnInfo(@TypeOf(@field(M, name))) orelse continue;
            const sig = "pub fn " ++ name ++ "(route: zx.Route) !void";
            var schemas: usize = 0;
            for (f.param_types) |maybe| {
                const P = maybe orelse fail(path, M, name, sig, "must not take a generic parameter");
                if (schema.isSchema(P)) schemas += 1;
                const Child = switch (@typeInfo(P)) {
                    .pointer => |p| p.child,
                    .optional => |o| o.child,
                    else => continue,
                };
                if (schema.isSchema(Child)) fail(path, M, name, sig, "must take `zx.Route.Schema` by value");
            }
            if (schemas > 1) fail(path, M, name, sig, "must take one `zx.Route.Schema`");
            // The schema holds the route, so it can come first in its place.
            const schema_first = f.param_types.len > 0 and schema.isSchema(f.param_types[0].?);
            params(path, M, name, sig, f, 1, if (schema_first) 3 else 3 + schemas);
            for (f.param_types[1..]) |P| if (P == zx.Route) fail(path, M, name, sig, "must take `zx.Route` first");
            if (!schema_first) first(path, M, name, sig, f, zx.Route, "zx.Route");
            returns(path, M, name, sig, f, .void_or_error);
        }
    }

    socket(path, M, "Socket", "pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message, data: T) !void", .void_or_error);
    socket(path, M, "SocketOpen", "pub fn SocketOpen(socket: zx.Route.Socket, data: T) !void", .void_or_error);
    socket(path, M, "SocketClose", "pub fn SocketClose(socket: zx.Route.Socket, data: T) void", .void);
}

pub fn proxy(comptime path: []const u8, comptime M: type) void {
    for ([_][]const u8{ "Proxy", "PageProxy", "RouteProxy" }) |name| {
        const sig = "pub fn " ++ name ++ "(proxy: *zx.Proxy) !void";
        const f = optional(path, M, name, sig) orelse continue;
        params(path, M, name, sig, f, 1, 1);
        first(path, M, name, sig, f, *zx.Proxy, "*zx.Proxy");
        returns(path, M, name, sig, f, .void_or_error);
    }
}

// Handlers may leave out the trailing `data`, the value given to `upgrade`.
fn socket(
    comptime path: []const u8,
    comptime M: type,
    comptime name: []const u8,
    comptime sig: []const u8,
    comptime ret: Return,
) void {
    const f = optional(path, M, name, sig) orelse return;
    const takes_message = std.mem.eql(u8, name, "Socket");
    const min = if (takes_message) 2 else 1;
    const n = f.param_types.len;
    if (n < min or n > min + 1)
        fail(path, M, name, sig, std.fmt.comptimePrint("must take {d}-{d} parameters (data is optional), got {d}", .{ min, min + 1, n }));
    first(path, M, name, sig, f, zx.Route.Socket, "zx.Route.Socket");
    if (takes_message and f.param_types[1] != zx.Route.Socket.Message)
        fail(path, M, name, sig, "must take `zx.Route.Socket.Message` second");
    if (n > min and f.param_types[min] == null) fail(path, M, name, sig, "must not take generic data");
    returns(path, M, name, sig, f, ret);
}

const Return = enum { component, component_or_error, void, void_or_error };

fn required(comptime path: []const u8, comptime M: type, comptime name: []const u8, comptime sig: []const u8) std.lang.Type.Fn {
    if (!@hasDecl(M, name)) {
        // `pub fn page(...)` instead of `Page` is almost always a casing slip.
        const lower: []const u8 = &([_]u8{std.ascii.toLower(name[0])} ++ name[1..].*);
        fail(path, M, name, sig, if (@hasDecl(M, lower)) "is missing (found `" ++ lower ++ "`; names are case-sensitive)" else "is missing or not `pub`");
    }
    return fnInfo(@TypeOf(@field(M, name))) orelse fail(path, M, name, sig, "must be a function");
}

fn optional(comptime path: []const u8, comptime M: type, comptime name: []const u8, comptime sig: []const u8) ?std.lang.Type.Fn {
    if (!@hasDecl(M, name)) return null;
    return fnInfo(@TypeOf(@field(M, name))) orelse fail(path, M, name, sig, "must be a function");
}

fn params(
    comptime path: []const u8,
    comptime M: type,
    comptime name: []const u8,
    comptime sig: []const u8,
    comptime f: std.lang.Type.Fn,
    comptime min: usize,
    comptime max: usize,
) void {
    const n = f.param_types.len;
    if (n >= min and n <= max) return;
    const range = if (min == max)
        std.fmt.comptimePrint("{d}", .{min})
    else
        std.fmt.comptimePrint("{d}-{d}", .{ min, max });
    const note = if (min == max) "" else " (app and state are optional)";
    fail(path, M, name, sig, std.fmt.comptimePrint("must take {s} parameters{s}, got {d}", .{ range, note, n }));
}

fn first(
    comptime path: []const u8,
    comptime M: type,
    comptime name: []const u8,
    comptime sig: []const u8,
    comptime f: std.lang.Type.Fn,
    comptime T: type,
    comptime t_name: []const u8,
) void {
    const P = f.param_types[0] orelse fail(path, M, name, sig, "must not take a generic context");
    if (P != T) fail(path, M, name, sig, "must take `" ++ t_name ++ "` first, got `" ++ label(P) ++ "`");
}

fn returns(
    comptime path: []const u8,
    comptime M: type,
    comptime name: []const u8,
    comptime sig: []const u8,
    comptime f: std.lang.Type.Fn,
    comptime ret: Return,
) void {
    const R = f.return_type orelse fail(path, M, name, sig, "must not have a generic return type");
    const payload = switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
    const ok = switch (ret) {
        .component => R == Component,
        .component_or_error => payload == Component,
        .void => R == void,
        .void_or_error => payload == void,
    };
    if (!ok) fail(path, M, name, sig, "must return `" ++ switch (ret) {
        .component => "zx.Component",
        .component_or_error => "zx.Component` or `!zx.Component",
        .void => "void",
        .void_or_error => "void` or `!void",
    } ++ "`, got `" ++ label(R) ++ "`");
}

// User-facing names for framework types; `!T` for inferred error sets.
fn label(comptime T: type) []const u8 {
    if (@typeInfo(T) == .error_union) return "!" ++ label(@typeInfo(T).error_union.payload);
    if (@typeInfo(T) == .pointer) return "*" ++ label(@typeInfo(T).pointer.child);
    const known = .{
        .{ zx.Page, "zx.Page" },
        .{ zx.Route, "zx.Route" },
        .{ zx.Route.Socket, "zx.Route.Socket" },
        .{ zx.Route.Socket.Message, "zx.Route.Socket.Message" },
        .{ zx.Proxy, "zx.Proxy" },
        .{ Component, "zx.Component" },
    };
    inline for (known) |k| if (T == k[0]) return k[1];
    return @typeName(T);
}

fn fnInfo(comptime T: type) ?std.lang.Type.Fn {
    return switch (@typeInfo(T)) {
        .@"fn" => |f| f,
        else => null,
    };
}

fn isAllUpper(comptime name: []const u8) bool {
    for (name) |c| if (!std.ascii.isUpper(c) and c != '_') return false;
    return name.len > 0;
}

fn fail(
    comptime path: []const u8,
    comptime M: type,
    comptime name: []const u8,
    comptime sig: []const u8,
    comptime problem: []const u8,
) noreturn {
    @compileError(path ++ ": `" ++ @typeName(M) ++ "." ++ name ++ "` " ++ problem ++ "; expected `" ++ sig ++ "`");
}
