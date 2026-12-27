/// Exporter that writes spans through `std.log`: `http.server` spans as the dev access log,
/// `db` spans as query logs, (opt-in) `ai` spans as call logs, and (opt-in) every other
/// span as `name: 1.23ms key=value ...`.
const Console = @This();

const std = @import("std");
const Telemetry = @import("../Telemetry.zig");
const AccessLog = @import("../App/Server/AccessLog.zig");
const PageCache = @import("../../server/PageCache.zig");

options: Options = .{},

pub const Options = struct {
    // One access-log line per request.
    http: bool = true,
    // Query logging; null logs no queries.
    db: ?Db = null,
    // One line per `zx.Ai` call, at `.debug`.
    ai: bool = false,
    // Spans other than `http.server` and `db` (`ai` included), at `.debug`.
    other: bool = false,
    // Include values that may carry personal data (db bindings).
    sensitive: bool = false,

    pub const Db = struct {
        // Every statement, at `.debug`.
        queries: bool = true,
        // Statements at least this slow, at `.warn`.
        slow: ?std.Io.Duration = null,
    };
};

pub fn telemetry(self: *Console) Telemetry {
    return .{ .userdata = self, .vtable = &vtable };
}

const vtable: Telemetry.VTable = .{ .enabled = &enabled, .end = &end };

fn fromUserdata(ud: ?*anyopaque) *Console {
    return @ptrCast(@alignCast(ud));
}

fn enabled(ud: ?*anyopaque, name: []const u8, _: Telemetry.Kind) bool {
    const o = fromUserdata(ud).options;
    if (std.mem.eql(u8, name, "http.server")) return o.http and comptime std.log.logEnabled(.info, .default);
    if (std.mem.eql(u8, name, "db")) {
        const d = o.db orelse return false;
        return (d.queries and comptime std.log.logEnabled(.debug, .default)) or
            (d.slow != null and comptime std.log.logEnabled(.warn, .default));
    }
    const wanted = o.other or (o.ai and std.mem.eql(u8, name, "ai"));
    return wanted and comptime std.log.logEnabled(.debug, .default);
}

fn end(ud: ?*anyopaque, span: *const Telemetry.Span) void {
    const o = fromUserdata(ud).options;
    const level = levelOf(o, span) orelse return;
    switch (level) {
        inline else => |l| if (comptime std.log.logEnabled(l, .default)) {
            @field(std.log, @tagName(l))("{f}", .{Line{ .span = span, .options = o }});
        },
    }
}

// Null when the span is filtered out.
pub fn levelOf(o: Options, span: *const Telemetry.Span) ?std.log.Level {
    if (std.mem.eql(u8, span.name, "http.server")) {
        const path = string(span, "url.path") orelse "";
        return if (AccessLog.isNoisyPath(path)) null else .info;
    }
    if (std.mem.eql(u8, span.name, "db")) {
        const d = o.db orelse return null;
        if (d.slow) |limit| if (span.duration.nanoseconds >= limit.nanoseconds) return .warn;
        return if (d.queries) .debug else null;
    }
    return .debug;
}

// One span as its log line.
pub const Line = struct {
    span: *const Telemetry.Span,
    options: Options,

    pub fn format(self: Line, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const span = self.span;
        if (std.mem.eql(u8, span.name, "http.server")) return writeHttp(w, span);
        if (std.mem.eql(u8, span.name, "db")) return writeDb(w, self.options, span);
        if (std.mem.eql(u8, span.name, "ai")) return writeAi(w, span);
        return writeOther(w, self.options, span);
    }
};

fn writeHttp(w: *std.Io.Writer, span: *const Telemetry.Span) !void {
    const status: u16 = @intCast(std.math.clamp(int(span, "http.response.status_code") orelse 0, 0, std.math.maxInt(u16)));
    const line: AccessLog.Line = .{
        .method = string(span, "http.request.method") orelse "",
        .path = string(span, "url.path") orelse "",
        .status = status,
        .duration = span.duration,
        .cache_status = PageCache.effectiveStatus(enumOf(PageCache.Status, span, "zx.cache.status") orelse .disabled, status),
        .proxy = enumOf(AccessLog.Proxy, span, "zx.proxy") orelse .none,
    };
    try line.format(w);
}

// `db: 1.24ms all rows=3 SELECT * FROM users WHERE id = ? [42]`
fn writeDb(w: *std.Io.Writer, o: Options, span: *const Telemetry.Span) !void {
    try w.print("db: {d:.2}ms {s}", .{ ms(span.duration), string(span, "db.operation.name") orelse "" });
    if (o.db) |d| if (d.slow) |limit| if (span.duration.nanoseconds >= limit.nanoseconds) try w.writeAll(" (slow)");
    if (int(span, "db.response.returned_rows")) |n| try w.print(" rows={d}", .{n});
    if (int(span, "zx.db.changes")) |n| try w.print(" changes={d}", .{n});
    if (span.status == .err) try w.print(" error={t}", .{span.status.err});
    if (span.get("zx.db.batch")) |b| {
        try w.print(" n={d}", .{int(span, "db.operation.batch.size") orelse 0});
        if (b == .fmt) try b.fmt.write(w, o.sensitive);
        return;
    }
    if (string(span, "db.query.text")) |sql| {
        try w.writeByte(' ');
        try writeSql(w, sql);
    }
    if (span.get("db.query.parameter")) |p| if (p == .fmt) try p.fmt.write(w, o.sensitive);
}

// `ai: 812.40ms chat openai gpt-4o-mini @api.openai.com stream tokens=12/40 finish=stop`
fn writeAi(w: *std.Io.Writer, span: *const Telemetry.Span) !void {
    try w.print("ai: {d:.2}ms {s}", .{ ms(span.duration), string(span, "gen_ai.operation.name") orelse "" });
    if (string(span, "gen_ai.provider.name")) |v| try w.print(" {s}", .{v});
    if (string(span, "gen_ai.request.model")) |v| try w.print(" {s}", .{v});
    if (string(span, "server.address")) |v| try w.print(" @{s}", .{v});
    if (span.get("zx.ai.stream")) |v| if (v == .boolean and v.boolean) try w.writeAll(" stream");
    const input = int(span, "gen_ai.usage.input_tokens");
    const output = int(span, "gen_ai.usage.output_tokens");
    if (input != null or output != null) try w.print(" tokens={d}/{d}", .{ input orelse 0, output orelse 0 });
    if (string(span, "zx.ai.finish_reason")) |v| try w.print(" finish={s}", .{v});
    if (span.get("zx.ai.cancelled") != null) try w.writeAll(" cancelled");
    if (span.status == .err) try w.print(" error={t}", .{span.status.err});
}

// `name: 1.23ms key=value ...`
fn writeOther(w: *std.Io.Writer, o: Options, span: *const Telemetry.Span) !void {
    try w.print("{s}: {d:.2}ms", .{ span.name, ms(span.duration) });
    if (span.status == .err) try w.print(" error={t}", .{span.status.err});
    for (span.attributes()) |a| {
        try w.print(" {s}=", .{a.key});
        switch (a.value) {
            .string => |v| try w.writeAll(v),
            .int => |v| try w.print("{d}", .{v}),
            .float => |v| try w.print("{d}", .{v}),
            .boolean => |v| try w.print("{}", .{v}),
            .fmt => |f| try f.write(w, o.sensitive),
        }
    }
}

const max_sql_len = 200;

// Whitespace runs collapse to one space; long SQL is cut at `max_sql_len`.
pub fn writeSql(w: *std.Io.Writer, sql: []const u8) !void {
    var written: usize = 0;
    var space = false;
    for (std.mem.trim(u8, sql, &std.ascii.whitespace)) |c| {
        if (std.ascii.isWhitespace(c)) {
            space = true;
            continue;
        }
        if (written >= max_sql_len) return w.writeAll("…");
        if (space) {
            try w.writeByte(' ');
            written += 1;
            space = false;
        }
        try w.writeByte(c);
        written += 1;
    }
}

fn ms(d: std.Io.Duration) f64 {
    return @as(f64, @floatFromInt(d.nanoseconds)) / std.time.ns_per_ms;
}

fn string(span: *const Telemetry.Span, key: []const u8) ?[]const u8 {
    const v = span.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn int(span: *const Telemetry.Span, key: []const u8) ?i64 {
    const v = span.get(key) orelse return null;
    return if (v == .int) v.int else null;
}

fn enumOf(comptime E: type, span: *const Telemetry.Span, key: []const u8) ?E {
    return std.meta.stringToEnum(E, string(span, key) orelse return null);
}
