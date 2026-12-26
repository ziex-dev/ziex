/// Context passed to a page or route's `static` function during `zx build --static` or `zx build --prerender`.
/// Use `ctx.params.add(...)` to declare which dynamic parameter combinations
/// should be pre-rendered to static HTML.
///
/// ```zig
/// pub const options = zx.Page.Options{
///     .static = staticParams,
/// };
///
/// fn staticParams(ctx: *zx.Static) !void {
///     try ctx.params.add(.{ .slug = "hello-world" });
///     try ctx.params.add(.{ .slug = "intro" });
/// }
/// ```
const Static = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

arena: Allocator,
io: std.Io,
params: Params,

pub fn init(arena: Allocator, io: std.Io) Static {
    return .{ .arena = arena, .io = io, .params = .{ .allocator = arena } };
}

/// A `static` function: receives a `Static` and declares the dynamic
/// parameter combinations to pre-render via `ctx.params.add(...)`.
pub const Fn = *const fn (ctx: *Static) anyerror!void;

pub const Param = struct {
    key: []const u8,
    value: []const u8,
};

pub const Params = struct {
    allocator: Allocator,
    entries: std.ArrayList([]const Param) = .empty,

    /// Add one parameter combination to pre-render. Pass an anonymous struct
    /// whose fields name the dynamic segments:
    /// ```zig
    /// try ctx.params.add(.{ .slug = "hello-world" });
    /// try ctx.params.add(.{ .category = "zig", .slug = "intro" });
    /// ```
    pub fn add(self: *Params, params: anytype) !void {
        const T = @TypeOf(params);
        const field_names = @typeInfo(T).@"struct".field_names;
        const set = try self.allocator.alloc(Param, field_names.len);
        inline for (field_names, 0..) |field_name, i| {
            set[i] = .{ .key = field_name, .value = @field(params, field_name) };
        }
        try self.entries.append(self.allocator, set);
    }

    /// Add a raw key/value parameter set. Use this when segment names are not
    /// known at comptime; otherwise prefer `add`.
    pub fn addRaw(self: *Params, set: []const Param) !void {
        try self.entries.append(self.allocator, set);
    }
};
