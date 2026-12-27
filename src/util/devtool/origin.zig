// Who may call the devtool's endpoints that read or change app data. They answer with open CORS,
// so web pages other than the devtool are turned away. Browsers put `Origin` on every POST.
const std = @import("std");

pub fn trusted(origin: ?[]const u8) bool {
    const value = origin orelse return true;
    const uri = std.Uri.parse(value) catch return false;
    for ([_][]const u8{ "chrome-extension", "moz-extension", "safari-web-extension" }) |scheme| {
        if (std.mem.eql(u8, uri.scheme, scheme)) return true;
    }
    if (std.mem.eql(u8, value, "https://devtool.ziex.dev")) return true;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return false;
    const host = switch (uri.host orelse return false) {
        inline else => |h| h,
    };
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]" }) |local| {
        if (std.mem.eql(u8, host, local)) return true;
    }
    return false;
}
