const std = @import("std");
const builtin = @import("builtin");

const zx = @import("root.zig");
const prp = @import("util/props.zig");
const html = @import("util/html.zig");
const ssr = @import("runtime/server/render.zig");

const Allocator = std.mem.Allocator;

const is_debug = builtin.optimize == .debug;

pub const Component = union(enum) {
    none,
    text: []const u8,
    element: Element,
    /// Boxed: a `Fn` is ~3× an `Element`, and every child slot and
    /// vnode would otherwise pay for it.
    @"fn": *const Fn,

    // Markup prop of a comptime component, e.g. `children: zx.Component.Slot`.
    // The component is built at compile time with a hole here, filled with the
    // runtime markup on each render. It can be rendered, not inspected.
    pub const Slot = struct {
        inner: Component = .none,
    };

    pub const Fn = struct {
        pub const Section = ssr.Section;

        pub const VTable = struct {
            call: *const fn (data: ?*const anyopaque, allocator: Allocator, owner_id: ?[]const u8, section: ?*Section, io: ?std.Io) anyerror!Component,
            destroy: *const fn (data: ?*const anyopaque, allocator: Allocator) void,
            // Props and key are comptime data, never freed.
            static: bool = false,
        };

        /// DevTool related debug information
        pub const Dev = struct {
            dump_props: *const fn (allocator: Allocator, data: ?*const anyopaque) ?[]const u8 = undefined,
            source_file: ?[]const u8 = null,
            source_line: u32 = 0,
        };

        /// Client-island hydration boundary (null = plain server/client component).
        pub const Island = struct {
            id: []const u8,
            /// Pre-serialized ZXON props for the hydration marker.
            props: ?[]const u8 = null,
        };

        vtable: *const VTable,
        data: ?*const anyopaque,

        dev: if (is_debug) Dev else void = if (is_debug) .{} else {},

        id: zx.x.Id = .undef,
        allocator: Allocator,
        island: ?Island = null,
        caching: ?zx.attr.Caching = null,
        // Of the props' contents, set with `caching`; null when they can't be hashed.
        props_hash: ?[16]u8 = null,
        async: zx.attr.Async = .sync,
        fallback: ?*const Component = null,

        name: []const u8,
        key: ?[]const u8 = null,

        /// What a component function asks for, in the fixed order
        /// `allocator, io, hooks, props, children`; each is optional.
        /// A struct component's `render` takes its props first, as `self`.
        pub const Signature = struct {
            pub const Kind = enum { allocator, io, hooks, props, children };

            kinds: []const Kind,
            Props: ?type = null,

            pub fn of(comptime func: anytype) Signature {
                const F = @TypeOf(func);
                if (@typeInfo(F) != .@"fn") @compileError("a component must be a function, found `" ++ @typeName(F) ++ "`");
                const params = @typeInfo(F).@"fn".param_types;
                const Self = if (params.len > 0) SelfOf(params[0]) else null;
                var kinds: [params.len]Kind = undefined;
                var Props: ?type = null;
                for (params, 0..) |maybe_t, i| {
                    const T = maybe_t orelse @compileError(bad(F, "parameters can't be `anytype`"));
                    kinds[i] = if (T == Allocator)
                        .allocator
                    else if (T == std.Io)
                        .io
                    else if (T == *zx.Hooks)
                        .hooks
                    else if (T == zx.Hooks or T == *const zx.Hooks)
                        @compileError(bad(F, "take hooks as `hooks: *zx.Hooks`"))
                    else if (T == Component)
                        .children
                    else blk: {
                        if (Self != null and i > 0) @compileError(bad(F, "a struct component's props are its fields"));
                        Props = Self orelse T;
                        break :blk .props;
                    };
                    const after_self = Self != null and i == 1;
                    if (i > 0 and !after_self and @backingInt(kinds[i]) <= @backingInt(kinds[i - 1]))
                        @compileError(bad(F, "parameters must be in the order `allocator, io, hooks, props, children` (each optional, at most once)"));
                }
                const final = kinds;
                const sig: Signature = .{ .kinds = &final, .Props = Props };
                // Without an allocator nothing can be rendered, so `io` and `hooks` would be dead weight.
                if (!sig.has(.allocator)) for ([_]Kind{ .io, .hooks }) |k| if (sig.has(k))
                    @compileError(bad(F, "takes `" ++ @tagName(k) ++ "` but no allocator: add `allocator: zx.Allocator` as the first parameter"));
                return sig;
            }

            fn SelfOf(comptime First: ?type) ?type {
                const T = First orelse return null;
                const S = if (@typeInfo(T) == .pointer) @typeInfo(T).pointer.child else T;
                if (S == Component or S == zx.Hooks) return null;
                return if (@typeInfo(S) == .@"struct" and @hasDecl(S, "render")) S else null;
            }

            pub fn has(comptime self: Signature, comptime kind: Kind) bool {
                for (self.kinds) |k| if (k == kind) return true;
                return false;
            }

            /// Only props (or nothing): built at compile time.
            pub fn isComptime(comptime self: Signature) bool {
                for (self.kinds) |k| if (k != .props) return false;
                return true;
            }

            fn bad(comptime F: type, comptime msg: []const u8) []const u8 {
                return "component `" ++ @typeName(F) ++ "`: " ++ msg;
            }
        };

        // What a component's `Fn` keeps between calls; fields it doesn't ask for are `void`.
        pub fn Data(comptime sig: Signature) type {
            return struct {
                props: if (sig.Props) |P| P else void,
                children: if (sig.has(.children)) Component else void,
                hooks: if (sig.has(.hooks)) zx.Hooks else void,
            };
        }

        fn childrenOf(props: anytype) Component {
            if (!@hasField(@TypeOf(props), "children")) return .none;
            const c = props.children;
            return if (@typeInfo(@TypeOf(c)) == .optional) c orelse .none else c;
        }

        pub fn init(comptime func: anytype, name: []const u8, allocator: Allocator, props: anytype) Fn {
            const sig = comptime Signature.of(func);
            const D = Data(sig);
            const data: ?*const anyopaque = if (@sizeOf(D) == 0) null else blk: {
                const d = allocator.create(D) catch @panic("OOM");
                d.* = .{
                    .props = if (sig.Props) |P| prp.coerce(P, props) else {},
                    .children = if (comptime sig.has(.children)) childrenOf(props) else {},
                    .hooks = if (comptime sig.has(.hooks)) zx.Hooks{ .allocator = allocator } else {},
                };
                break :blk d;
            };

            const W = Wrapper(func);

            return .{
                .data = data,
                .vtable = &W.vtable,
                .allocator = allocator,
                .name = name,
                .key = keyFromProps(allocator, props),
                .dev = if (comptime is_debug) .{ .dump_props = W.dumpPropsImpl } else {},
            };
        }

        // Like `init` for a component taking only props (and allocator/io), but with
        // comptime-known props and key: both live in rodata, so nothing is allocated or freed for them.
        pub fn initStatic(comptime func: anytype, name: []const u8, allocator: Allocator, comptime props: anytype, comptime key: ?[]const u8) Fn {
            const sig = comptime Signature.of(func);
            comptime if (sig.has(.hooks) or sig.has(.children)) @compileError("initStatic: hooks and children are per instance");
            const Static = struct {
                const value: Data(sig) = .{ .props = props, .children = {}, .hooks = {} };
            };
            const W = Wrapper(func);
            return .{
                .data = &Static.value,
                .vtable = &W.static_vtable,
                .allocator = allocator,
                .name = name,
                .key = key,
                .dev = if (comptime is_debug) .{ .dump_props = W.dumpPropsImpl } else {},
            };
        }

        pub fn propsHash(self: Fn, comptime func: anytype) [16]u8 {
            const sig = comptime Signature.of(func);
            return if (sig.Props == null) prp.hash({}) else prp.hash(Wrapper(func).dataOf(self.data).props);
        }

        // Normalize any return type (Component, ?Component, !Component, !?Component) to anyerror!Component
        pub fn normalize(result: anytype) anyerror!Component {
            const T = @TypeOf(result);
            if (T == Component) return result;
            if (@typeInfo(T) == .optional) return result orelse .none;
            if (@typeInfo(T) == .error_union) {
                const payload = try result;
                if (@typeInfo(@TypeOf(payload)) == .optional) return payload orelse .none;
                return payload;
            }
            return result;
        }

        fn Wrapper(comptime func: anytype) type {
            const sig = comptime Signature.of(func);
            const D = Data(sig);

            return struct {
                const empty = struct {
                    var value: D = undefined;
                };

                fn dataOf(erased: ?*const anyopaque) *D {
                    if (comptime @sizeOf(D) == 0) return &empty.value;
                    return @ptrCast(@alignCast(@constCast(erased.?)));
                }

                fn callImpl(erased: ?*const anyopaque, alloc: Allocator, owner_id: ?[]const u8, section: ?*Section, io: ?std.Io) anyerror!Component {
                    var args: std.meta.ArgsTuple(@TypeOf(func)) = undefined;
                    inline for (sig.kinds, 0..) |kind, i| {
                        args[i] = switch (kind) {
                            .allocator => alloc,
                            // The browser's only `Io`; on the server the render's `Io`, else `failing`.
                            .io => io orelse if (comptime zx.platform.role == .client) zx.io.Web.io() else std.Io.failing,
                            .hooks => blk: {
                                const h = &dataOf(erased).hooks;
                                // Reset slot counters on every call so hooks run in stable order.
                                h.slots = 0;
                                h.actions = 0;
                                h.onces = 0;
                                h.cleanups = 0;
                                // The caller's id is only valid during the call; handlers keep a pointer to it.
                                if (owner_id) |oid| h.id = try alloc.dupe(u8, oid);
                                h.section = section;
                                break :blk h;
                            },
                            .props => if (comptime @TypeOf(args[i]) == sig.Props.?) dataOf(erased).props else &dataOf(erased).props,
                            .children => dataOf(erased).children,
                        };
                    }
                    return normalize(@call(.auto, func, args));
                }

                fn destroyImpl(erased: ?*const anyopaque, alloc: Allocator) void {
                    if (@sizeOf(D) == 0) return;
                    alloc.destroy(dataOf(erased orelse return));
                }

                fn dumpPropsImpl(alloc: Allocator, erased: ?*const anyopaque) ?[]const u8 {
                    if (sig.Props == null) return null;
                    return prp.jsonDevtool(alloc, dataOf(erased orelse return null).props);
                }

                const vtable: VTable = .{
                    .call = callImpl,
                    .destroy = destroyImpl,
                };

                fn destroyStatic(_: ?*const anyopaque, _: Allocator) void {}

                const static_vtable: VTable = .{
                    .call = callImpl,
                    .destroy = destroyStatic,
                    .static = true,
                };
            };
        }

        /// Box into `self.allocator` as a `Component`.
        pub fn toComponent(self: Fn) Component {
            const boxed = self.allocator.create(Fn) catch @panic("OOM");
            boxed.* = self;
            return .{ .@"fn" = boxed };
        }

        pub fn call(self: Fn) anyerror!Component {
            return self.vtable.call(self.data, self.allocator, null, null, null);
        }

        pub fn callOwned(self: Fn, owner_id: []const u8) anyerror!Component {
            return self.vtable.call(self.data, self.allocator, owner_id, null, null);
        }

        // Calls within an @async={.stream} section, which `hooks.flush` writes to,
        // with the request `io` when rendering on the server.
        pub fn callIn(self: Fn, section: ?*Section, io: ?std.Io) anyerror!Component {
            return self.vtable.call(self.data, self.allocator, null, section, io);
        }

        pub fn isIsland(self: Fn) bool {
            return self.island != null;
        }

        pub fn deinit(self: Fn) void {
            if (self.island) |island| {
                self.allocator.free(island.id);
                self.allocator.free(self.name);
                if (island.props) |hp| self.allocator.free(hp);
            }
            if (self.key) |key| if (!self.vtable.static) self.allocator.free(key);
            self.vtable.destroy(self.data, self.allocator);
        }
    };

    pub fn deinit(self: Component, allocator: std.mem.Allocator) void {
        switch (self) {
            .element => |elem| {
                if (elem.children) |children| {
                    for (children) |child| {
                        child.deinit(allocator);
                    }
                    allocator.free(children);
                }
                if (elem.attributes) |attributes| {
                    for (attributes) |attr| if (attr.handler) |h| allocator.destroy(h);
                    allocator.free(attributes);
                }
            },
            .@"fn" => |func| {
                func.deinit();
                func.allocator.destroy(func);
            },
            .none => {},
            .text => {},
        }
    }

    // Method sugar; both live in runtime/server/render.zig.
    pub const render = ssr.render;
    pub const stream = ssr.stream;
};

fn keyFromProps(allocator: Allocator, props: anytype) ?[]const u8 {
    if (!@hasField(@TypeOf(props), "key")) return null;
    return allocator.print("{any}", .{@field(props, "key")}) catch null;
}

pub const Element = struct {
    pub const Tag = @import("element.zig").Tag;

    pub const Attribute = struct {
        name: []const u8,
        value: ?[]const u8 = null,
        /// Boxed: most attributes have none, and every attribute would pay for it.
        handler: ?*const zx.EventHandler = null,
    };

    tag: Tag,
    /// Set when `tag == .custom` (hyphenated web component name).
    custom_tag: ?[*:0]const u8 = null,
    children: ?[]const Component = null,
    attributes: ?[]const Element.Attribute = null,

    escaping: ?zx.attr.Escaping = .html,
    async: ?zx.attr.Async = .sync,
    // Built at comptime with nothing runtime below: immutable, so equal slices mean an equal subtree.
    static: bool = false,
    fallback: ?*const Component = null,
    // Server only: the static subtree's markup, rendered at comptime (see runtime/core/bake.zig).
    baked: ?*const Baked = null,

    pub const Baked = struct {
        markup: []const u8,
        // Normalized base path `href`/`src`/`action` were prefixed with.
        base: ?[]const u8,

        // Whether `markup` is what rendering with `base_path` would write.
        pub fn fits(self: Baked, base_path: ?[]const u8) bool {
            const want = html.normalizeBasePathForPrefixing(base_path);
            const have = self.base orelse return want == null;
            return std.mem.eql(u8, have, want orelse return false);
        }
    };

    /// HTML/DOM tag name used for createElement / SSR.
    pub fn tagName(self: Element) []const u8 {
        if (self.tag == .custom) return if (self.custom_tag) |t| std.mem.span(t) else "div";
        return @tagName(self.tag);
    }

    // Children or attributes are about to change.
    pub fn invalidate(self: *Element) void {
        self.static = false;
        self.baked = null;
    }
};

comptime {
    // `static` and `baked` fit in what `custom_tag` gave up.
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Component) == 72);
}
