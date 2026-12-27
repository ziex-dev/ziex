const std = @import("std");
const zx = @import("zx");

const Mcp = zx.util.devtool.Mcp;
const gpa = std.testing.allocator;
const expect = std.testing.expect;

// Answers like the app and the dev server would, and keeps what it was asked.
const Fake = struct {
    app_running: bool = true,
    app: []const u8 = "{}",
    local: []const u8 = "{}",
    path: []const u8 = "",
    mode: []const u8 = "",
    body: []const u8 = "",

    fn ask(ptr: *anyopaque, _: std.mem.Allocator, a: Mcp.Ask) anyerror![]const u8 {
        const f: *Fake = @ptrCast(@alignCast(ptr));
        if (!f.app_running) return error.AppUnavailable;
        f.path = a.path;
        f.mode = a.headers[0].value;
        f.body = a.body orelse "";
        return f.app;
    }

    fn know(ptr: *anyopaque, _: std.mem.Allocator, _: Mcp.Local) anyerror![]const u8 {
        const f: *Fake = @ptrCast(@alignCast(ptr));
        return f.local;
    }

    fn call(f: *Fake, arena: std.mem.Allocator, tool: []const u8, args: []const u8) ![]const u8 {
        const body = try arena.print(
            \\{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"{s}","arguments":{s}}}}}
        , .{ tool, args });
        return (try Mcp.reply(arena, .{ .ptr = f, .askFn = &ask, .localFn = &know }, body, .{})).body;
    }
};

fn has(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("no \"{s}\" in: {s}\n", .{ part, text });
    return error.TestUnexpectedResult;
}

test "mcp > lists valid tools" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const reply = try Mcp.reply(arena, .{ .ptr = &fake, .askFn = &Fake.ask, .localFn = &Fake.know }, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", .{});
    const List = struct { result: struct { tools: []const struct { name: []const u8, inputSchema: struct { type: []const u8, required: []const []const u8 } } } };
    const list = try std.json.parseFromSliceLeaky(List, arena, reply.body, .{ .ignore_unknown_fields = true });
    try expect(list.result.tools.len >= 17);
}

test "mcp > build errors are readable while the app is down" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .app_running = false, .local =
        \\{"type":"error","diagnostics":[{"file":"app/pages/page.zx","line":3,"col":7,"kind":"error","message":"expected ';'","source":"3 | x"}]}
    };
    try has(try fake.call(arena, "build_status", "{}"), "app/pages/page.zx:3:7: error: expected ';'");
    const down = try fake.call(arena, "list_routes", "{}");
    try has(down, "\"isError\":true");
    try has(down, "isn't running");
}

test "mcp > tools ask the app what its panels ask" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};

    _ = try fake.call(arena, "query_database", "{\"sql\":\"SELECT 1\"}");
    const query = try std.json.parseFromSliceLeaky(zx.util.devtool.storage.Request, arena, fake.body, .{});
    try expect(query.readonly);
    try std.testing.expectEqualStrings("SELECT 1", query.statements[0].sql);
    try std.testing.expectEqualStrings("storage", fake.mode);

    try has(try fake.call(arena, "set_flag", "{\"key\":\"new\",\"value\":true}"), "Set.");
    const flag = try std.json.parseFromSliceLeaky(zx.util.devtool.services.Request, arena, fake.body, .{});
    try std.testing.expectEqualStrings("true", flag.value.?);
    _ = try fake.call(arena, "set_flag", "{\"key\":\"new\",\"value\":null}");
    try std.testing.expectEqual(null, (try std.json.parseFromSliceLeaky(zx.util.devtool.services.Request, arena, fake.body, .{})).value);

    fake.app = "Page";
    _ = try fake.call(arena, "component_tree", "{\"path\":\"/users/1\"}");
    try std.testing.expectEqualStrings("/users/1", fake.path);
    for ([_][]const u8{ "//x y", "http://example.com", "" }) |bad|
        try has(try fake.call(arena, "component_tree", try arena.print("{{\"path\":\"{s}\"}}", .{bad})), "\"isError\":true");
    fake.app = "{\"err\":\"Not found.\"}";
    try has(try fake.call(arena, "read_storage", "{\"source\":\"kv:default\",\"path\":\"x\"}"), "\"isError\":true");
    try has(try fake.call(arena, "send_message", "{\"message\":\"x\"}"), "either a connection or a topic");
    try has(try fake.call(arena, "read_storage", "{}"), "Invalid arguments");
}

test "mcp > bundle size lists the app's own files and their change" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .local =
        \\{"files":[{"path":"assets/_/app.dev.wasm","size":90,"code":50,"data":9,"previous":40,"modules":[{"name":"pages.page","origin":"app","size":30,"previous":20,"items":[{"name":"Counter","size":30}]},{"name":"mem","origin":"std","size":20}]}]}
    };
    const short = try fake.call(arena, "bundle_size", "{}");
    try has(short, "pages.page (app): 30 (+10)");
    try expect(std.mem.find(u8, short, "mem (std)") == null);
    try has(try fake.call(arena, "bundle_size", "{\"module\":\"pages\"}"), "Counter: 30");
}
