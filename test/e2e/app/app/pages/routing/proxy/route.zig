pub fn GET(route: zx.Route) !void {
    route.response.text("handled");
}

const zx = @import("zx");
