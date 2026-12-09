const std = @import("std");
const zx = @import("zx");
const mcp = zx.mcp;

// Bearer "secret" required; `?sse=1` answers as an event stream.
const Ctx = struct {
    arena: std.mem.Allocator,
    session_id: []const u8,
    protocol_version: []const u8,
};

const Tools = mcp.Server(*Ctx);

pub fn GET(route: zx.Route) !void {
    return POST(route);
}

pub fn POST(route: zx.Route) !void {
    const headers = route.request.headers;
    const token = mcp.oauth.bearer(headers.get("authorization")) orelse "";
    if (!std.mem.eql(u8, token, "secret")) {
        route.response.setStatus(.unauthorized);
        route.response.headers.append("WWW-Authenticate", try mcp.oauth.wwwAuthenticate(route.arena, .{
            .resource_metadata_url = "http://localhost/.well-known/oauth-protected-resource",
            .scope = "mcp",
        }));
        route.response.setContentType(.@"application/json");
        return route.response.text(try mcp.oauth.writeOAuthError(route.arena, "invalid_token", "Authentication required"));
    }

    var server = Tools.init(route.arena, .{ .name = "test", .version = "1.0.0", .instructions = "hi" });
    defer server.deinit();
    try server.addTool(.{
        .name = "echo",
        .description = "Echo text",
        .input_schema_json =
        \\{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}
        ,
        .annotations = .{ .read_only_hint = true },
    }, echo);
    try server.addTool(.{ .name = "whoami" }, whoami);
    try server.addTool(.{ .name = "fail" }, fail);

    var c: Ctx = .{
        .arena = route.arena,
        .session_id = headers.get("mcp-session-id") orelse "",
        .protocol_version = headers.get("mcp-protocol-version") orelse "",
    };
    route.response.headers.append(mcp.session_id_header, "s1");

    if (route.request.query.get("sse") == null) return server.serve(route, &c);

    const reply = try server.handleMessage(route.arena, &c, route.request.text() orelse "");
    if (reply.len == 0) return route.response.setStatus(.accepted);
    route.response.headers.append("Content-Type", "text/event-stream");
    route.response.text(try route.arena.print(
        \\event: message
        \\data: {{"jsonrpc":"2.0","method":"notifications/message","params":{{"level":"info","data":"working"}}}}
        \\
        \\event: message
        \\data: {s}
        \\
        \\
    , .{reply}));
}

fn echo(c: *Ctx, args: ?std.json.Value) anyerror!mcp.ToolResult {
    const text = (args orelse return error.MissingArgs).object.get("text") orelse return error.MissingArgs;
    return mcp.ToolResult.text(c.arena, text.string);
}

fn whoami(c: *Ctx, _: ?std.json.Value) anyerror!mcp.ToolResult {
    return mcp.ToolResult.text(c.arena, try c.arena.print("{s} {s}", .{ c.session_id, c.protocol_version }));
}

fn fail(_: *Ctx, _: ?std.json.Value) anyerror!mcp.ToolResult {
    return error.Boom;
}
