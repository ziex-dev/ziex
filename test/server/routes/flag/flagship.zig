const std = @import("std");
const zx = @import("zx");

pub fn POST(route: zx.Route) !void {
    const auth = route.request.headers.get("authorization") orelse "";
    if (!std.mem.eql(u8, auth, "Bearer cf-token")) {
        route.response.setStatus(.forbidden);
        return route.response.text("forbidden");
    }
    if (!std.mem.endsWith(u8, route.request.pathname, "/accounts/acc/flagship/apps/app/evaluate")) {
        route.response.setStatus(.not_found);
        return route.response.text("no such app");
    }

    const Body = struct { flagKey: []const u8, context: struct { targetingKey: ?[]const u8 = null } };
    const body = try std.json.parseFromSliceLeaky(Body, route.arena, route.request.text() orelse "", .{ .ignore_unknown_fields = true });

    const Key = enum { checkout, wrapped, mismatch, missing, bad };
    switch (std.meta.stringToEnum(Key, body.flagKey) orelse .missing) {
        .checkout => try route.response.json(.{
            .flagKey = body.flagKey,
            .value = body.context.targetingKey != null,
            .variant = "new",
            .reason = "TARGETING_MATCH",
        }, .{}),
        .wrapped => try route.response.json(.{
            .success = true,
            .result = .{ .flagKey = body.flagKey, .value = "v2", .variant = "new", .reason = "DEFAULT" },
        }, .{}),
        .mismatch => try route.response.json(.{ .flagKey = body.flagKey, .value = false, .errorCode = "TYPE_MISMATCH" }, .{}),
        .missing => {
            route.response.setStatus(.not_found);
            try route.response.json(.{ .success = false }, .{});
        },
        .bad => {
            route.response.setStatus(.bad_request);
            try route.response.json(.{ .success = false }, .{});
        },
    }
}
