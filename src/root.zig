/// Ziex - A full-stack web framework for Zig
/// This module provides the core component system, rendering engine, and utilities
const zx = @This();

const std = @import("std");
const builtin = @import("builtin");

const plfm = @import("platform.zig");

const reactivity = @import("runtime/client/reactivity.zig");
const app_mod = @import("runtime/core/App.zig");

// -- Build System --- //
pub const Build = @import("Build.zig");

// -- Testing --- //
pub const testing = @import("testing.zig");

// -- Core -- //
pub const Component = @import("component.zig").Component;
pub const Element = @import("component.zig").Element;

// Internal - Used by the .zx to .zig transpiler
pub const x = @import("x.zig");
pub const info = @import("zx_info");

// --- Aliases --- //
pub const Allocator = std.mem.Allocator;
pub const Init = switch (builtin.os.tag) {
    .freestanding => std.process.Init.Minimal,
    else => std.process.Init,
};

pub const App = app_mod;

// --- Namespaces --- //
pub const client = @import("runtime/client.zig");
pub const server = @import("runtime/server.zig");
/// Typed DOM event data and `Kind`, shared by `zx.client.Event` and `zx.server.Event`.
pub const event = @import("runtime/core/event.zig");
pub const util = @import("util.zig");
pub const heap = @import("heap.zig");

// --- Reactivity --- //
pub const EventHandler = @import("runtime/core/EventHandler.zig");
pub const ActionHandle = @import("runtime/core/ActionHandle.zig");
const state = @import("runtime/core/state.zig");
pub const State = state.State;
pub const States = state.States;

// --- Handler arguments --- //
pub const Page = @import("runtime/core/App/Router/Page.zig");
pub const Layout = @import("runtime/core/App/Router/Layout.zig");
pub const Route = @import("runtime/core/App/Router/Route.zig");
pub const Proxy = @import("runtime/core/App/Router/Proxy.zig");
pub const Hooks = @import("runtime/core/Hooks.zig");
pub const Static = @import("runtime/core/App/Router/Static.zig");

// --- Deprecated: old names, to be removed --- //
pub const PageOptions = @compileError("zx.PageOptions is gone: use `zx.Page.Options`");
pub const LayoutOptions = @compileError("zx.LayoutOptions is gone: use `zx.Layout.Options`");
pub const NotFoundOptions = @compileError("zx.NotFoundOptions is gone: use `zx.Page.Options`");
pub const ErrorOptions = @compileError("zx.ErrorOptions is gone: error pages take no options");
pub const RouteOptions = @compileError("zx.RouteOptions is gone: use `zx.Route.Options`");
pub const PageData = @compileError("zx.PageData is gone: use `zx.Page.Store`");
pub const PageContext = @compileError("zx.PageContext is gone: use `zx.Page`");
pub const LayoutContext = @compileError("zx.LayoutContext is gone: use `zx.Layout`");
pub const NotFoundContext = @compileError("zx.NotFoundContext is gone: use `zx.Page`");
pub const ErrorContext = @compileError("zx.ErrorContext is gone: use `pub fn Error(page: zx.Page, err: anyerror) zx.Component`");
pub const RouteContext = @compileError("zx.RouteContext is gone: use `zx.Route`");
pub const ProxyContext = @compileError("zx.ProxyContext is gone: use `zx.Proxy`");
pub const SocketMessage = @compileError("zx.SocketMessage is gone: use `pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message, data: T) !void`, `data` optional");
pub const SocketOpen = @compileError("zx.SocketOpen is gone: use `pub fn SocketOpen(socket: zx.Route.Socket, data: T) !void`, `data` optional");
pub const SocketClose = @compileError("zx.SocketClose is gone: use `pub fn SocketClose(socket: zx.Route.Socket, data: T) void`, `data` optional");
pub const SocketContext = @compileError("zx.SocketContext is gone: use `pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message, data: T) !void`, `data` optional");
pub const SocketOpenContext = @compileError("zx.SocketOpenContext is gone: use `pub fn SocketOpen(socket: zx.Route.Socket, data: T) !void`, `data` optional");
pub const SocketCloseContext = @compileError("zx.SocketCloseContext is gone: use `pub fn SocketClose(socket: zx.Route.Socket, data: T) void`, `data` optional");
pub const StaticParams = @compileError("zx.StaticParams is gone: use `zx.Static.Params`");
pub const StaticParam = @compileError("zx.StaticParam is gone: use `zx.Static.Param`");
pub const StaticFn = @compileError("zx.StaticFn is gone: use `zx.Static.Fn`");
pub const StaticContext = @compileError("zx.StaticContext is gone: use `zx.Static`");
pub const ComponentCtx = @compileError("zx.ComponentCtx is gone: use `pub fn componentName(allocator: zx.Allocator, hooks: *zx.Hooks, props: struct { struct }) zx.Component` to split the function parameters into its allocator, hooks and props. See [example](https://github.com/ziex-dev/ziex/compare/78ebd90..b8864e3) at templates/_base/app/pages/client.zx"); // Github doesnt load the file when asking for it directly through its id (#diff-36acf2caf8f2e0b4f208c56a47ea05da8300cc8e4695892f9765da06c396b524L3). This is the closest I can manage so far.
pub const ComponentContext = @compileError("zx.ComponentContext is gone: use `pub fn componentName(allocator: zx.Allocator, hooks: *zx.Hooks, props: struct { struct }) zx.Component` to  split the function parameters into its allocator, hooks and props. See [example](https://github.com/ziex-dev/ziex/compare/f80c5ad..b8864e3) at templates/_base/app/pages/client.zx");
pub const StateContext = @compileError("zx.StateContext is gone: bind states with `hooks.bind(f, .{state})`");

pub const attr = @import("attributes.zig").builtin;
pub const Platform = plfm.Platform;

// --- Routing --- //
pub const Router = app_mod.Router;

// --- Storage --- //
pub const Db = @import("runtime/core/Db.zig");
pub const Kv = @import("runtime/core/Kv.zig");
pub const Bucket = @import("runtime/core/Bucket.zig");
pub const Worker = @import("runtime/core/Worker.zig");

// Proxies in the main client wasm; direct calls on the server and inside the worker itself.
const worker_proxy = platform.hasDom();

// Runs `M`'s `pub fn`s (e.g. `@import("worker.zig")`) in its own browser Worker.
// `pub const options: zx.Worker.Options` in `M` picks waiting or callback calls.
pub fn worker(comptime M: type) @TypeOf(if (worker_proxy) Worker.proxy(M, workerUrl(M)) else Worker.direct(M)) {
    return if (worker_proxy) Worker.proxy(M, workerUrl(M)) else Worker.direct(M);
}

// Generated by the build from each worker's installed asset (`worker.<hash>.wasm`).
fn workerUrl(comptime M: type) []const u8 {
    return @import("zx_worker_assets").href(@typeName(M));
}

pub const Wire = @import("runtime/core/Wire.zig");
pub const Cache = @import("runtime/core/Cache.zig");
pub const Ai = @import("runtime/core/Ai.zig");
pub const Flag = @import("runtime/core/Flag.zig");
pub const Auth = @import("runtime/core/Auth.zig");
pub const Email = @import("runtime/core/Email.zig");
pub const Secrets = @import("runtime/core/Secrets.zig");
pub const Telemetry = @import("runtime/core/Telemetry.zig");

pub var db: Db = .failing;
pub var kv: Kv = .failing;
pub var bucket: Bucket = .failing;
pub var cache: Cache = .failing;
pub var ai: Ai = .failing;
pub var flag: Flag = .failing;
pub var email: Email = .failing;
pub var secrets: Secrets = .failing;
pub var telemetry: Telemetry = .none;

// --- Net --- //
pub const http = @import("runtime/core/http.zig");
pub const websocket = @import("runtime/core/websocket.zig");
pub const mcp = @import("runtime/core/mcp.zig");

// --- Values --- //
pub const allocator = app_mod.allocator;
pub const io = @import("runtime/core/io.zig");
pub const platform: Platform = plfm.platform;
pub const std_options = @import("runtime/core/std_options.zig").std_options;

// --- Styling --- //
pub const style = @import("style/root.zig");
pub const Style = style.Style;
