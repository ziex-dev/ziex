const std = @import("std");
const zx = @import("zx");

const Telemetry = zx.Telemetry;
const t = std.testing;

fn recordRequest(telemetry: Telemetry) void {
    var request = telemetry.trace(t.io).start("http.server", .server);
    request.set("http.request.method", "GET");
    request.set("url.path", "/users");
    var db = request.trace().start("db", .client);
    db.set("db.operation.name", "all");
    db.set("db.query.text", "SELECT * FROM users");
    db.set("db.response.returned_rows", 3);
    db.end();
    var failed = request.trace().start("load", .internal);
    failed.fail(error.Boom);
    failed.end();
    request.set("http.response.status_code", 200);
    request.end();
}

fn parse(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, t.allocator, text, .{});
}

test "otlp > spans serialize as OTLP JSON" {
    const Capture = struct {
        var buf: [2048]u8 = undefined;
        var len: usize = 0;
        fn enabled(_: ?*anyopaque, _: []const u8, _: Telemetry.Kind) bool {
            return true;
        }
        fn end(_: ?*anyopaque, span: *const Telemetry.Span) void {
            if (!std.mem.eql(u8, span.name, "db")) return;
            var w = std.Io.Writer.fixed(&buf);
            Telemetry.Otlp.writeSpan(&w, span, false) catch unreachable;
            len = w.end;
        }
    };
    recordRequest(.{ .vtable = &.{ .enabled = &Capture.enabled, .end = &Capture.end, .ids = true } });
    const parsed = try parse(Capture.buf[0..Capture.len]);
    defer parsed.deinit();
    const span = parsed.value.object;
    try t.expectEqualStrings("db all", span.get("name").?.string);
    try t.expectEqual(@as(i64, 3), span.get("kind").?.integer);
    try t.expectEqual(@as(usize, 32), span.get("traceId").?.string.len);
    try t.expectEqual(@as(usize, 16), span.get("parentSpanId").?.string.len);
    const attrs = span.get("attributes").?.array.items;
    try t.expectEqualStrings("db.operation.name", attrs[0].object.get("key").?.string);
    try t.expectEqualStrings("3", attrs[2].object.get("value").?.object.get("intValue").?.string);
}

test "otlp > file target writes one OTLP request per line" {
    const path = "/tmp/ziex-telemetry-test/traces.jsonl";
    {
        const otlp = try Telemetry.Otlp.init(t.allocator, t.io, .{ .target = .{ .file = path }, .interval = .fromSeconds(60) });
        defer otlp.deinit();
        recordRequest(otlp.telemetry());
        otlp.flush();
        recordRequest(otlp.telemetry());
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .unlimited);
    defer t.allocator.free(text);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const parsed = try parse(line);
        defer parsed.deinit();
        const spans = parsed.value.object.get("resourceSpans").?.array.items[0].object
            .get("scopeSpans").?.array.items[0].object.get("spans").?.array.items;
        try t.expectEqual(@as(usize, 3), spans.len);
    }
    try t.expectEqual(@as(usize, 2), n);
}

test "fanout > each exporter gets the spans it wants" {
    const Count = struct {
        var db: usize = 0;
        var all: usize = 0;
        fn onlyDb(_: ?*anyopaque, name: []const u8, _: Telemetry.Kind) bool {
            return std.mem.eql(u8, name, "db");
        }
        fn yes(_: ?*anyopaque, _: []const u8, _: Telemetry.Kind) bool {
            return true;
        }
        fn endDb(_: ?*anyopaque, _: *const Telemetry.Span) void {
            db += 1;
        }
        fn endAll(_: ?*anyopaque, _: *const Telemetry.Span) void {
            all += 1;
        }
    };
    var fanout: Telemetry.Fanout = .{ .exporters = &.{
        .{ .vtable = &.{ .enabled = &Count.onlyDb, .end = &Count.endDb } },
        .{ .vtable = &.{ .enabled = &Count.yes, .end = &Count.endAll } },
    } };
    recordRequest(fanout.telemetry());
    try t.expectEqual(@as(usize, 1), Count.db);
    try t.expectEqual(@as(usize, 3), Count.all);
}

test "otlp > posts batches to <endpoint>/v1/traces" {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(t.io, .{ .reuse_address = true });
    defer server.deinit(t.io);

    const Received = struct {
        target: [64]u8 = undefined,
        target_len: usize = 0,
        header: bool = false,
        body: ?[]u8 = null,
    };
    var got: Received = .{};
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *std.Io.net.Server, out: *Received) void {
            serve(s, out) catch {};
        }
        fn serve(s: *std.Io.net.Server, out: *Received) !void {
            const stream = try s.accept(t.io);
            defer stream.close(t.io);
            var rbuf: [4096]u8 = undefined;
            var wbuf: [256]u8 = undefined;
            var r = stream.reader(t.io, &rbuf);
            var w = stream.writer(t.io, &wbuf);
            const request_line = try r.interface.takeDelimiterInclusive('\n');
            var parts = std.mem.tokenizeScalar(u8, request_line, ' ');
            _ = parts.next();
            const target = parts.next() orelse "";
            @memcpy(out.target[0..target.len], target);
            out.target_len = target.len;
            var length: usize = 0;
            while (true) {
                const line = std.mem.trimEnd(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " "), 10);
                if (std.ascii.startsWithIgnoreCase(line, "x-token: abc")) out.header = true;
            }
            out.body = try t.allocator.dupe(u8, try r.interface.take(length));
            try w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
            try w.interface.flush();
        }
    }.run, .{ &server, &got });

    const endpoint = try std.fmt.allocPrint(t.allocator, "http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    defer t.allocator.free(endpoint);
    // A long interval: deinit sends the batch.
    const otlp = try Telemetry.Otlp.init(t.allocator, t.io, .{
        .target = .{ .http = endpoint },
        .service_name = "test-app",
        .headers = "x-token=abc",
        .interval = .fromSeconds(60),
    });
    recordRequest(otlp.telemetry());
    otlp.deinit();
    thread.join();

    const body = got.body orelse return error.NothingPosted;
    defer t.allocator.free(body);
    try t.expectEqualStrings("/v1/traces", got.target[0..got.target_len]);
    try t.expect(got.header);
    const parsed = try parse(body);
    defer parsed.deinit();
    const resource = parsed.value.object.get("resourceSpans").?.array.items[0].object;
    const service = resource.get("resource").?.object.get("attributes").?.array.items[0].object;
    try t.expectEqualStrings("test-app", service.get("value").?.object.get("stringValue").?.string);
    const spans = resource.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items;
    try t.expectEqual(@as(usize, 3), spans.len);
    try t.expectEqualStrings("GET /users", spans[2].object.get("name").?.string);
}

test "devtool trace > OTLP back to a span tree with flamegraph offsets" {
    const Capture = struct {
        var buf: [8192]u8 = undefined;
        var w: std.Io.Writer = undefined;
        var n: usize = 0;
        fn enabled(_: ?*anyopaque, _: []const u8, _: Telemetry.Kind) bool {
            return true;
        }
        fn end(_: ?*anyopaque, span: *const Telemetry.Span) void {
            if (n > 0) w.writeByte(',') catch unreachable;
            Telemetry.Otlp.writeSpan(&w, span, false) catch unreachable;
            n += 1;
        }
    };
    Capture.w = std.Io.Writer.fixed(&Capture.buf);
    try Capture.w.writeAll("[{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[");
    recordRequest(.{ .vtable = &.{ .enabled = &Capture.enabled, .end = &Capture.end, .ids = true } });
    try Capture.w.writeAll("]}]}]}]");

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const traces = try zx.util.devtool.trace.parse(arena.allocator(), Capture.w.buffered(), null);
    try t.expectEqual(@as(usize, 1), traces.len);
    const trace = traces[0];
    try t.expectEqualStrings("GET /users", trace.name());
    try t.expectEqual(@as(usize, 3), trace.spans.len);
    // Children follow the root, one level down, in start order.
    try t.expectEqual(@as(u16, 1), trace.spans[1].depth);
    try t.expectEqualStrings("db all", trace.spans[1].name);
    try t.expectEqualStrings("3", trace.spans[1].attribute("db.response.returned_rows").?);
    try t.expectEqualStrings("Boom", trace.spans[2].err.?);
    const bar = trace.bar(trace.spans[0]);
    try t.expectEqual(@as(f64, 0), bar.left);
    try t.expectApproxEqAbs(@as(f64, 1), bar.width, 0.0001);

    const only = try zx.util.devtool.trace.parse(arena.allocator(), Capture.w.buffered(), "00000000000000000000000000000000");
    try t.expectEqual(@as(usize, 0), only.len);
}
