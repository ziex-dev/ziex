const std = @import("std");
const jetzig = @import("jetzig");

pub fn index(request: *jetzig.Request) !jetzig.View {
    const params = try request.queryParams();
    const n = std.fmt.parseInt(u32, params.getT(.string, "n") orelse "0", 10) catch 0;
    var root = try request.data(.object);
    try root.put("n", n);
    return request.render(.ok);
}
