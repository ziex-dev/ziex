pub fn PUT(route: zx.Route) !void {
    route.response.text("Hello, World!");
}

const zx = @import("zx");
