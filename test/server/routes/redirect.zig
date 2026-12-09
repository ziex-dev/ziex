const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    route.response.redirect("/echo?q=moved", null);
}
