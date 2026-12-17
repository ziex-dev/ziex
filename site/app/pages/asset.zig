const std = @import("std");
const static_assets = @import("static_assets");

pub fn url(comptime path: []const u8) []const u8 {
    return comptime versioned(path);
}

fn versioned(comptime path: []const u8) []const u8 {
    const prefix = "/assets/";
    if (!std.mem.startsWith(u8, path, prefix)) @compileError("asset.url expects an /assets/ path: " ++ path);
    const data = static_assets.bytes(path[prefix.len..]);
    @setEvalBranchQuota(10 * data.len + 1000);
    const hash: u32 = @truncate(std.hash.Wyhash.hash(0, data));
    return std.fmt.comptimePrint("{s}?v={x:0>8}", .{ path, hash });
}
