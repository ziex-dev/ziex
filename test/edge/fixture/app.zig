const zx = @import("zx");

pub const routes = [_]zx.App.Route{
    .{ .path = "/room/:id", .route = @import("room.zig") },
    .{ .path = "/jobs", .route = @import("jobs.zig") },
};
pub const RoutePaths = enum { @"/room/:id", @"/jobs" };
pub const components = [_]zx.client.ComponentMeta{};
pub const modules = .{};
pub const workers = struct {};
pub const queues = struct {
    pub const jobs = @import("queue.zig");
};
pub const build_id: u32 = 0;
