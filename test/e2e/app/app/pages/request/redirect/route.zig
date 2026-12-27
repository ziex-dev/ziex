pub fn GET(route: zx.Route) !void {
    route.response.redirect("/request/read?page=7", .see_other);
}

const zx = @import("zx");
