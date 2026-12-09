const zx = @import("zx");

pub fn POST(route: zx.Route) !void {
    route.response.setStatus(.too_many_requests);
    route.response.text("slow down");
}
