const std = @import("std");
const builtin = @import("builtin");

const zx = @import("root.zig");
const prp = @import("util/props.zig");
const html = @import("util/html.zig");
const ssr = @import("runtime/server/render.zig");

const ElementTag = zx.ElementTag;
const Allocator = std.mem.Allocator;
const BuiltinAttribute = zx.BuiltinAttribute;

const is_debug = builtin.optimize == .debug;

pub const Component = union(enum) {
    none,
    text: []const u8,
    element: Element,
    /// Boxed: a `ComponentFn` is ~3× an `Element`, and every child slot and
    /// vnode would otherwise pay for it.
    component_fn: *const ComponentFn,

    // Markup prop of a comptime component, e.g. `children: zx.Component.Slot`.
    // The component is built at compile time with a hole here, filled with the
    // runtime markup on each render. It can be rendered, not inspected.
    pub const Slot = struct {
        inner: Component = .none,
    };

    pub const ComponentFn = struct {
        pub const Caller = *const fn (data: ?*const anyopaque, allocator: Allocator, owner_id: ?[]const u8, section: ?*Section, io: ?std.Io) anyerror!Component;
        pub const Section = ssr.Section;
        pub const Destroyer = *const fn (data: ?*const anyopaque, allocator: Allocator) void;

        pub const VTable = struct {
            call: Caller,
            destroy: Destroyer,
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
        caching: ?BuiltinAttribute.Caching = null,

        name: []const u8,
        key: ?[]const u8 = null,

        pub fn init(comptime func: anytype, name: []const u8, allocator: Allocator, props: anytype) ComponentFn {
            const FuncInfo = @typeInfo(@TypeOf(func));
            const param_count = FuncInfo.@"fn".param_types.len;
            const fn_name = @typeName(@TypeOf(func));

            const fn_signature = std.fmt.comptimePrint("fn {s} {s}", .{ "", fn_name["fn ".len..] });

            // Validation of parameters
            if (param_count != 1 and param_count != 2)
                @compileError(std.fmt.comptimePrint("{s} must have 1 or 2 parameters found {d} parameters", .{ fn_name, param_count }));

            const FirstPropType = FuncInfo.@"fn".param_types[0].?;
            const first_is_allocator = FirstPropType == std.mem.Allocator;
            const first_is_ctx_ptr = @typeInfo(FirstPropType) == .pointer and
                @hasField(@typeInfo(FirstPropType).pointer.child, "allocator") and
                @hasField(@typeInfo(FirstPropType).pointer.child, "children");

            if (!first_is_allocator and !first_is_ctx_ptr)
                @compileError("Component " ++ fn_signature ++ " must have allocator or *ComponentContext as the first parameter");

            // If two parameters are passed with allocator first, the props type must be a struct
            if (first_is_allocator and param_count == 2) {
                const SecondPropType = FuncInfo.@"fn".param_types[1].?;
                if (@typeInfo(SecondPropType) != .@"struct")
                    @compileError("Component " ++ fn_name ++ " must have a struct as the second parameter, found " ++ @typeName(SecondPropType));
            }

            // Context-based components should only have 1 parameter
            if (first_is_ctx_ptr and param_count != 1)
                @compileError("Component " ++ fn_signature ++ " with *ComponentContext must have exactly 1 parameter");

            // Allocate props on heap to persist
            const data = if (first_is_allocator and param_count == 2) blk: {
                const SecondPropType = FuncInfo.@"fn".param_types[1].?;
                const coerced = prp.coerce(SecondPropType, props);
                const p = allocator.create(SecondPropType) catch @panic("OOM");
                p.* = coerced;
                break :blk p;
            } else if (first_is_ctx_ptr) blk: {
                // Contexted components
                const CtxType = @typeInfo(FirstPropType).pointer.child;
                const ctx = allocator.create(CtxType) catch @panic("OOM");
                // allocator.create() does NOT run field default initializers, so explicitly
                // set all fields that ComponentContext defines with defaults.
                ctx.allocator = allocator;
                // The browser's only `Io`; on the server the render's `Io` replaces `failing`.
                ctx.io = if (comptime zx.platform.role == .client) zx.Io.Web.io() else std.Io.failing;
                if (@hasField(CtxType, "_internal")) ctx._internal = .{};
                ctx.children = if (@hasField(@TypeOf(props), "children")) props.children else null;
                if (@hasField(CtxType, "props")) {
                    const PropsFieldType = @FieldType(CtxType, "props");
                    if (PropsFieldType != void) {
                        ctx.props = prp.coerce(PropsFieldType, props);
                    }
                }
                break :blk ctx;
            } else null;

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

        // Like `init` for `fn (Allocator, Props)`, but with comptime-known props
        // and key: both live in rodata, so nothing is allocated or freed for them.
        pub fn initStatic(comptime func: anytype, name: []const u8, allocator: Allocator, comptime props: anytype, comptime key: ?[]const u8) ComponentFn {
            const Static = struct {
                const value = props;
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
            const FuncInfo = @typeInfo(@TypeOf(func));
            const param_count = FuncInfo.@"fn".param_types.len;
            const FirstPropType = FuncInfo.@"fn".param_types[0].?;
            const first_is_allocator = FirstPropType == std.mem.Allocator;
            const first_is_ctx_ptr = !first_is_allocator;

            return struct {
                fn callImpl(erased: ?*const anyopaque, alloc: Allocator, owner_id: ?[]const u8, section: ?*Section, io: ?std.Io) anyerror!Component {
                    if (first_is_ctx_ptr) {
                        const CtxType = @typeInfo(FirstPropType).pointer.child;
                        const ctx_ptr: *CtxType = @ptrCast(@alignCast(@constCast(erased orelse @panic("ctx is null"))));
                        // Reset slot counters on every call so hooks run in stable order.
                        if (@hasField(CtxType, "_internal")) {
                            ctx_ptr._internal.state_idx = 0;
                            if (@hasField(@FieldType(CtxType, "_internal"), "action_idx")) ctx_ptr._internal.action_idx = 0;
                            if (owner_id) |oid| {
                                // Valid only during the call; `bind` copies it when needed.
                                ctx_ptr._internal.component_id = oid;
                                if (@hasField(@FieldType(CtxType, "_internal"), "id_owned")) ctx_ptr._internal.id_owned = false;
                            }
                            if (@hasField(@FieldType(CtxType, "_internal"), "section")) ctx_ptr._internal.section = section;
                        }
                        if (io) |i| ctx_ptr.io = i;
                        return normalize(func(ctx_ptr));
                    }
                    if (first_is_allocator and param_count == 1) {
                        return normalize(func(alloc));
                    }
                    if (first_is_allocator and param_count == 2) {
                        const SecondPropType = FuncInfo.@"fn".param_types[1].?;
                        const p = erased orelse @panic("props data is null for function with props");
                        const typed_p: *const SecondPropType = @ptrCast(@alignCast(p));
                        return normalize(func(alloc, typed_p.*));
                    }
                    unreachable;
                }

                fn destroyImpl(erased: ?*const anyopaque, alloc: Allocator) void {
                    if (first_is_ctx_ptr) {
                        const CtxType = @typeInfo(FirstPropType).pointer.child;
                        const ctx_ptr: *CtxType = @ptrCast(@alignCast(@constCast(erased orelse return)));
                        alloc.destroy(ctx_ptr);
                        return;
                    }
                    if (first_is_allocator and param_count == 2) {
                        const SecondPropType = FuncInfo.@"fn".param_types[1].?;
                        const p = erased orelse @panic("props data is null for function with props");
                        const typed_p: *const SecondPropType = @ptrCast(@alignCast(p));
                        alloc.destroy(typed_p);
                    }
                }

                fn dumpPropsImpl(alloc: Allocator, erased: ?*const anyopaque) ?[]const u8 {
                    const ptr = erased orelse return null;
                    if (first_is_allocator and param_count == 2) {
                        const SecondPropType = FuncInfo.@"fn".param_types[1].?;
                        const typed_p: *const SecondPropType = @ptrCast(@alignCast(ptr));
                        return prp.jsonDevtool(alloc, typed_p.*);
                    }
                    if (first_is_ctx_ptr) {
                        const CtxType = @typeInfo(FirstPropType).pointer.child;
                        const ctx_ptr: *const CtxType = @ptrCast(@alignCast(ptr));
                        if (@hasField(CtxType, "props")) {
                            const PropsT = @FieldType(CtxType, "props");
                            if (PropsT != void) return prp.jsonDevtool(alloc, ctx_ptr.props);
                        }
                    }
                    return null;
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
        pub fn toComponent(self: ComponentFn) Component {
            const boxed = self.allocator.create(ComponentFn) catch @panic("OOM");
            boxed.* = self;
            return .{ .component_fn = boxed };
        }

        pub fn call(self: ComponentFn) anyerror!Component {
            return self.vtable.call(self.data, self.allocator, null, null, null);
        }

        pub fn callOwned(self: ComponentFn, owner_id: []const u8) anyerror!Component {
            return self.vtable.call(self.data, self.allocator, owner_id, null, null);
        }

        // Calls within an @async={.stream} section, which `ctx.flush` writes to,
        // with the request `io` when rendering on the server.
        pub fn callIn(self: ComponentFn, section: ?*Section, io: ?std.Io) anyerror!Component {
            return self.vtable.call(self.data, self.allocator, null, section, io);
        }

        pub fn isIsland(self: ComponentFn) bool {
            return self.island != null;
        }

        pub fn deinit(self: ComponentFn) void {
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
            .component_fn => |func| {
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
    pub const Attribute = struct {
        name: []const u8,
        value: ?[]const u8 = null,
        /// Boxed: most attributes have none, and every attribute would pay for it.
        handler: ?*const zx.EventHandler = null,
    };

    tag: ElementTag,
    /// Set when `tag == .custom` (hyphenated web component name).
    custom_tag: ?[*:0]const u8 = null,
    children: ?[]const Component = null,
    attributes: ?[]const Element.Attribute = null,

    escaping: ?BuiltinAttribute.Escaping = .html,
    async: ?BuiltinAttribute.Async = .sync,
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
