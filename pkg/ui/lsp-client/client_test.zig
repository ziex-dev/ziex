const std = @import("std");
const lsp = @import("lsp");
const Client = @import("Client.zig");
const Document = @import("Document.zig");
const results = @import("results.zig");
const types = lsp.types;
const t = std.testing;
const Value = std.json.Value;

// A server that keeps its documents as it's told to, and answers with what a test gives it.
const Server = struct {
    arena: std.heap.ArenaAllocator = .init(t.allocator),
    client: Client = undefined,
    capabilities: []const u8 = "{\"textDocumentSync\":2,\"hoverProvider\":true}",
    encoding: lsp.offsets.Encoding = .@"utf-16",
    texts: std.array_hash_map.String(struct { text: []const u8, version: i64 }) = .empty,
    // Everything it got, oldest first.
    log: std.ArrayList([]const u8) = .empty,
    replies: std.array_hash_map.String([]const u8) = .empty,
    last_id: i64 = 0,
    answers: bool = true,
    heard: std.ArrayList([]const u8) = .empty,

    fn start(self: *Server) !void {
        self.client = .init(t.allocator, .{
            .ctx = self,
            .send = send,
            .root_uri = "file:///",
            .handler = .{ .ready = ready, .diagnostics = diagnostics, .message = message, .configuration = configuration, .applyEdit = applyEdit, .refresh = refresh, .ask = ask },
        });
        try self.client.start();
    }

    fn deinit(self: *Server) void {
        self.client.deinit();
        self.arena.deinit();
    }

    fn of(ctx: ?*anyopaque) *Server {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn hear(self: *Server, comptime fmt: []const u8, args: anytype) void {
        const a = self.arena.allocator();
        self.heard.append(a, a.print(fmt, args) catch unreachable) catch unreachable;
    }

    fn ready(ctx: ?*anyopaque, _: *Client) void {
        of(ctx).hear("ready", .{});
    }
    fn diagnostics(ctx: ?*anyopaque, d: *const Document, list: []const types.Diagnostic) void {
        of(ctx).hear("{s} {d}: {s}", .{ d.uri, list.len, if (list.len > 0) results.message(list[0]) else "" });
    }
    fn message(ctx: ?*anyopaque, s: Client.Severity, text: []const u8, shown: bool) void {
        of(ctx).hear("{t} {s}{s}", .{ s, text, if (shown) "!" else "" });
    }
    fn configuration(_: ?*anyopaque, _: std.mem.Allocator, item: types.workspace.configuration.Item) Value {
        return .{ .string = item.section orelse "" };
    }
    fn applyEdit(ctx: ?*anyopaque, _: *Client, e: types.WorkspaceEdit) bool {
        for (results.fileEdits(of(ctx).arena.allocator(), e) catch unreachable) |f| of(ctx).hear("apply {t}", .{f});
        return true;
    }
    fn refresh(ctx: ?*anyopaque, r: Client.Refresh) void {
        of(ctx).hear("refresh {t}", .{r});
    }
    fn ask(_: ?*anyopaque, _: Client.Severity, _: []const u8, actions: []const []const u8) ?usize {
        return actions.len - 1;
    }

    fn send(ctx: ?*anyopaque, bytes: []const u8) !void {
        const self = of(ctx);
        const a = self.arena.allocator();
        const copy = try a.dupe(u8, bytes);
        try self.log.append(a, copy);
        switch (try std.json.parseFromSliceLeaky(lsp.JsonRPCMessage, a, copy, .{})) {
            .request => |r| {
                self.last_id = r.id.number;
                if (!self.answers) return;
                const result = if (std.mem.eql(u8, r.method, "initialize"))
                    try a.print("{{\"capabilities\":{s}}}", .{self.capabilities})
                else
                    self.replies.get(r.method) orelse "null";
                try self.reply(r.id.number, result);
            },
            .notification => |n| {
                const p = if (n.params) |p| p.object else return;
                const uri = if (p.get("textDocument")) |d| d.object.get("uri").?.string else return;
                if (std.mem.eql(u8, n.method, "textDocument/didOpen")) {
                    if (self.texts.contains(uri)) return error.OpenedTwice;
                    const d = p.get("textDocument").?.object;
                    try self.texts.put(a, uri, .{ .text = d.get("text").?.string, .version = d.get("version").?.integer });
                } else if (std.mem.eql(u8, n.method, "textDocument/didClose")) {
                    if (!self.texts.orderedRemove(uri)) return error.NotOpen;
                } else if (std.mem.eql(u8, n.method, "textDocument/didChange")) {
                    const d = self.texts.getPtr(uri) orelse return error.NotOpen;
                    const version = p.get("textDocument").?.object.get("version").?.integer;
                    if (version <= d.version) return error.OldVersion;
                    d.version = version;
                    for (p.get("contentChanges").?.array.items) |c| {
                        const text = c.object.get("text").?.string;
                        const range = c.object.get("range") orelse {
                            d.text = text;
                            continue;
                        };
                        const loc = lsp.offsets.rangeToLoc(d.text, try std.json.parseFromValueLeaky(types.Range, a, range, .{}), self.encoding);
                        d.text = try std.mem.concat(a, u8, &.{ d.text[0..loc.start], text, d.text[loc.end..] });
                    }
                }
            },
            .response => {},
        }
    }

    fn reply(self: *Server, id: i64, result: []const u8) !void {
        try self.client.receive(try self.arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result }));
    }

    fn got(self: *const Server) []const u8 {
        return self.log.items[self.log.items.len - 1];
    }

    fn expectLog(self: *const Server, methods: []const []const u8) !void {
        const from = self.log.items.len - methods.len;
        for (methods, self.log.items[from..]) |m, l| if (std.mem.find(u8, l, m) == null) {
            std.debug.print("expected {s} in {s}\n", .{ m, l });
            return error.WrongMessage;
        };
    }
};

fn expectJson(want: []const u8, got: []const u8) !void {
    try t.expectEqualStrings(want, got);
}

test "client > starts and stops in the protocol's order" {
    var s: Server = .{};
    defer s.deinit();
    s.answers = false;
    try s.start();
    // Opened early, so it's told once the server is ready.
    const d = try s.client.open("file:///a.zig", "zig", "abc");
    try s.client.edit(d, &.{.{ .from = 0, .to = 1, .insert = "X" }});
    try t.expectEqual(1, s.log.items.len);
    try t.expect(std.mem.find(u8, s.got(), "\"processId\":null") != null);
    try t.expect(std.mem.find(u8, s.got(), "\"positionEncodings\":[\"utf-8\",\"utf-16\",\"utf-32\"]") != null);
    try t.expectError(error.NotReady, s.client.request("shutdown", {}, &s, struct {
        fn done(_: *Server, _: Client.Reply("shutdown")) void {}
    }.done));
    s.answers = true;
    try s.reply(s.last_id, "{\"capabilities\":{\"textDocumentSync\":1,\"positionEncoding\":\"utf-8\"},\"serverInfo\":{\"name\":\"zls\"}}");
    try s.expectLog(&.{ "\"initialize\"", "\"initialized\"", "textDocument/didOpen" });
    try t.expectEqualStrings("Xbc", s.texts.get("file:///a.zig").?.text);
    try t.expectEqual(.@"utf-8", s.client.encoding);
    try t.expectEqualStrings("zls", s.client.server.?.name);
    try t.expectEqualStrings("ready", s.heard.items[0]);
    try t.expectError(error.AlreadyOpen, s.client.open("file:///%61.zig", "zig", ""));
    try s.client.stop();
    try s.expectLog(&.{ "\"shutdown\"", "\"exit\"" });
    try t.expectEqual(.stopped, s.client.state);
    // Again, with what is still open.
    s.texts.clearRetainingCapacity();
    try s.client.start();
    try t.expectEqualStrings("Xbc", s.texts.get("file:///a.zig").?.text);
    try s.client.close(d);
    try t.expectEqual(0, s.texts.count());
}

test "client > the server's text follows edits" {
    const pieces = [_][]const u8{ "", "\n", "é", "🠁", "ab\ncd", "x" };
    for ([_][]const u8{ "utf-8", "utf-16", "utf-32" }, [_]lsp.offsets.Encoding{ .@"utf-8", .@"utf-16", .@"utf-32" }) |name, encoding| {
        for ([_]u8{ '1', '2' }) |kind| {
            var s: Server = .{ .encoding = encoding };
            defer s.deinit();
            s.capabilities = try s.arena.allocator().print("{{\"textDocumentSync\":{{\"openClose\":true,\"change\":{c}}},\"positionEncoding\":\"{s}\"}}", .{ kind, name });
            try s.start();
            const d = try s.client.open("file:///a", "zig", "one\ntwo🠁\n");
            var prng: std.Random.DefaultPrng = .init(3);
            const r = prng.random();
            for (0..150) |round| {
                var cuts: [4]u32 = undefined;
                for (&cuts) |*c| {
                    c.* = r.uintAtMost(u32, @intCast(d.text.items.len));
                    while (c.* < d.text.items.len and d.text.items[c.*] & 0xc0 == 0x80) c.* -= 1;
                }
                std.mem.sort(u32, &cuts, {}, std.sort.asc(u32));
                try s.client.edit(d, &.{
                    .{ .from = cuts[0], .to = cuts[1], .insert = pieces[r.uintLessThan(usize, pieces.len)] },
                    .{ .from = cuts[2], .to = @min(cuts[3], cuts[2] + 0), .insert = pieces[r.uintLessThan(usize, pieces.len)] },
                });
                if (round % 3 != 0) continue;
                try s.client.flush(d);
                try t.expectEqualStrings(d.text.items, s.texts.get("file:///a").?.text);
            }
        }
    }
}

const Got = struct {
    text: [64]u8 = undefined,
    len: usize = 0,
    calls: usize = 0,

    fn put(self: *Got, s: []const u8) void {
        @memcpy(self.text[0..s.len], s);
        self.len = s.len;
        self.calls += 1;
    }
    fn hover(self: *Got, r: Client.Reply("textDocument/hover")) void {
        switch (r) {
            .ok => |h| self.put(if (h) |x| x.contents.markup_content.value else "nothing"),
            .failed => |f| self.put(f.message),
            .cancelled => self.put("cancelled"),
        }
    }
    fn ask(self: *Got, c: *Client) !i64 {
        return c.request("textDocument/hover", .{ .textDocument = .{ .uri = "file:///a" }, .position = .{ .line = 0, .character = 0 } }, self, hover);
    }
    fn expect(self: *const Got, want: []const u8, calls: usize) !void {
        try t.expectEqualStrings(want, self.text[0..self.len]);
        try t.expectEqual(calls, self.calls);
    }
};

test "client > requests" {
    var s: Server = .{};
    defer s.deinit();
    try s.start();
    const d = try s.client.open("file:///a", "zig", "abc");
    try s.replies.put(s.arena.allocator(), "textDocument/hover", "{\"contents\":{\"kind\":\"markdown\",\"value\":\"hi\"}}");
    var got: Got = .{};
    // Unsent edits go ahead of it.
    try s.client.edit(d, &.{.{ .from = 3, .to = 3, .insert = "d" }});
    _ = try got.ask(&s.client);
    try got.expect("hi", 1);
    try s.expectLog(&.{ "textDocument/didChange", "textDocument/hover" });
    _ = s.replies.orderedRemove("textDocument/hover");
    _ = try got.ask(&s.client);
    try got.expect("nothing", 2);

    s.answers = false;
    const id = try got.ask(&s.client);
    s.client.cancel(id);
    try got.expect("cancelled", 3);
    try s.expectLog(&.{"$/cancelRequest"});
    // A late answer.
    try s.client.receive("{\"jsonrpc\":\"2.0\",\"id\":" ++ "4" ++ ",\"error\":{\"code\":-32800,\"message\":\"x\"}}");
    try s.reply(id, "null");
    try t.expectEqual(3, got.calls);

    const failing = try got.ask(&s.client);
    try s.client.receive(try s.arena.allocator().print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32801,\"message\":\"modified\"}}}}", .{failing}));
    try got.expect("modified", 4);
    // An answer of the wrong shape.
    const odd = try got.ask(&s.client);
    try s.reply(odd, "{\"contents\":7}");
    try t.expectEqual(5, got.calls);
    _ = try got.ask(&s.client);
    s.client.disconnected();
    try got.expect("cancelled", 6);
    try t.expectError(error.NotReady, got.ask(&s.client));
}

test "client > what the server asks for" {
    var s: Server = .{};
    defer s.deinit();
    try s.start();
    const c = &s.client;
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"workspace/configuration\",\"params\":{\"items\":[{\"section\":\"zls\"},{}]}}");
    try expectJson("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":[\"zls\",\"\"]}", s.got());
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"workspace/workspaceFolders\"}");
    try expectJson("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"uri\":\"file:///\",\"name\":\"workspace\"}]}", s.got());
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"zls/what\",\"params\":{}}");
    try expectJson("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32601,\"message\":\"zls/what\"}}", s.got());
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"workspace/configuration\",\"params\":{}}");
    try t.expect(std.mem.find(u8, s.got(), "-32602") != null);
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"workspace/semanticTokens/refresh\"}");
    try expectJson("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}", s.got());
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"window/showMessageRequest\",\"params\":{\"type\":3,\"message\":\"m\",\"actions\":[{\"title\":\"A\"},{\"title\":\"B\"}]}}");
    try expectJson("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"title\":\"B\"}}", s.got());
    try c.receive(
        \\{"jsonrpc":"2.0","id":6,"method":"workspace/applyEdit","params":{"edit":{"documentChanges":[
        \\{"textDocument":{"uri":"file:///a","version":null},"edits":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"x"}]},
        \\{"kind":"create","uri":"file:///b"},{"kind":"rename","oldUri":"file:///b","newUri":"file:///c"},{"kind":"delete","uri":"file:///c"}]}}}
    );
    try expectJson("{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"applied\":true}}", s.got());

    try t.expect(c.supports("textDocument/hover") and !c.supports("textDocument/formatting"));
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"client/registerCapability\",\"params\":{\"registrations\":[{\"id\":\"f\",\"method\":\"textDocument/formatting\"}]}}");
    try t.expect(c.supports("textDocument/formatting"));
    try c.receive("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"client/unregisterCapability\",\"params\":{\"unregisterations\":[{\"id\":\"f\",\"method\":\"textDocument/formatting\"}]}}");
    try t.expect(!c.supports("textDocument/formatting"));

    try c.receive("{\"jsonrpc\":\"2.0\",\"method\":\"window/showMessage\",\"params\":{\"type\":1,\"message\":\"bad\"}}");
    try c.receive("{\"jsonrpc\":\"2.0\",\"method\":\"$/unknown\",\"params\":{}}");
    const want = [_][]const u8{ "ready", "refresh semantic_tokens", "apply edit", "apply create", "apply rename", "apply delete", "error bad!" };
    try t.expectEqual(want.len, s.heard.items.len);
    for (want, s.heard.items) |w, h| try t.expectEqualStrings(w, h);
}

test "client > only diagnostics of the text as it is" {
    var s: Server = .{};
    defer s.deinit();
    try s.start();
    const d = try s.client.open("file:///a", "zig", "abc");
    const old = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///a\",\"version\":1,\"diagnostics\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"message\":\"m\"}]}}";
    try s.client.receive(old);
    try t.expectEqualStrings("file:///a 1: m", s.heard.items[1]);
    try s.client.edit(d, &.{.{ .from = 0, .to = 1 }});
    try s.client.receive(old);
    try s.client.flush(d);
    try s.client.receive(old);
    try t.expectEqual(2, s.heard.items.len);
}

test "client > servers that don't sync" {
    var s: Server = .{ .capabilities = "{}" };
    defer s.deinit();
    try s.start();
    const d = try s.client.open("file:///a", "zig", "abc");
    try s.client.edit(d, &.{.{ .from = 0, .to = 1 }});
    try s.client.flush(d);
    try s.client.saved(d);
    try s.client.close(d);
    try s.expectLog(&.{"\"initialized\""});
}

test "results > edits" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var d: Document = try .init(t.allocator, "file:///a", "zig", "one two\nthree");
    defer d.deinit();
    const at = struct {
        fn edit(line: u32, from: u32, to: u32, text: []const u8) types.TextEdit {
            return .{ .range = .{ .start = .{ .line = line, .character = from }, .end = .{ .line = line, .character = to } }, .newText = text };
        }
    }.edit;
    const got = try results.edits(arena, &d, &.{ at(1, 0, 5, "3"), at(0, 4, 4, "a"), at(0, 4, 4, "b"), at(0, 0, 3, "1") }, .@"utf-16");
    try d.edit(got, .@"utf-16");
    try t.expectEqualStrings("1 abtwo\n3", d.text.items);
    try t.expectError(error.Overlapping, results.edits(arena, &d, &.{ at(0, 0, 3, ""), at(0, 2, 4, "") }, .@"utf-16"));
}

test "results > semantic tokens" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var d: Document = try .init(t.allocator, "file:///a", "zig", "é ab\n\ncd");
    defer d.deinit();
    const got = try results.semanticTokens(arena, &d, &.{ 0, 0, 1, 4, 0, 0, 2, 2, 5, 3, 2, 0, 2, 6, 0, 9, 0, 1, 1, 0 }, .@"utf-16");
    try t.expectEqualSlices(results.Token, &.{
        .{ .from = 0, .to = 2, .type = 4, .modifiers = 0 },
        .{ .from = 3, .to = 5, .type = 5, .modifiers = 3 },
        .{ .from = 7, .to = 9, .type = 6, .modifiers = 0 },
    }, got);
    try t.expectEqualSlices(u32, &.{ 9, 2, 3, 7, 8 }, try results.tokensDelta(arena, &.{ 1, 2, 3, 4, 5 }, &.{ .{ .start = 3, .deleteCount = 2, .data = &.{ 7, 8 } }, .{ .start = 0, .deleteCount = 1, .data = &.{9} } }));
    try t.expectError(error.InvalidDelta, results.tokensDelta(arena, &.{1}, &.{.{ .start = 1, .deleteCount = 1 }}));
}

test "results > places and texts" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = "{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":1}}";
    for ([_][]const u8{
        "{\"uri\":\"u\",\"range\":" ++ r ++ "}",
        "[{\"uri\":\"u\",\"range\":" ++ r ++ "}]",
        "[{\"targetUri\":\"u\",\"targetRange\":" ++ r ++ ",\"targetSelectionRange\":" ++ r ++ "}]",
    }) |json| {
        const result = try std.json.parseFromSliceLeaky(lsp.ResultType("textDocument/definition"), arena, json, .{});
        const got = try results.targets(arena, result);
        try t.expectEqual(1, got.len);
        try t.expectEqualStrings("u", got[0].uri);
        try t.expectEqual(1, got[0].range.start.line);
    }
    for ([_][2][]const u8{
        .{ "{\"contents\":\"a\"}", "a" },
        .{ "{\"contents\":[{\"language\":\"zig\",\"value\":\"x\"},\"b\"]}", "```zig\nx\n```\n\nb" },
        .{ "{\"contents\":{\"kind\":\"plaintext\",\"value\":\"a*b\"}}", "a\\*b" },
    }) |case| {
        const h = try std.json.parseFromSliceLeaky(types.Hover, arena, case[0], .{});
        try t.expectEqualStrings(case[1], try results.hover(arena, h));
    }
}
