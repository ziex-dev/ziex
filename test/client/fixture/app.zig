//! The client fixture's registry, written by hand where `zx transpile` would generate it
//! for an app: the islands the tests mount, keyed by the ids their markers carry.
const zx = @import("zx");

pub const components = [_]zx.client.ComponentMeta{
    island("counter", "Counter", @import("counter").Counter),
    island("rows", "Rows", @import("rows").Rows),
    island("toggle", "Toggle", @import("toggle").Toggle),
    island("lifecycle", "Lifecycle", @import("lifecycle").Lifecycle),
    island("jsx", "Jsx", @import("jsx").Jsx),
};

fn island(comptime id: []const u8, comptime name: []const u8, comptime func: anytype) zx.client.ComponentMeta {
    return .{ .id = id, .name = name, .path = name, .route = null, .import = zx.client.ComponentMeta.init(func) };
}

pub const routes = [_]zx.App.Route{};
pub const modules = .{};
pub const workers = struct {};
pub const build_id: u32 = 0;
