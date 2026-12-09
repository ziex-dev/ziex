const std = @import("std");
const zx = @import("zx");
const sse = @import("sse.zig");

const Body = struct {
    model: []const u8,
    messages: []const struct { role: []const u8, content: []const u8 },
    max_tokens: ?u32 = null,
    stream: bool = false,
};

// Replies `<model>|<role initials>|<last message>`.
pub fn POST(route: zx.Route) !void {
    const auth = route.request.headers.get("authorization") orelse "";
    if (!std.mem.eql(u8, auth, "Bearer test-key")) {
        route.response.setStatus(.unauthorized);
        return route.response.text("unauthorized");
    }

    const body = try std.json.parseFromSliceLeaky(Body, route.arena, route.request.text() orelse "", .{ .ignore_unknown_fields = true });
    var roles: std.ArrayList(u8) = .empty;
    for (body.messages) |m| try roles.append(route.arena, m.role[0]);
    const last = body.messages[body.messages.len - 1].content;

    const reply = try route.arena.print("{s}|{s}|{s}", .{ body.model, roles.items, last });
    const finish = if (body.max_tokens != null) "length" else "stop";
    const usage = .{ .prompt_tokens = body.messages.len, .completion_tokens = 2 };

    if (!body.stream) return route.response.json(.{
        .choices = .{.{ .message = .{ .content = reply }, .finish_reason = finish }},
        .usage = usage,
    }, .{});

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(route.arena, ": keep-alive\n\n");
    const fail = std.mem.eql(u8, body.model, "gpt-error");
    var it = sse.chunks(reply);
    while (it.next()) |delta| {
        try sse.event(route.arena, &out, null, .{ .choices = .{.{ .delta = .{ .content = delta } }} });
        if (fail) {
            try sse.event(route.arena, &out, "error", .{ .@"error" = .{ .type = "invalid_request_error", .code = "tool_use_failed", .message = "Tool choice is none, but model called a tool" } });
            return route.response.text(out.items);
        }
    }
    try sse.event(route.arena, &out, null, .{ .choices = .{.{ .delta = .{ .content = @as(?[]const u8, null) }, .finish_reason = finish }}, .@"error" = @as(?[]const u8, null) });
    try sse.event(route.arena, &out, null, .{ .choices = [_]u32{}, .usage = usage });
    try out.appendSlice(route.arena, "data: [DONE]\n\n");
    route.response.text(out.items);
}
