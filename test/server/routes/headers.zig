const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    const value = route.request.headers.get("x-test") orelse "";
    route.response.headers.set("x-echo", value);
    route.response.text(value);
}
