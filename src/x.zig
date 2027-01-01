const std = @import("std");
const builtin = @import("builtin");

const zx = @import("root.zig");
const prp = @import("util/props.zig");
const bake = @import("runtime/core/bake.zig");

const Element = zx.Element;
const Allocator = std.mem.Allocator;
const Component = zx.Component;
const ElementAttribute = zx.Element.Attribute;
const reactivity = zx.client.reactivity;
pub const ClientOptions = struct {
    name: []const u8,
    id: []const u8,
};

const Options = struct {
    children: ?[]const Component = null,
    attributes: ?[]const Element.Attribute = null,
    allocator: ?std.mem.Allocator = null,
    escaping: ?zx.attr.Escaping = .html,
    async: ?zx.attr.Async = .sync,
    fallback: ?*const Component = null,
    caching: ?ElementCaching = null,
    /// Real tag name when `tag == .custom` (web components).
    custom_tag: ?[:0]const u8 = null,
};

// `@caching="10s"` becomes `.caching = .tag("10s")`, which on an element ends here.
const ElementCaching = struct {
    pub fn tag(comptime value: []const u8) ElementCaching {
        @compileError("`@caching` works on components only: move this markup into one, `<Name @caching=\"" ++ value ++ "\" />`");
    }
};

pub const ComptimeOptions = struct {
    src: ?std.lang.SourceLocation = null,
    /// The component's display name (e.g. "FeatureCard"), emitted by the
    /// transpiler. This is authoritative: `@src().fn_name` cannot be used here
    /// because it resolves to the enclosing function, not the component.
    name: []const u8 = "",
    client: ?ClientOptions = null,
    caching: ?zx.attr.Caching = null,
    // Elements only; here for its error.
    escaping: ?zx.attr.Escaping = null,
};

pub const AsyncOptions = struct {
    async: ?zx.attr.Async = .sync,
    fallback: ?*const Component = null,
};

pub const InitOptions = struct {
    src: ?std.lang.SourceLocation = null,
};

fn componentId(comptime options: InitOptions) Id {
    // Formats the source location, which a direct `comptime Name()` call would run on the default quota.
    @setEvalBranchQuota(100_000);
    return if (options.src) |src| Id.extendId(null, src, 0) else .undef;
}

/// Initialize a Context without an allocator.
/// The allocator must be provided via `@allocator` on a parent element.
pub fn init(comptime options: InitOptions) ContextType(options) {
    return .{ .allocator = null, .component_id = componentId(options) };
}

/// Initialize a Context with an allocator (for backward compatibility with direct API usage)
pub fn allocInit(allocator: std.mem.Allocator, comptime options: InitOptions) Context {
    return .{ .allocator = allocator, .component_id = componentId(options) };
}

/// Context for creating components with allocator support
const Context = ContextType(null);

// A context from `init` has no allocator (`static` holds its options): it builds
// comptime trees, and allocating through it at runtime is a compile error.
fn ContextType(comptime static: ?InitOptions) type {
    return struct {
        const Self = @This();
        const owner = ownerLabel(static);

        allocator: ?std.mem.Allocator = null,
        component_id: Id = .undef,

        pub fn getAlloc(self: *Self) std.mem.Allocator {
            if (@inComptime()) @compileError(comptime_alloc_error ++ owner);
            if (static != null) @compileError(missing_alloc_error ++ owner);
            return self.allocator orelse @panic("No allocator set for ZX element construction: pass one with `@allocator={...}` (or shorthand `@{allocator}`) on this element or a parent.");
        }

        pub fn ele(self: *Self, tag: zx.Element.Tag, options: Options) Component {
            // Set allocator from @allocator option if provided
            if (options.allocator) |allocator| {
                self.allocator = allocator;
            }
            if (!@inComptime() and static == null) _ = self.getAlloc();
            const ct = @inComptime();
            var element: Element = .{
                .tag = tag,
                .custom_tag = if (options.custom_tag) |t| t.ptr else null,
                // At comptime, copy out of any comptime var (e.g. a `chsN` buffer).
                .children = if (ct) (if (options.children) |c| freeze(Component, c) else null) else options.children,
                .attributes = if (ct) (if (options.attributes) |a| freeze(Element.Attribute, a) else null) else options.attributes,
                .escaping = options.escaping,
                .async = options.async,
                .fallback = options.fallback,
            };
            if (ct) element.static = fixed(element);
            return .{ .element = element };
        }

        /// Create a text node by borrowing `text` (no copy).
        ///
        /// Escaping happens at render time into the output writer.
        ///
        /// Lifetime: `text` must outlive the component tree
        pub fn txt(_: *Self, text: anytype) Component {
            return .{ .text = textSlice(text) };
        }

        pub fn expr(self: *Self, val: anytype) Component {
            const T = @TypeOf(val);

            if (T == Component) return val;
            if (T == Component.Slot) return val.inner;

            if (comptime isStatePointer(T)) return self.expr(val.get());

            const Cmp = switch (@typeInfo(T)) {
                .comptime_int, .comptime_float, .float => self.fmt("{d}", .{val}),
                .int => if (T == u8 and std.ascii.isPrint(val))
                    self.fmt("{c}", .{val})
                else
                    self.fmt("{d}", .{val}),
                .bool => self.fmt("{s}", .{if (val) "true" else "false"}),
                .null => self.ele(.fragment, .{}), // Render nothing for null
                .optional => if (val) |inner| self.expr(inner) else self.ele(.fragment, .{}),
                .@"enum", .enum_literal => self.txt(@tagName(val)),
                .pointer => |ptr_info| switch (ptr_info.size) {
                    .one => switch (@typeInfo(ptr_info.child)) {
                        .array => {
                            // Coerce `*[N]T` to `[]const T`.
                            const Slice = []const std.meta.Elem(ptr_info.child);
                            return self.expr(@as(Slice, val));
                        },
                        else => {
                            return self.expr(val.*);
                        },
                    },
                    .many, .slice => {
                        if (ptr_info.size == .many and ptr_info.sentinel() == null)
                            @compileError("unable to stringify type '" ++ @typeName(T) ++ "' without sentinel");
                        const slice = if (ptr_info.size == .many) std.mem.span(val) else val;

                        if (ptr_info.child == u8) {
                            // This is a []const u8, or some similar Zig string.
                            if (std.unicode.utf8ValidateSlice(slice)) {
                                return self.txt(slice);
                            }
                        }

                        // Handle slices of Components
                        if (ptr_info.child == Component) {
                            return .{ .element = .{
                                .tag = .fragment,
                                .children = val,
                            } };
                        }

                        return self.txt(slice);
                    },

                    else => @compileError("Unable to render type '" ++ @typeName(T) ++ "', supported types are: int, float, bool, string, enum, optional"),
                },
                .@"struct" => |struct_info| {
                    var aw = std.Io.Writer.Allocating.init(self.getAlloc());
                    errdefer aw.deinit();

                    // aw.writer.print("{s} ", .{@tagName(struct_info)}) catch @panic("OOM");
                    _ = struct_info;
                    std.zon.stringify.serializeMaxDepth(val, .{ .whitespace = true }, &aw.writer, 100) catch |err| {
                        aw.deinit();
                        return self.fmt("{s}", .{@errorName(err)});
                    };

                    // Buffer is temporary - take ownership before Allocating is dropped.
                    const owned = aw.toOwnedSlice() catch @panic("OOM");
                    return .{ .text = owned };
                },
                .array => |arr_info| {
                    // Handle arrays of Components - copy onto the allocator; `&val`
                    // would dangle after this function returns.
                    if (arr_info.child == Component) {
                        if (@inComptime()) return .{ .element = .{ .tag = .fragment, .children = freeze(Component, &val) } };
                        const allocator = self.getAlloc();
                        const copy = allocator.alloc(Component, val.len) catch @panic("OOM");
                        @memcpy(copy, &val);
                        return .{ .element = .{
                            .tag = .fragment,
                            .children = copy,
                        } };
                    }
                    @compileError("Unable to render array of type '" ++ @typeName(arr_info.child) ++ "', only Component arrays are supported");
                },
                else => @compileError("Unable to render type '" ++ @typeName(T) ++ "', supported types are: int, float, bool, string, enum, optional"),
            };

            return Cmp;
        }

        pub fn fmt(self: *Self, comptime format: []const u8, args: anytype) Component {
            if (@inComptime()) return .{ .text = std.fmt.comptimePrint(format, args) };
            const allocator = self.getAlloc();
            const text = allocator.print(format, args) catch @panic("OOM");
            return .{ .text = text };
        }

        pub fn printf(self: *Self, comptime format: []const u8, args: anytype) []const u8 {
            if (@inComptime()) return std.fmt.comptimePrint(format, args);
            const allocator = self.getAlloc();
            const text = allocator.print(format, args) catch @panic("OOM");
            return text;
        }

        fn boxHandler(self: *Self, handler: zx.EventHandler) *const zx.EventHandler {
            const boxed = self.getAlloc().create(zx.EventHandler) catch @panic("OOM");
            boxed.* = handler;
            return boxed;
        }

        /// Create an attribute with type-aware value handling
        /// Returns null for values that should omit the attribute (false booleans, null optionals)
        ///
        /// `src` is the attribute's call-site `@src()` (emitted by the transpiler).
        // Inline so comptime-known styles stay known, and their CSS is a constant.
        pub inline fn attr(self: *Self, comptime src: ?std.lang.SourceLocation, comptime name: []const u8, val: anytype) ?Element.Attribute {
            // No `&val` here: like `val.x` below, it compiles a browser handler into the server.
            const T = @TypeOf(val);
            const is_list = comptime std.mem.eql(u8, name, "style") and isTuple(T);
            if (comptime is_list or T == zx.Style or T == zx.style.Prop) {
                if (comptime prp.isComptime(@TypeOf(.{val}))) return .{ .name = name, .value = comptime styleText(val) };
            }
            if (is_list) return .{ .name = name, .value = self.styleList(val) };
            return self.attrAny(src, name, val);
        }

        fn styleList(self: *Self, styles: anytype) []const u8 {
            var css: std.Io.Writer.Allocating = .init(self.getAlloc());
            const info = @typeInfo(@TypeOf(styles)).@"struct";
            inline for (info.field_names, info.field_types, info.field_attrs) |field, T, field_attr| {
                comptime checkStyle(T);
                if (field_attr.@"comptime") {
                    css.writer.writeAll(comptime styleText(field_attr.defaultValue(T).?)) catch @panic("OOM");
                } else if (@typeInfo(T) == .optional) {
                    if (@field(styles, field)) |*style| style.format(&css.writer) catch @panic("OOM");
                } else {
                    @field(styles, field).format(&css.writer) catch @panic("OOM");
                }
            }
            return css.toOwnedSlice() catch @panic("OOM");
        }

        fn attrAny(self: *Self, comptime src: ?std.lang.SourceLocation, comptime name: []const u8, val: anytype) ?Element.Attribute {
            // No `val.x` here, even in branches not taken: it references `val`, and
            // so compiles the body of a browser handler into the server.
            const T = @TypeOf(val);

            if (comptime isStatePointer(T)) {
                return self.attr(src, name, stateValue(val));
            }

            return switch (@typeInfo(T)) {
                // Strings and function pointers
                .pointer => |ptr_info| blk: {
                    if (ptr_info.size == .slice and ptr_info.child == u8) {
                        break :blk .{ .name = name, .value = val };
                    }
                    if (ptr_info.size == .one) {
                        if (@typeInfo(ptr_info.child) == .array) {
                            const Slice = []const std.meta.Elem(ptr_info.child);
                            return self.attr(src, name, @as(Slice, val));
                        }
                        // Function pointer - treat as event handler
                        if (@typeInfo(ptr_info.child) == .@"fn") {
                            const fn_params = @typeInfo(ptr_info.child).@"fn".param_types;
                            const takes_ptr = fn_params.len == 1 and
                                @typeInfo(fn_params[0].?) == .pointer;
                            var handler = if (takes_ptr)
                                zx.EventHandler.runtimePtr(val)
                            else
                                zx.EventHandler.runtime(val);
                            if (src) |s| {
                                handler.stampId(self.getAlloc(), comptime Id.extendId(null, s, 0));
                            }
                            break :blk .{ .name = name, .handler = self.boxHandler(handler) };
                        }
                    }
                    @compileError("Unsupported pointer type for attribute: " ++ @typeName(T));
                },

                // Integers - format to string
                .int, .comptime_int => .{
                    .name = name,
                    .value = self.printf("{d}", .{val}),
                },

                // Floats - format with default precision
                .float, .comptime_float => .{
                    .name = name,
                    .value = self.printf("{d}", .{val}),
                },

                // Booleans - presence-only attribute (true) or omit (false)
                .bool => if (val) .{ .name = name, .value = null } else null,

                // Optionals - recurse if non-null, omit if null
                .optional => if (val) |inner| self.attr(src, name, inner) else null,

                // Enums - convert tag name to string
                .@"enum", .enum_literal => .{
                    .name = name,
                    .value = @tagName(val),
                },

                // Event handlers - store as function pointer
                .@"fn" => blk: {
                    var handler = if (comptime std.mem.eql(u8, name, "action"))
                        zx.EventHandler.action(val)
                    else
                        zx.EventHandler.wrap(val);
                    if (src) |s| {
                        handler.stampId(self.getAlloc(), comptime Id.extendId(null, s, 0));
                    }
                    break :blk .{ .name = name, .handler = self.boxHandler(handler) };
                },
                // Pre-built event handlers (e.g. from ctx.bind(...)) and ctx.action handles
                .@"struct" => if (T == zx.EventHandler) blk: {
                    var handler = val;
                    if (src) |s| {
                        handler.stampId(self.getAlloc(), comptime Id.extendId(null, s, 0));
                    }
                    break :blk .{ .name = name, .handler = self.boxHandler(handler) };
                } else if (T == zx.ActionHandle) blk: {
                    const handle: zx.ActionHandle = val;
                    var handler = handle.handler;
                    if (src) |s| {
                        handler.stampId(self.getAlloc(), comptime Id.extendId(null, s, 0));
                    }
                    break :blk .{ .name = name, .handler = self.boxHandler(handler) };
                } else if (comptime @hasDecl(T, "format")) blk: {
                    const allocator = self.getAlloc();
                    const str = allocator.print("{f}", .{val}) catch @panic("OOM");
                    break :blk .{
                        .name = name,
                        .value = str,
                    };
                } else @compileError("Unsupported struct type for attribute: " ++ @typeName(T)),

                .@"union" => if (comptime @hasDecl(T, "format")) blk: {
                    const allocator = self.getAlloc();
                    const str = allocator.print("{f}", .{val}) catch @panic("OOM");
                    break :blk .{
                        .name = name,
                        .value = str,
                    };
                } else @compileError("Unsupported union type for attribute: " ++ @typeName(T)),

                else => @compileError("Unsupported type for attribute value: " ++ @typeName(T)),
            };
        }

        pub fn attrf(self: *Self, comptime name: []const u8, comptime format: []const u8, args: anytype) ?Element.Attribute {
            return self.attr(@src(), name, self.printf(format, args));
        }

        pub fn attrv(self: *Self, val: anytype) []const u8 {
            const attrkv = self.attr(@src(), "f", val);
            if (attrkv) |a| {
                return a.value orelse "";
            }
            return "";
        }

        pub fn propf(self: *Self, comptime format: []const u8, args: anytype) []const u8 {
            return self.printf(format, args);
        }
        pub const propv = attrv;

        /// Filter and collect non-null attributes into a slice
        pub fn attrs(self: *Self, inputs: anytype) []const Element.Attribute {
            const InputType = @TypeOf(inputs);
            const input_info = @typeInfo(InputType);

            // Handle tuple/struct (comptime known)
            if (input_info == .@"struct" and input_info.@"struct".is_tuple) {
                if (@inComptime()) {
                    var buf: [inputs.len]Element.Attribute = undefined;
                    var n: usize = 0;
                    inline for (inputs) |input| {
                        const a: ?Element.Attribute = input;
                        if (a) |v| {
                            buf[n] = v;
                            n += 1;
                        }
                    }
                    return freeze(Element.Attribute, buf[0..n]);
                }
                const allocator = self.getAlloc();
                // Count non-null attributes at runtime
                var count: usize = 0;
                inline for (inputs) |input| {
                    if (@TypeOf(input) == ?Element.Attribute) {
                        if (input != null) count += 1;
                    } else {
                        count += 1;
                    }
                }

                // Always allocator-owned (including len 0) so Component.deinit can free.
                const result = allocator.alloc(Element.Attribute, count) catch @panic("OOM");
                var idx: usize = 0;
                inline for (inputs) |input| {
                    if (@TypeOf(input) == ?Element.Attribute) {
                        if (input) |a| {
                            result[idx] = a;
                            idx += 1;
                        }
                    } else {
                        result[idx] = input;
                        idx += 1;
                    }
                }

                return result;
            }

            @compileError("attrs() expects a tuple of attributes");
        }

        /// Allocate an owned children slice from a tuple of `Component`s.
        /// Prefer this over `&.{...}` so `ele` can store the pointer without copying
        /// (anonymous `&.{}` arrays are temporaries and would dangle after return).
        pub fn chs(self: *Self, inputs: anytype) []const Component {
            const InputType = @TypeOf(inputs);
            const input_info = @typeInfo(InputType);

            if (input_info == .@"struct" and input_info.@"struct".is_tuple) {
                const count = input_info.@"struct".field_names.len;
                if (@inComptime()) {
                    const arr: [count]Component = inputs;
                    return &arr;
                }
                const allocator = self.getAlloc();
                // Always allocator-owned (including len 0) so Component.deinit can free.
                const result = allocator.alloc(Component, count) catch @panic("OOM");
                inline for (inputs, 0..) |input, i| {
                    result[i] = input;
                }
                return result;
            }

            @compileError("chs() expects a tuple of Components");
        }

        // Backing slice for a `{for}` block's children.
        pub fn chsN(self: *Self, len: usize) []Component {
            if (@inComptime()) return comptimeSlots(len);
            return self.getAlloc().alloc(Component, len) catch @panic("OOM");
        }

        /// Spread a struct's fields as attributes
        /// Takes a struct and returns a slice of attributes for each field
        pub fn attrSpr(self: *Self, props: anytype) []const ?Element.Attribute {
            const T = @TypeOf(props);
            const type_info = @typeInfo(T);

            if (type_info != .@"struct") {
                @compileError("attrSpr() expects a struct, got " ++ @typeName(T));
            }

            const field_names = type_info.@"struct".field_names;
            if (@inComptime()) {
                var buf: [field_names.len]?Element.Attribute = undefined;
                inline for (field_names, 0..) |field_name, i| buf[i] = self.attr(@src(), field_name, @field(props, field_name));
                return freeze(?Element.Attribute, &buf);
            }
            const allocator = self.getAlloc();
            const result = allocator.alloc(?Element.Attribute, field_names.len) catch @panic("OOM");

            inline for (field_names, 0..) |field_name, i| {
                const val = @field(props, field_name);
                result[i] = self.attr(@src(), field_name, val);
            }

            return result;
        }

        /// Merge two structs for component props spreading
        /// Later fields override earlier ones
        pub fn propsM(_: *Self, base: anytype, overrides: anytype) prp.Merged(@TypeOf(base), @TypeOf(overrides)) {
            const BaseType = @TypeOf(base);
            const OverrideType = @TypeOf(overrides);
            const ResultType = prp.Merged(BaseType, OverrideType);

            var result: ResultType = undefined;

            // Copy all fields from base
            const base_info = @typeInfo(BaseType);
            if (base_info == .@"struct") {
                inline for (base_info.@"struct".field_names) |field_name| {
                    if (@hasField(ResultType, field_name)) {
                        @field(result, field_name) = @field(base, field_name);
                    }
                }
            }

            // Apply overrides (these take precedence)
            const override_info = @typeInfo(OverrideType);
            if (override_info == .@"struct") {
                inline for (override_info.@"struct".field_names) |field_name| {
                    @field(result, field_name) = @field(overrides, field_name);
                }
            }

            return result;
        }

        /// Merge multiple attribute sources (including spread results) into a single slice
        /// Accepts a tuple where each element can be:
        /// - ?Element.Attribute (single attribute from attr())
        /// - []const ?Element.Attribute (slice from attrSpr())
        /// Later attributes with the same name override earlier ones (like JSX)
        pub fn attrsM(self: *Self, inputs: anytype) []const Element.Attribute {
            if (@inComptime()) return attrsMComptime(inputs);
            const allocator = self.getAlloc();
            const InputType = @TypeOf(inputs);
            const input_info = @typeInfo(InputType);

            if (input_info != .@"struct" or !input_info.@"struct".is_tuple) {
                @compileError("attrsM() expects a tuple of attributes or attribute slices");
            }

            // First pass: collect all attributes in order
            var count: usize = 0;
            inline for (inputs) |input| {
                const T = @TypeOf(input);
                if (T == ?Element.Attribute) {
                    if (input != null) count += 1;
                } else if (T == []const ?Element.Attribute) {
                    for (input) |maybe_attr| {
                        if (maybe_attr != null) count += 1;
                    }
                } else {
                    @compileError("attrsM() element must be ?Element.Attribute or []const ?Element.Attribute, got " ++ @typeName(T));
                }
            }

            if (count == 0) return &.{};

            // Collect all attributes in order (later ones override earlier)
            const temp = allocator.alloc(Element.Attribute, count) catch @panic("OOM");
            var idx: usize = 0;

            inline for (inputs) |input| {
                const T = @TypeOf(input);
                if (T == ?Element.Attribute) {
                    if (input) |a| {
                        temp[idx] = a;
                        idx += 1;
                    }
                } else if (T == []const ?Element.Attribute) {
                    for (input) |maybe_attr| {
                        if (maybe_attr) |a| {
                            temp[idx] = a;
                            idx += 1;
                        }
                    }
                }
            }

            // Deduplicate atrrs, keep last occurrence
            var unique_count: usize = 0;
            var i: usize = temp.len;
            while (i > 0) {
                i -= 1;
                const current = temp[i];
                var found_later = false;
                for (temp[i + 1 ..]) |later| {
                    if (std.mem.eql(u8, current.name, later.name)) {
                        found_later = true;
                        break;
                    }
                }
                if (!found_later) {
                    unique_count += 1;
                }
            }

            const result = allocator.alloc(Element.Attribute, unique_count) catch @panic("OOM");
            var result_idx: usize = 0;

            for (temp, 0..) |current_attr, j| {
                var found_later = false;
                for (temp[j + 1 ..]) |later| {
                    if (std.mem.eql(u8, current_attr.name, later.name)) {
                        found_later = true;
                        break;
                    }
                }
                if (!found_later) {
                    result[result_idx] = current_attr;
                    result_idx += 1;
                }
            }

            allocator.free(temp);
            return result;
        }

        pub fn cmp(self: *Self, comptime func: anytype, comptime copts: ComptimeOptions, props: anytype) Checked(func, @TypeOf(props)) {
            comptime checkOptions(copts);
            if (@TypeOf(func) == type) return self.cmp(comptime structRender(func), copts, props);
            if (comptime isComptimeComponent(func)) return cmpComptime(self, func, copts, props);
            if (@inComptime()) @compileError(std.fmt.comptimePrint(
                "comptime components can only render elements and other comptime components, found runtime component `{s}`{s}",
                .{ @typeName(@TypeOf(func)), callSite(copts) },
            ));
            return self.cmpRuntime(func, copts, .{}, props);
        }

        /// `cmp` for a component with `@async` or `@fallback`.
        pub fn cmpAsync(self: *Self, comptime func: anytype, comptime copts: ComptimeOptions, options: AsyncOptions, props: anytype) Checked(func, @TypeOf(props)) {
            comptime checkOptions(copts);
            if (@TypeOf(func) == type) return self.cmpAsync(comptime structRender(func), copts, options, props);
            if (comptime isComptimeComponent(func)) @compileError(std.fmt.comptimePrint(
                "`{s}` is a comptime component, so there's nothing to wait for: remove `@async` and `@fallback`{s}",
                .{ @typeName(@TypeOf(func)), callSite(copts) },
            ));
            return self.cmpRuntime(func, copts, options, props);
        }

        fn cmpRuntime(self: *Self, comptime func: anytype, comptime copts: ComptimeOptions, options: AsyncOptions, props: anytype) Component {
            const allocator = self.getAlloc();

            const sig = comptime Component.Fn.Signature.of(func);

            const name = copts.name;
            // #230: comptime-known props (and key) live in rodata instead of the heap.
            const static_props = comptime sig.Props != null and !sig.has(.hooks) and !sig.has(.children) and prp.isComptime(@TypeOf(props));
            var comp_fn = if (static_props) blk: {
                const value = comptime prp.coerce(sig.Props.?, prp.comptimeValue(@TypeOf(props)));
                break :blk Component.Fn.initStatic(func, name, allocator, value, comptime prp.comptimeKey(value));
            } else Component.Fn.init(func, name, allocator, props);

            comp_fn.async = options.async orelse .sync;
            comp_fn.fallback = options.fallback;

            if (copts.caching) |caching| if (zx.platform.role == .server) {
                const unhashable = comptime unhashableProps(sig);
                if (caching.key == null) {
                    if (copts.src == null) @compileError("`@caching` without a key needs the call site's `.src`");
                    if (unhashable) |why| @compileError(std.fmt.comptimePrint(
                        "`@caching` needs a key here, as {s}: `@caching=\"10s:some-key\"`{s}",
                        .{ why, callSite(copts) },
                    ));
                }
                comp_fn.caching = caching;
                if (unhashable == null) comp_fn.props_hash = comp_fn.propsHash(func);
            };

            // Derive a stable, unique instance id entirely at comptime from this
            // `cmp` call site's source location. `@src()` already encodes file +
            // line + column, so the id is globally unique per instance site.
            if (copts.src) |src| {
                comp_fn.id = comptime Id.extendId(null, src, 0);
                if (comptime builtin.optimize == .debug) {
                    comp_fn.dev.source_file = src.file;
                    comp_fn.dev.source_line = src.line;
                }
            }

            // If client option is set, return a client component (for @client)
            // Render the component on the server for SSR, then hydrate on client.
            // On Browser (already on the client), skip the island wrapper - just render
            // the component directly as a function component.
            if (copts.client != null and zx.platform.role == .client) {
                return comp_fn.toComponent();
            }
            if (copts.client) |client_opts| {
                const name_copy = allocator.alloc(u8, client_opts.name.len) catch @panic("OOM");
                @memcpy(name_copy, client_opts.name);
                const id_copy = allocator.alloc(u8, client_opts.id.len) catch @panic("OOM");
                @memcpy(id_copy, client_opts.id);

                // Serialize full props (with defaults) to ZXON for the hydration marker
                const hydrate_props = blk: {
                    if (sig.Props) |P| {
                        if (@typeInfo(P) == .@"struct") break :blk prp.zxon(allocator, prp.coerce(P, props));
                    }
                    break :blk prp.zxon(allocator, props);
                };

                comp_fn.name = name_copy;
                comp_fn.island = .{
                    .id = id_copy,
                    .props = hydrate_props,
                };
                return comp_fn.toComponent();
            }

            return comp_fn.toComponent();
        }

        /// Allocates a Component and returns a pointer to it (used for @fallback)
        pub fn ptr(self: *Self, component: Component) *const Component {
            if (@inComptime()) {
                const c = component;
                return &c;
            }
            const allocator = self.getAlloc();
            const allocated = allocator.create(Component) catch @panic("OOM");
            allocated.* = component;
            return allocated;
        }
    };
}

const comptime_alloc_error =
    "comptime components can't allocate: event handlers, state, struct expressions, " ++
    "`{while}` blocks and runtime components need a component with an allocator";

const missing_alloc_error =
    "this component needs an allocator but none was passed: add `@{allocator}` (or `@allocator={...}`) " ++
    "to its root element, or render it as a comptime component (`<Name />` with comptime-known props)";

// `(... at file:line:col)` is parsed by the dev diagnostics, which move the
// error to that location (remapped to the .zx source).
fn ownerLabel(comptime options: ?InitOptions) []const u8 {
    const src = (options orelse return "").src orelse return "";
    return std.fmt.comptimePrint(" (component `{s}` at {s}:{d}:{d})", .{ src.fn_name, src.file, src.line, src.column });
}

fn checkOptions(comptime copts: ComptimeOptions) void {
    if (copts.escaping != null) @compileError("`@escaping` works on elements only: put it on the one that holds the text" ++ callSite(copts));
    if (copts.client != null and copts.caching != null) @compileError("`@caching` can't be used with `@client`: cache a component around it instead" ++ callSite(copts));
}

fn callSite(comptime copts: ComptimeOptions) []const u8 {
    const src = copts.src orelse return "";
    return std.fmt.comptimePrint(" (rendered in `{s}` at {s}:{d}:{d})", .{ src.fn_name, src.file, src.line, src.column });
}

// Why a component's cached HTML can't be told apart by its props, or null when it can.
fn unhashableProps(comptime sig: Component.Fn.Signature) ?[]const u8 {
    if (sig.has(.children)) return "the component takes children";
    const bad = prp.unhashable(sig.Props orelse return null) orelse return null;
    return "its props hold a `" ++ @typeName(bad) ++ "`";
}

const NoProps = struct {};

// `cmp`'s return type, so that zig notes the call site with an error in its props: its own
// for a prop the component doesn't have. `key` and `children` are for the renderer too.
fn Checked(comptime func: anytype, comptime Given: type) type {
    @setEvalBranchQuota(100_000);
    const P = if (@TypeOf(func) == type) func else Component.Fn.Signature.of(func).Props orelse NoProps;
    if (@typeInfo(P) != .@"struct" or @typeInfo(Given) != .@"struct") return Component;
    for (@typeInfo(Given).@"struct".field_names) |name| {
        if (std.mem.eql(u8, name, "key") or std.mem.eql(u8, name, "children")) continue;
        _ = @FieldType(P, name);
    }
    const info = @typeInfo(P).@"struct";
    for (info.field_names, info.field_types, info.field_attrs) |name, T, attr| {
        if (attr.defaultValue(T) == null and !@hasField(Given, name)) @compileError("missing struct field: " ++ name);
    }
    return Component;
}

fn comptimeSlots(comptime len: usize) []Component {
    comptime var buf: [len]Component = undefined;
    return &buf;
}

// A component taking only props runs at compile time:
// `fn ()`, `fn (Props)` or `fn (comptime Props)`.
/// A struct type with `render` (e.g. an MDZX file) is a component: attributes
/// fill its fields. `render(self)` makes it a comptime component; otherwise it
/// takes `allocator, io, hooks` after `self`, like a function component.
fn structRender(comptime T: type) if (isComptimeRender(T)) fn (T) Component else @TypeOf(T.render) {
    if (!isComptimeRender(T)) return T.render;
    return struct {
        fn built(props: T) Component {
            return props.render();
        }
    }.built;
}

fn isComptimeRender(comptime T: type) bool {
    if (!@hasDecl(T, "render")) @compileError("`" ++ @typeName(T) ++ "` is used as a component but has no `render` method");
    return @typeInfo(@TypeOf(T.render)).@"fn".param_types.len == 1;
}

fn isComptimeComponent(comptime func: anytype) bool {
    return Component.Fn.Signature.of(func).isComptime();
}

// #231: the tree is built at compile time; no box, no call at render time.
// Runtime `Component.Slot` props are holes filled per render.
fn cmpComptime(self: anytype, comptime func: anytype, comptime copts: ComptimeOptions, props: anytype) Component {
    const Props = @TypeOf(props);
    const params = @typeInfo(@TypeOf(func)).@"fn".param_types;
    const P = if (params.len == 0) struct {} else params[0].?;
    if (comptime runtimeProp(P, Props, false)) |field| @compileError(std.fmt.comptimePrint(
        "prop `{s}` must be comptime-known: `{s}` is a comptime component (no allocator parameter); " ++
            "make it a `zx.Component.Slot` if it's markup{s}",
        .{ field, @typeName(@TypeOf(func)), callSite(copts) },
    ));
    if (copts.client != null) @compileError(std.fmt.comptimePrint(
        "`{s}` is a comptime component and can't be a @client island{s}",
        .{ @typeName(@TypeOf(func)), callSite(copts) },
    ));

    const slots = comptime runtimeSlots(P, Props);
    if (slots.len == 0) {
        const tree = comptime callComptime(func, prp.comptimeValue(Props));
        // Nested comptime trees are baked once, as part of the outermost one.
        return if (@inComptime()) tree else comptime bake.apply(tree);
    }

    const S = comptime slottedCmp(func, P, Props, slots);
    var values: [slots.len]Component = undefined;
    inline for (slots, 0..) |name, i| {
        const v = @field(props, name);
        values[i] = if (@TypeOf(v) == Component.Slot) v.inner else v;
    }
    return fillSlots(self.getAlloc(), S, &values);
}

// First runtime prop at the call site; slot props count only when `include_slots`.
fn runtimeProp(comptime P: type, comptime Props: type, comptime include_slots: bool) ?[]const u8 {
    const info = @typeInfo(Props);
    if (info != .@"struct") return null;
    for (info.@"struct".field_names, info.@"struct".field_attrs) |name, attr| {
        if (attr.@"comptime") continue;
        if (!include_slots and @hasField(P, name) and @FieldType(P, name) == Component.Slot) continue;
        return name;
    }
    return null;
}

fn runtimeSlots(comptime P: type, comptime Props: type) []const []const u8 {
    var names: []const []const u8 = &.{};
    const info = @typeInfo(Props).@"struct";
    for (info.field_names, info.field_attrs) |name, attr| {
        if (!attr.@"comptime" and @hasField(P, name) and @FieldType(P, name) == Component.Slot) names = names ++ .{name};
    }
    return names;
}

// Builds `func(props)` with a placeholder in each runtime slot.
fn slottedCmp(comptime func: anytype, comptime P: type, comptime Props: type, comptime slots: []const []const u8) Slotted {
    @setEvalBranchQuota(10_000_000);
    const owner = @typeName(@TypeOf(func));
    const target = @typeInfo(P).@"struct";
    var p: P = undefined;
    inline for (target.field_names, target.field_types, target.field_attrs) |name, T, attr| {
        const slot: ?usize = for (slots, 0..) |s, i| {
            if (std.mem.eql(u8, s, name)) break i;
        } else null;
        if (slot) |i| {
            @field(p, name) = .{ .inner = slotMarker(i) };
        } else if (@hasField(Props, name)) {
            // A comptime field's value lives in its type, so `undefined` is enough to read it.
            @field(p, name) = prp.coerce(struct { v: T }, .{ .v = @field(@as(Props, undefined), name) }).v;
        } else {
            @field(p, name) = attr.defaultValue(T) orelse
                @compileError("missing struct field: " ++ name);
        }
    }
    const tree = Component.Fn.normalize(func(p)) catch |err|
        @compileError(owner ++ " failed: " ++ @errorName(err));
    return slotsOf(owner, tree, slots);
}

pub fn callComptime(comptime func: anytype, comptime props: anytype) Component {
    @setEvalBranchQuota(10_000_000);
    const params = @typeInfo(@TypeOf(func)).@"fn".param_types;
    const result = if (params.len == 0) func() else func(prp.coerce(params[0].?, props));
    return Component.Fn.normalize(result) catch |err|
        @compileError("comptime component " ++ @typeName(@TypeOf(func)) ++ " failed: " ++ @errorName(err));
}

// A comptime tree with one hole for runtime children, e.g. a comptime layout.
pub const Slotted = struct {
    tree: Component,
    // Per slot, child indices from `tree` down to its hole; empty when the tree is the hole.
    paths: []const []const usize,
};

const hole = "\x00zx:slot:";

fn slotMarker(comptime i: usize) Component {
    return .{ .text = std.fmt.comptimePrint(hole ++ "{d}\x00", .{i}) };
}

fn slotsOf(comptime owner: []const u8, comptime tree: Component, comptime names: []const []const u8) Slotted {
    var paths: [names.len][]const usize = undefined;
    for (names, 0..) |name, i| {
        var buf: [64]usize = undefined;
        const depth = slotPath(tree, slotMarker(i).text, &buf, 0) orelse
            @compileError(owner ++ " must render `" ++ name ++ "` exactly once");
        paths[i] = freeze(usize, buf[0..depth]);
    }
    return .{ .tree = bake.apply(tree), .paths = freeze([]const usize, &paths) };
}

// Builds a comptime layout `func(children)` with a placeholder for `children`.
pub fn slotted(comptime func: anytype) Slotted {
    @setEvalBranchQuota(10_000_000);
    const owner = @typeName(@TypeOf(func));
    const tree = Component.Fn.normalize(func(slotMarker(0))) catch |err|
        @compileError(owner ++ " failed: " ++ @errorName(err));
    return slotsOf(owner, tree, &.{"children"});
}

// Depth of the single `marker` under `c`, or null when it's missing or repeated.
fn slotPath(comptime c: Component, comptime marker: []const u8, path: []usize, depth: usize) ?usize {
    switch (c) {
        .text => |t| return if (std.mem.eql(u8, t, marker)) depth else null,
        .element => |e| {
            var found: ?usize = null;
            for (e.children orelse &.{}, 0..) |child, i| {
                var sub: [64]usize = undefined;
                const d = slotPath(child, marker, &sub, depth + 1) orelse continue;
                if (found != null) return null;
                sub[depth] = i;
                @memcpy(path[depth..d], sub[depth..d]);
                found = d;
            }
            return found;
        },
        else => return null,
    }
}

// Puts each value into its hole, copying only the levels on the paths.
pub fn fillSlots(allocator: std.mem.Allocator, s: Slotted, values: []const Component) Component {
    var root = s.tree;
    for (s.paths, values) |path, value| {
        var at = &root;
        for (path) |i| {
            const copy = allocator.dupe(Component, at.element.children.?) catch @panic("OOM");
            at.element.invalidate();
            at.element.children = copy;
            at = &copy[i];
        }
        at.* = value;
    }
    return root;
}

pub fn fillSlot(allocator: std.mem.Allocator, s: Slotted, children: Component) Component {
    return fillSlots(allocator, s, &.{children});
}

// Renders the same on every request: no handlers, slots, streaming or inherited escaping.
fn fixed(comptime e: Element) bool {
    if (e.escaping == null or e.async == .stream) return false;
    for (e.attributes orelse &.{}) |a| if (a.handler != null) return false;
    for (e.children orelse &.{}) |c| switch (c) {
        .none => {},
        .text => |t| if (std.mem.startsWith(u8, t, hole)) return false,
        .element => |child| if (!child.static) return false,
        .@"fn" => return false,
    };
    return true;
}

// Comptime-only: copy `items` into a const array that runtime code can reference.
fn freeze(comptime T: type, comptime items: []const T) []const T {
    const arr: [items.len]T = items[0..items.len].*;
    return &arr;
}

fn styleText(comptime style: anytype) []const u8 {
    @setEvalBranchQuota(10_000_000);
    const T = @TypeOf(style);
    if (!isTuple(T)) {
        checkStyle(T);
        if (T == @TypeOf(null)) return "";
        if (@typeInfo(T) == .optional) return if (style) |s| styleText(s) else "";
        return std.fmt.comptimePrint("{f}", .{style});
    }
    var out: []const u8 = "";
    for (0..style.len) |i| out = out ++ styleText(style[i]);
    return out;
}

fn isTuple(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".is_tuple;
}

fn checkStyle(comptime T: type) void {
    const S = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    if (S != zx.Style and S != zx.style.Prop and S != @TypeOf(null)) @compileError("a style list takes zx.Style and zx.style.Prop, not " ++ @typeName(T));
}

fn stateValue(state: anytype) @TypeOf(state.get()) {
    return state.get();
}

fn attrsMComptime(comptime inputs: anytype) []const Element.Attribute {
    comptime var count: usize = 0;
    inline for (inputs) |input| count += if (@TypeOf(input) == ?Element.Attribute) 1 else input.len;
    var all: [count]?Element.Attribute = undefined;
    var n: usize = 0;
    inline for (inputs) |input| {
        if (@TypeOf(input) == ?Element.Attribute) {
            all[n] = input;
            n += 1;
        } else for (input) |maybe| {
            all[n] = maybe;
            n += 1;
        }
    }
    // Later attributes with the same name override earlier ones.
    var out: [count]Element.Attribute = undefined;
    var k: usize = 0;
    for (all, 0..) |maybe, i| {
        const a = maybe orelse continue;
        const overridden = for (all[i + 1 ..]) |later| {
            if (later) |l| if (std.mem.eql(u8, l.name, a.name)) break true;
        } else false;
        if (overridden) continue;
        out[k] = a;
        k += 1;
    }
    return freeze(Element.Attribute, out[0..k]);
}

fn textSlice(text: anytype) []const u8 {
    const T = @TypeOf(text);
    return switch (@typeInfo(T)) {
        .pointer => |ptr| switch (ptr.size) {
            .slice => if (ptr.child == u8)
                text
            else
                @compileError("txt expects a string slice, found " ++ @typeName(T)),
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| if (arr.child == u8)
                    @as([]const u8, text)
                else
                    @compileError("txt expects a string, found " ++ @typeName(T)),
                else => @compileError("txt expects a string, found " ++ @typeName(T)),
            },
            .many => if (ptr.child == u8 and ptr.sentinel() != null)
                std.mem.span(text)
            else
                @compileError("txt expects a sentinel-terminated string, found " ++ @typeName(T)),
            .c => @compileError("txt does not accept C pointers"),
        },
        .array => |arr| if (arr.child == u8)
            &text
        else
            @compileError("txt expects a string, found " ++ @typeName(T)),
        else => @compileError("txt expects a string, found " ++ @typeName(T)),
    };
}

fn isStatePointer(comptime PT: type) bool {
    const type_info = @typeInfo(PT);

    if (type_info != .pointer) return false;
    if (type_info.pointer.size != .one) return false;

    const CT = type_info.pointer.child;

    if (@typeInfo(CT) != .@"struct") return false;

    return @hasField(CT, "value") and
        @hasField(CT, "component_id") and
        @hasDecl(CT, "get") and
        @hasDecl(CT, "set") and
        @hasDecl(CT, "update");
}

pub const fnv = std.hash.Fnv1a_64;

/// This was taken from DVUI and modified to make the ID stable across builds
/// A generic id created by hashing `std.builting.SourceLocation`'s (from `@src()`)
pub const Id = enum(u64) {
    zero = 0,
    // This may not work in future and is illegal behaviour / arch specific to compare to undefined.
    undef = 0xAAAAAAAAAAAAAAAA,
    _,

    /// Make a unique id from `src` and `id_extra`, possibly starting with start
    /// (usually a parent widget id).  This is how the initial parent widget id is
    /// created, and also toasts and dialogs from other threads.
    ///
    /// See `Widget.extendId` which calls this with the widget id as start.
    ///
    /// ```zig
    /// dvui.parentGet().extendId(@src(), id_extra)
    /// ```
    /// is how new widgets get their id, and can be used to make a unique id without
    /// making a widget.
    pub fn extendId(start: ?Id, comptime src: std.lang.SourceLocation, id_extra: usize) Id {
        const cp = std.fmt.comptimePrint;
        var hash = fnv.init();
        if (start) |s| hash.value = s.asU64();
        hash.update(cp("{s}", .{src.file}));
        hash.update(cp("{d}", .{src.line}));
        hash.update(cp("{d}", .{src.column}));
        var buf: [40]u8 = undefined;
        hash.update(std.mem.print(&buf, "{d}", .{id_extra}) catch unreachable);
        return @fromBackingInt(@intCast(hash.final()));
    }

    /// Runtime variant of `extendId` that hashes a runtime `std.lang.SourceLocation`.
    /// Produces the same id as `extendId` for an equivalent `src`/`id_extra`, so a
    /// component-block id (built at comptime) and an instance id derived from a
    /// runtime `@src()` value hash consistently.
    pub fn extend(start: ?Id, src: std.lang.SourceLocation, id_extra: usize) Id {
        var hash = fnv.init();
        if (start) |s| {
            hash.value = s.asU64();
        }
        hash.update(src.file);
        var buf: [40]u8 = undefined;
        hash.update(std.mem.print(&buf, "{d}", .{src.line}) catch unreachable);
        hash.update(std.mem.print(&buf, "{d}", .{src.column}) catch unreachable);
        hash.update(std.mem.print(&buf, "{d}", .{id_extra}) catch unreachable);
        return @fromBackingInt(@intCast(hash.final()));
    }

    /// Make a new id by combining id with a name, commonly a string key like `"__value"`.
    /// This is how dvui tracks things in `dataGet`/`dataSet`, `animation`, and `timer`.
    pub fn update(id: Id, name: []const u8) Id {
        var h = fnv.init();
        h.value = id.asU64();
        h.update(name);
        return @fromBackingInt(@intCast(h.final()));
    }

    pub fn asU64(self: Id) u64 {
        return @backingInt(self);
    }

    /// Shortened, stable 32-bit form of the id (the low 32 bits of the hash).
    /// Used for compact, human-readable string keys (see `fmtShort`). Collision
    /// risk within a single page is negligible.
    pub fn short(self: Id) u32 {
        return @truncate(@backingInt(self));
    }

    /// Format the id as a short, prefixed, stable string (e.g. `c1a2b3c4` for a
    /// component instance, `a9f8e7d6` for an action handler). The result is
    /// allocated with `allocator`.
    pub fn fmtShort(self: Id, allocator: std.mem.Allocator, comptime prefix: []const u8) []const u8 {
        return allocator.print(prefix ++ "{x:0>8}", .{self.short()}) catch @panic("OOM");
    }

    /// ALWAYS prefer using `asU64` unless a `usize` is required as it could
    /// loose precision and uniqueness on non-64bit platforms (like wasm32).
    ///
    /// Using an `Id` as `Options.id_extra` would be a valid use of this function
    pub fn asUsize(self: Id) usize {
        // usize might be u32 (like on wasm32)
        return @truncate(@backingInt(self));
    }

    pub fn format(self: *const Id, writer: *std.Io.Writer) !void {
        try writer.print("{x}", .{self.asU64()});
    }
};
