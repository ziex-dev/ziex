/// OTLP JSON exporter. Batches spans, from a background task on `io` (inline once a batch fills
/// when the io has no concurrency), and sends each batch as an OTLP `ExportTraceServiceRequest`:
///   .http: POST to `<endpoint>/v1/traces`; Jaeger, Grafana Tempo, Honeycomb, a Collector, ...
///   .file: one JSON line per batch, the OpenTelemetry Collector file exporter's format.
///
///   OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318
///   OTEL_SERVICE_NAME=my-app
///   OTEL_EXPORTER_OTLP_HEADERS=x-honeycomb-team=KEY
const Otlp = @This();

const std = @import("std");
const app_opts = @import("app_opts");
const zx = @import("../../../root.zig");
const Telemetry = @import("../Telemetry.zig");
const HttpClient = @import("../http/Client.zig");
const json = @import("json.zig");

const log = std.log.scoped(.telemetry);

allocator: std.mem.Allocator,
io: std.Io,
options: Options,
// `.http` target.
url: []u8 = &.{},
headers: []HttpClient.Header = &.{},
client: HttpClient,
// `.file` target.
file: ?std.Io.File = null,
lock: std.Io.Mutex = .init,
// Span objects, comma-separated.
pending: std.ArrayList(u8) = .empty,
count: usize = 0,
flusher: ?std.Io.Future(void) = null,

pub const Target = union(enum) {
    // Base URL, e.g. `http://localhost:4318`.
    http: []const u8,
    // Truncated at start; its directory is created.
    file: []const u8,
};

pub const Options = struct {
    target: Target,
    service_name: []const u8 = "ziex",
    // `OTEL_EXPORTER_OTLP_HEADERS` format: `key=value,key2=value2`.
    headers: []const u8 = "",
    interval: std.Io.Duration = .fromSeconds(1),
    max_batch: usize = 512,
    // Include values that may carry personal data (db bindings).
    sensitive: bool = false,
};

pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) !*Otlp {
    const self = try allocator.create(Otlp);
    errdefer allocator.destroy(self);
    self.* = .{ .allocator = allocator, .io = io, .options = options, .client = .{ .io = io, .allocator = allocator } };
    switch (options.target) {
        .http => |endpoint| {
            if (!app_opts.feat_telemetry_http) return error.TransportDisabled;
            self.url = try allocator.print("{s}/v1/traces", .{std.mem.trimEnd(u8, endpoint, "/")});
            errdefer allocator.free(self.url);
            self.headers = try parseHeaders(allocator, options.headers);
        },
        .file => |path| {
            if (!app_opts.feat_telemetry_file) return error.TransportDisabled;
            if (std.Io.Dir.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch {};
            self.file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        },
    }
    // An edge request can't keep a task alive past its response; `deinit` flushes.
    self.flusher = if (comptime zx.platform.isWasmServer())
        null
    else
        io.concurrent(flushLoop, .{self}) catch null;
    return self;
}

// Sends what is pending.
pub fn deinit(self: *Otlp) void {
    if (self.flusher) |*f| f.cancel(self.io);
    self.flush();
    self.client.deinit();
    if (self.file) |f| f.close(self.io);
    self.pending.deinit(self.allocator);
    self.allocator.free(self.headers);
    self.allocator.free(self.url);
    self.allocator.destroy(self);
}

pub fn telemetry(self: *Otlp) Telemetry {
    return .{ .userdata = self, .vtable = &vtable };
}

const vtable: Telemetry.VTable = .{ .enabled = &enabled, .end = &end, .ids = true };

fn fromUserdata(ud: ?*anyopaque) *Otlp {
    return @ptrCast(@alignCast(ud));
}

fn enabled(_: ?*anyopaque, _: []const u8, _: Telemetry.Kind) bool {
    return true;
}

fn end(ud: ?*anyopaque, span: *const Telemetry.Span) void {
    const self = fromUserdata(ud);
    const full = blk: {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var aw: std.Io.Writer.Allocating = .fromArrayList(self.allocator, &self.pending);
        defer self.pending = aw.toArrayList();
        if (self.count > 0) aw.writer.writeByte(',') catch return;
        writeSpan(&aw.writer, span, self.options.sensitive) catch return;
        self.count += 1;
        break :blk self.count >= self.options.max_batch;
    };
    if (full and self.flusher == null) self.flush();
}

fn flushLoop(self: *Otlp) void {
    while (true) {
        self.io.sleep(self.options.interval, .awake) catch return;
        self.flush();
    }
}

pub fn flush(self: *Otlp) void {
    const spans = blk: {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.count == 0) return;
        self.count = 0;
        break :blk self.pending.toOwnedSlice(self.allocator) catch return;
    };
    defer self.allocator.free(spans);

    var aw: std.Io.Writer.Allocating = .init(self.allocator);
    defer aw.deinit();
    writePayload(&aw.writer, self.options.service_name, spans) catch return;

    if (self.file) |f| {
        aw.writer.writeByte('\n') catch return;
        f.writeStreamingAll(self.io, aw.written()) catch |err| log.debug("otlp export to file failed: {t}", .{err});
        return;
    }

    if (!app_opts.feat_telemetry_http) return;
    const res = self.client.fetch(.{
        .url = self.url,
        .method = .POST,
        .headers = self.headers,
        .payload = aw.written(),
    }) catch |err| {
        log.debug("otlp export to {s} failed: {t}", .{ self.url, err });
        return;
    };
    defer res.deinit(self.allocator);
    if (res.status.class() != .success) log.debug("otlp export to {s}: {d} {s}", .{ self.url, @backingInt(res.status), res.body });
}

fn writePayload(w: *std.Io.Writer, service_name: []const u8, spans: []const u8) !void {
    try w.writeAll("{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":");
    try json.string(w, service_name);
    try w.writeAll("}}]},\"scopeSpans\":[{\"scope\":{\"name\":\"zx\"},\"spans\":[");
    try w.writeAll(spans);
    try w.writeAll("]}]}]}");
}

pub fn writeSpan(w: *std.Io.Writer, span: *const Telemetry.Span, sensitive: bool) !void {
    try w.writeAll("{\"traceId\":");
    try json.hex(w, &span.context.trace_id);
    try w.writeAll(",\"spanId\":");
    try json.hex(w, &span.context.span_id);
    if (span.parent) |p| {
        try w.writeAll(",\"parentSpanId\":");
        try json.hex(w, &p.span_id);
    }
    try w.writeAll(",\"name\":");
    try json.name(w, span);
    try w.print(",\"kind\":{d},\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\",\"attributes\":[", .{
        @as(u8, switch (span.kind) {
            .internal => 1,
            .server => 2,
            .client => 3,
        }),
        json.startNanos(span),
        json.endNanos(span),
    });
    var first = true;
    for (span.attributes()) |a| {
        if (a.value == .fmt and !sensitive and std.mem.eql(u8, a.key, "db.query.parameter")) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"key\":");
        try json.string(w, a.key);
        try w.writeAll(",\"value\":{");
        switch (a.value) {
            .string => |s| {
                try w.writeAll("\"stringValue\":");
                try json.string(w, s);
            },
            .int => |n| try w.print("\"intValue\":\"{d}\"", .{n}),
            .float => |f| try w.print("\"doubleValue\":{d}", .{f}),
            .boolean => |b| try w.print("\"boolValue\":{}", .{b}),
            .fmt => |f| {
                try w.writeAll("\"stringValue\":");
                try json.fmtString(w, f, sensitive);
            },
        }
        try w.writeAll("}}");
    }
    try w.writeByte(']');
    switch (span.status) {
        .unset => {},
        .ok => try w.writeAll(",\"status\":{\"code\":1}"),
        .err => |e| try w.print(",\"status\":{{\"code\":2,\"message\":\"{t}\"}}", .{e}),
    }
    try w.writeByte('}');
}

fn parseHeaders(allocator: std.mem.Allocator, text: []const u8) ![]HttpClient.Header {
    var list: std.ArrayList(HttpClient.Header) = .empty;
    errdefer list.deinit(allocator);
    try list.append(allocator, .{ .name = "content-type", .value = "application/json" });
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const name = std.mem.trim(u8, pair[0..eq], " ");
        const value = std.mem.trim(u8, pair[eq + 1 ..], " ");
        if (name.len > 0) try list.append(allocator, .{ .name = name, .value = value });
    }
    return list.toOwnedSlice(allocator);
}
