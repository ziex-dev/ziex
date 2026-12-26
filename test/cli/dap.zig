const std = @import("std");
const apps = @import("dap_apps");

test "dap > the app that zx dev runs" {
    try std.testing.expect(apps.isAppCopy(".zig-cache/ziex/tmp/a9e78816/app"));
    try std.testing.expect(apps.isAppCopy("/home/a b/cache/ziex/tmp/1/my app"));
    try std.testing.expect(!apps.isAppCopy("/cache/ziex/14006ba15db6476/tnsn"));
    try std.testing.expect(!apps.isAppCopy("ls /cache/ziex/tmp/a9e78816/"));
    try std.testing.expect(!apps.isAppCopy("/cache/notziex/tmp/a9e78816/app"));
}

test "dap > directories contain each other by whole names" {
    try std.testing.expect(apps.isWithin("/a/b", "/a"));
    try std.testing.expect(apps.isWithin("/a", "/a"));
    try std.testing.expect(apps.isWithin("/a", "/"));
    try std.testing.expect(!apps.isWithin("/ab", "/a"));
}
