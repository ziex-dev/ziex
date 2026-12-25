//! Streams `zx.ai.gen.stream` / `streamImage` over a WebSocket for the AI chat example.
//!
//! Client sends one JSON text frame:
//!   `{"mode":"text","messages":[{"role":"user","content":"..."}],"api_key":"...?"}`
//!   `{"mode":"image","prompt":"...","api_key":"...?"}`
//! Text: plain delta frames, then `[DONE]` (or `error:Name`).
//! Image: for each partial/final PNG: text `image-bin` then one binary frame, then `[DONE]`.

pub fn GET(route: zx.Route) !void {
    try route.socket.upgrade({});
}

pub fn Socket(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
    handle(socket, message) catch |err| sendError(socket, err) catch {};
}

fn handle(socket: zx.Route.Socket, message: zx.Route.Socket.Message) !void {
    const req = std.json.parseFromSliceLeaky(Request, socket.arena, message.bytes(), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.InvalidRequest;
    const key = std.mem.trim(u8, req.api_key orelse "", " \t\r\n");
    const api_key = if (key.len > 0) key else null;

    if (std.mem.eql(u8, req.mode, "image")) return handleImage(socket, req.prompt orelse "", api_key);
    try handleText(socket, req.messages, api_key);
}

fn handleText(socket: zx.Route.Socket, wire: []const zx.Ai.ui.Message, api_key: ?[]const u8) !void {
    const messages = try zx.Ai.ui.messages(socket.arena, wire);
    if (messages.len == 0) return error.InvalidRequest;

    const stream = try zx.ai.gen.stream(socket.allocator, .{
        .model = "gpt-4o-mini",
        .system = "You are a helpful assistant in a short chat demo. Keep replies concise.",
        .messages = messages,
        .max_tokens = 400,
        .api_key = api_key,
    });
    defer stream.deinit();

    while (try stream.next()) |event| switch (event) {
        .text => |delta| try socket.send(.{ .text = delta }),
        .image => {},
    };
    try socket.send(.{ .text = "[DONE]" });
}

fn handleImage(socket: zx.Route.Socket, prompt_raw: []const u8, api_key: ?[]const u8) !void {
    const prompt = std.mem.trim(u8, prompt_raw, " \t\r\n");
    if (prompt.len == 0) return error.InvalidRequest;

    const stream = try zx.ai.gen.streamImage(socket.allocator, .{
        .model = "gpt-image-1-mini",
        .prompt = prompt,
        .size = "1024x1024",
        .quality = "low",
        .partial_images = 2,
        .api_key = api_key,
    });
    defer stream.deinit();

    var sent: usize = 0;
    while (try stream.next()) |event| switch (event) {
        .text => {},
        .image => |img| {
            const bytes = try img.decode(socket.allocator);
            defer socket.allocator.free(bytes);
            // Raw bytes in a binary frame rather than megabytes of base64 text.
            try socket.send(.{ .text = "image-bin" });
            try socket.send(.{ .binary = bytes });
            sent += 1;
        },
    };
    if (sent == 0) return error.InvalidResponse;
    try socket.send(.{ .text = "[DONE]" });
}

fn sendError(socket: zx.Route.Socket, err: anyerror) !void {
    try socket.send(.{ .text = try socket.arena.print("error:{s}", .{@errorName(err)}) });
}

const Request = struct {
    mode: []const u8 = "text",
    messages: []const zx.Ai.ui.Message = &.{},
    prompt: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
};

const std = @import("std");
const zx = @import("zx");
