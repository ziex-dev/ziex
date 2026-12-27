pub fn GET(route: zx.Route) !void {
    route.response.text("secret");
}

const zx = @import("zx");
