// Transport for the kit's storage explorer: HTTP to the dev app for server storage, evals in the
// inspected page for the browser's.
const std = @import("std");
const zx = @import("zx");
const kit = @import("kit");
const api = @import("../api.zig");
const data = @import("../data.zig");
const panel = @import("../panel.zig");

const gpa = zx.allocator;
const Side = kit.studio.Remote.Side;

pub const explorer = kit.studio.Explorer(struct {
    pub const send = sendRequest;
    pub const unavailable = whyUnavailable;
    pub const highlighter = kit.code_editor.highlighter.through(zx.client.Worker.of(@import("worker.zig")));
});

pub fn invalidate() void {
    explorer.reload();
}

fn whyUnavailable(side: Side) ?[]const u8 {
    if (comptime !zx.platform.isClient()) return null;
    _ = data.loadSettings();
    return switch (side) {
        .server => null,
        .browser => if (panel.inspecting()) null else "Open Ziex DevTools as a browser extension to see the page's own storage.",
    };
}

fn sendRequest(side: Side, id: u32, json: []const u8) void {
    if (comptime !zx.platform.isClient()) return;
    _ = data.loadSettings();
    switch (side) {
        .server => post(id, json) catch explorer.client.receive(id, null),
        .browser => if (!panel.storage(id, json)) explorer.client.receive(id, null),
    }
}

const Post = struct { id: u32, url: []const u8, payload: []const u8 };

fn post(id: u32, json: []const u8) !void {
    const ctx = try gpa.create(Post);
    errdefer gpa.destroy(ctx);
    const url = api.storageUrl(gpa) orelse return error.OutOfMemory;
    errdefer gpa.free(url);
    ctx.* = .{ .id = id, .url = url, .payload = try gpa.dupe(u8, json) };
    var client: zx.http.Client = .{ .io = zx.io.default(), .allocator = gpa };
    client.fetchThen(.{
        .url = ctx.url,
        .method = .POST,
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .payload = ctx.payload,
    }, ctx, onPosted);
}

fn onPosted(ctx: *Post, result: zx.http.Client.Error!zx.http.Client.Result) void {
    const id = ctx.id;
    gpa.free(ctx.url);
    gpa.free(ctx.payload);
    gpa.destroy(ctx);
    const r = result catch return explorer.client.receive(id, null);
    const status: u16 = @backingInt(r.status);
    explorer.client.receive(id, if (status < 400 or status == 403) r.body else null);
}
