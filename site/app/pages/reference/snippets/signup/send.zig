const zx = @import("zx");
const jobs = @import("queue.zig");

const emails = zx.Queue.of(jobs);

pub fn POST(route: zx.Route) !void {
    const form = route.request.form();
    const email = form.get("email") orelse return route.response.setStatus(.bad_request);

    try emails.send(route.io, jobs.welcome, .{email}, .{ .delay = .fromSeconds(60) });
    route.response.text("Check your inbox in a minute.");
}
