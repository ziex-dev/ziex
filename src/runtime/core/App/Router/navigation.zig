// `.speculative` and `.segment` navigation. Static exports have no server for them: `.native`.
const std = @import("std");
const zx = @import("../../../../root.zig");
const App = @import("../../App.zig");

pub const segment = @import("navigation/segment.zig");
pub const speculative = @import("navigation/speculative.zig");

const Allocator = std.mem.Allocator;
const Component = zx.Component;

pub const Mode = zx.Page.Options.Navigation;

pub fn mode(route: *const zx.server.App.Route) Mode {
    return if (static) .native else route.navigation;
}

// Pre-rendered HTML written verbatim.
pub fn raw(arena: Allocator, html: []const u8) Component {
    const children = arena.alloc(Component, 1) catch return .{ .text = html };
    children[0] = .{ .text = html };
    return .{ .element = .{ .tag = .fragment, .escaping = .none, .children = children } };
}

pub const base: []const u8 = if (@typeInfo(@TypeOf(App.base_path)) == .optional) App.base_path orelse "" else App.base_path;

pub const static = App.mode == .static;
