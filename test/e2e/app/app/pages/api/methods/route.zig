pub fn GET(route: zx.Route) !void {
    route.response.text("get");
}

pub fn PUT(route: zx.Route) !void {
    route.response.text(route.request.text() orelse "");
}

pub fn Route(route: zx.Route) !void {
    route.response.setStatus(.method_not_allowed);
    route.response.text("other");
}

const zx = @import("zx");
