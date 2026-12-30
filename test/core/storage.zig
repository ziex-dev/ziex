const std = @import("std");
const zx = @import("zx");

const Storage = zx.App.Server.Devtool.Storage;
const protocol = zx.util.devtool.storage;

const io = std.testing.io;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn send(arena: std.mem.Allocator, request: protocol.Request) !protocol.Response {
    const body = try std.json.Stringify.valueAlloc(arena, request, .{});
    const json = try Storage.handle(arena, io, body);
    return std.json.parseFromSliceLeaky(protocol.Response, arena, json, .{});
}

fn find(entries: []const protocol.Entry, path: []const u8) ?protocol.Entry {
    for (entries) |e| if (std.mem.eql(u8, e.path, path)) return e;
    return null;
}

test "storage > only the devtool and local pages are trusted" {
    for ([_]?[]const u8{ null, "chrome-extension://abcdef", "https://devtool.ziex.dev", "http://localhost:3000", "http://127.0.0.1:8080", "http://[::1]:3000" }) |origin|
        try expect(zx.util.devtool.origin.trusted(origin));
    for ([_][]const u8{ "null", "https://example.com", "http://localhost.example.com", "https://devtool.ziex.dev.example.com", "file://localhost" }) |origin|
        try expect(!zx.util.devtool.origin.trusted(origin));
}

test "storage > files stay inside their root" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Storage.env = .{ .data_dir = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    defer Storage.env = .{};

    try expectEqual(null, (try send(arena, .{ .op = .write, .source = "fs:data", .path = "a/b.txt", .value = "hi" })).err);
    const root = try send(arena, .{ .op = .list, .source = "fs:data" });
    try expect(find(root.entries, "a/").?.dir);
    const sub = try send(arena, .{ .op = .list, .source = "fs:data", .path = "a/" });
    try expectEqual(2, find(sub.entries, "a/b.txt").?.size.?);
    const read = (try send(arena, .{ .op = .read, .source = "fs:data", .path = "a/b.txt" })).value.?;
    try expectEqualStrings("hi", read.data);
    try expect(!read.readonly);

    // Not a whole tree.
    try expect((try send(arena, .{ .op = .delete, .source = "fs:data", .path = "a/" })).err != null);
    try expectEqual(null, (try send(arena, .{ .op = .delete, .source = "fs:data", .path = "a/b.txt" })).err);
    try expectEqualStrings("Not found. It may have been deleted or expired.", (try send(arena, .{ .op = .read, .source = "fs:data", .path = "a/b.txt" })).err.?);

    for ([_][]const u8{ "/etc/passwd", "../x", "a/../../x", "a//b", "./a", "C:/x", "a\\..\\x" }) |path| {
        for ([_]protocol.Op{ .read, .write, .delete, .list }) |op|
            try expectEqualStrings("Invalid path.", (try send(arena, .{ .op = op, .source = "fs:data", .path = path })).err.?);
    }
}

test "storage > project files are read-only and .env is hidden" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const read = (try send(arena, .{ .op = .read, .source = "fs:project", .path = "build.zig.zon" })).value.?;
    try expect(read.readonly);
    for ([_]protocol.Op{ .write, .delete }) |op|
        try expectEqualStrings("This storage is read-only.", (try send(arena, .{ .op = op, .source = "fs:project", .path = "build.zig.zon" })).err.?);
    for ([_][]const u8{ ".env", "config/.env.local", ".ENV" }) |path|
        try expectEqualStrings("Not shown: .env files usually hold secrets.", (try send(arena, .{ .op = .read, .source = "fs:project", .path = path })).err.?);
}

test "storage > kv lists, edits and finds namespaces" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    var fs: zx.Kv.Fs = .{ .io = io, .subdir = dir };
    const old = zx.kv;
    zx.kv = fs.kv();
    defer zx.kv = old;
    Storage.env = .{ .kv_dir = dir };
    defer Storage.env = .{};

    try zx.kv.put("one", "1", .{});
    try zx.kv.scoped(.carts).put("two", "2", .{});

    const sources = (try send(arena, .{ .op = .sources })).sources;
    var found: usize = 0;
    for (sources) |s| {
        if (std.mem.eql(u8, s.id, "kv:default") or std.mem.eql(u8, s.id, "kv:carts")) found += 1;
    }
    try expectEqual(2, found);

    try expect(find((try send(arena, .{ .op = .list, .source = "kv:default" })).entries, "one") != null);
    try expectEqualStrings("2", (try send(arena, .{ .op = .read, .source = "kv:carts", .path = "two" })).value.?.data);
    try expectEqual(null, (try send(arena, .{ .op = .write, .source = "kv:carts", .path = "two", .value = "3" })).err);
    try expectEqualStrings("3", (try zx.kv.scoped(.carts).get(arena, "two")).?);
    try expectEqual(null, (try send(arena, .{ .op = .delete, .source = "kv:carts", .path = "two" })).err);
    try expect((try send(arena, .{ .op = .read, .source = "kv:carts", .path = "two" })).err != null);
    try expectEqualStrings("Invalid path.", (try send(arena, .{ .op = .list, .source = "kv:../x" })).err.?);
}

test "storage > db runs, checks and describes its schema" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try zx.Db.open(gpa, io, try .parse("sqlite::memory:"), .{});
    defer db.deinit();
    const old = zx.db;
    zx.db = db;
    defer zx.db = old;
    Storage.env = .{ .engine = .sqlite };
    defer Storage.env = .{};

    const ran = (try send(arena, .{ .op = .query, .source = "db", .limit = 2, .statements = &.{
        .{ .sql = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)" },
        .{ .sql = "INSERT INTO notes (body) VALUES ('a'), ('b'), (?)", .params = &.{.{ .text = "c" }} },
        .{ .sql = "SELECT body FROM notes ORDER BY id" },
        .{ .sql = "SELECT nope FROM notes" },
        .{ .sql = "DROP TABLE notes" },
    } })).statements;
    // Stops at the failure.
    try expectEqual(4, ran.len);
    try expectEqual(3, ran[1].changes);
    try expectEqual(2, ran[2].rows.len);
    try expectEqual(3, ran[2].total);
    try expectEqualStrings("b", ran[2].rows[1][0].text);
    try expect(ran[3].err != null);

    // Checking never runs the statement.
    const checked = (try send(arena, .{ .op = .check, .source = "db", .statements = &.{ .{ .sql = "DELETE FROM notes" }, .{ .sql = "SELEC 1" } } })).statements;
    try expectEqual(null, checked[0].err);
    try expect(checked[1].err != null);
    try expectEqual(3, (try send(arena, .{ .op = .query, .source = "db", .statements = &.{.{ .sql = "SELECT count(*) FROM notes" }} })).statements[0].rows[0][0].integer);

    // Read-only mode is the server's to keep.
    const refused = (try send(arena, .{ .op = .query, .source = "db", .readonly = true, .statements = &.{ .{ .sql = "SELECT 1" }, .{ .sql = "DELETE FROM notes" } } })).statements;
    try expectEqual(1, refused.len);
    try expect(refused[0].err != null);
}

test "storage > unknown requests are answered, not thrown" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", "{", "[]", "{\"op\":\"list\",\"source\":\"nope\"}", "{\"op\":\"query\",\"source\":\"db\"}" }) |body|
        try expect(std.mem.startsWith(u8, try Storage.handle(arena, io, body), "{\"err\":"));
}

test "storage value > text, binary and a cut inside a character" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text: protocol.Value = try .of(arena, "héllo");
    try expectEqual(.text, text.encoding);
    try expectEqualStrings("héllo", text.data);

    const binary: protocol.Value = try .of(arena, "\xff\x00");
    try expectEqual(.base64, binary.encoding);
    try expectEqualStrings("/wA=", binary.data);

    const long = try arena.alloc(u8, protocol.max_value_len + 1);
    @memset(long, 'a');
    @memcpy(long[protocol.max_value_len - 1 ..], "é");
    const cut: protocol.Value = try .of(arena, long);
    try expect(cut.truncated);
    try expectEqual(.text, cut.encoding);
    try expectEqual(protocol.max_value_len - 1, cut.data.len);
}
