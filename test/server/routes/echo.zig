const zx = @import("zx");

pub fn POST(route: zx.Route) !void {
    const body = route.request.text() orelse "";
    route.response.text(body);
}

pub fn GET(route: zx.Route) !void {
    route.response.text(route.request.query.get("q") orelse "");
}
