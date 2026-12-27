pub fn GET(route: zx.Route) !void {
    const req = route.request;
    try route.response.json(.{
        .page = req.query.as("page", u32),
        .header = req.headers.get("X-Test"),
        .cookie = req.cookies.get("visitor"),
    }, .{});
}

const zx = @import("zx");
