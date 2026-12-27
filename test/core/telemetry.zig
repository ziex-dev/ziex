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

    const endpoint = try t.allocator.print("http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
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

// What workerd 1.20261223.1 exports, shortened: a request with a subrequest, one that threw,
// and one of the devtool's own.
const workerd_traces =
    \\{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"main"}}]},"scopeSpans":[{"scope":{"name":"workers-runtime"},"spans":[
    \\{"traceId":"f90c3c197b99a426d78e812da382f6c9","spanId":"f6f97c4afb3f20a3","parentSpanId":"ad87b77a31db9e2c","name":"fetch","kind":3,"startTimeUnixNano":"1798369314880068000","endTimeUnixNano":"1798369314880533000","attributes":[{"key":"http.request.method","value":{"stringValue":"GET"}},{"key":"url.path","value":{"stringValue":"/x"}},{"key":"http.response.status_code","value":{"intValue":"200"}}],"flags":1},
    \\{"traceId":"f90c3c197b99a426d78e812da382f6c9","spanId":"ad87b77a31db9e2c","name":"POST","kind":2,"startTimeUnixNano":"1798369314877550000","endTimeUnixNano":"1798369314880937000","attributes":[{"key":"http.request.method","value":{"stringValue":"POST"}},{"key":"url.path","value":{"stringValue":"/users"}},{"key":"url.query","value":{"stringValue":"id=3"}},{"key":"http.response.status_code","value":{"intValue":"201"}}],"flags":1}]}]},
    \\{"resource":{"attributes":[]},"scopeSpans":[{"scope":{"name":"workers-runtime"},"spans":[
    \\{"traceId":"0000000000000000000000000000000b","spanId":"35a473a21d301f40","name":"GET","kind":2,"startTimeUnixNano":"1798369314882300000","endTimeUnixNano":"1798369314883419000","attributes":[{"key":"http.request.method","value":{"stringValue":"GET"}},{"key":"url.path","value":{"stringValue":"/boom"}},{"key":"cloudflare.outcome","value":{"stringValue":"exception"}}],"status":{"code":2},"flags":1},
    \\{"traceId":"0000000000000000000000000000000c","spanId":"0000000000000002","parentSpanId":"0000000000000001","name":"d1_all","kind":3,"startTimeUnixNano":"1","endTimeUnixNano":"2","attributes":[]},
    \\{"traceId":"0000000000000000000000000000000c","spanId":"0000000000000001","name":"GET","kind":2,"startTimeUnixNano":"1","endTimeUnixNano":"2","attributes":[{"key":"http.request.method","value":{"stringValue":"GET"}},{"key":"url.path","value":{"stringValue":"/"}},{"key":"url.query","value":{"stringValue":"__zx_devtool=1"}}]}]}]}]}
;

test "devtool otlp > a host's traces become requests, without the devtool's" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const devtool = zx.util.devtool;

    const batch = try devtool.otlp.read(arena, workerd_traces);
    try t.expectEqual(2, batch.requests.len);
    try t.expectEqualStrings("POST", batch.requests[0].method);
    try t.expectEqualStrings("/users", batch.requests[0].path);
    try t.expectEqual(201, batch.requests[0].status);
    try t.expectEqual(3_387_000, batch.requests[0].duration.nanoseconds);
    try t.expectEqualStrings("/boom", batch.requests[1].path);
    try t.expectEqual(500, batch.requests[1].status);

    // What the devtool then reads, a line per batch.
    try t.expect(std.mem.findScalar(u8, batch.json.?, '\n') == null);
    const text = try arena.print("{s}\n", .{batch.json.?});
    const all = try devtool.trace.select(arena, text, null, 0);
    try t.expectEqual(text.len, all.offset);
    const traces = try devtool.trace.parse(arena, all.body, null);
    try t.expectEqual(2, traces.len);
    try t.expectEqualStrings("GET /boom", traces[0].name());
    try t.expectEqualStrings("POST /users", traces[1].name());
    try t.expectEqual(2, traces[1].spans.len);
    try t.expectEqual(1, traces[1].spans[1].depth);

    try t.expectEqualStrings("[]", (try devtool.trace.select(arena, text, null, all.offset)).body);
    try t.expectEqualStrings("[]", (try devtool.trace.select(arena, text, "0000000000000000000000000000000c", 0)).body);
}

test "devtool otlp > nothing left of the devtool's own, and bad input" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const otlp = zx.util.devtool.otlp;

    const target = try otlp.marked(arena, "/a?b=c");
    try t.expectEqualStrings("/a?b=c&__zx_devtool=1", target);
    try t.expectEqualStrings("/?__zx_devtool=1", try otlp.marked(arena, "/"));
    const own = try arena.print(
        \\{{"resourceSpans":[{{"scopeSpans":[{{"spans":[{{"traceId":"a","spanId":"b","kind":2,"attributes":[{{"key":"url.query","value":{{"stringValue":"{s}"}}}}]}}]}}]}}]}}
    , .{target[3..]});
    const batch = try otlp.read(arena, own);
    try t.expect(batch.json == null);
    try t.expectEqual(0, batch.requests.len);
    try t.expectError(error.InvalidOtlp, otlp.read(arena, "[]"));
}
