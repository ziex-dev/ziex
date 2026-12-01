const std = @import("std");

const zx = @import("../../../../root.zig");
const AppConfig = @import("../Config.zig");
const server_meta = @import("../../../server/Server.zig");
const Telemetry = @import("../../Telemetry.zig");

pub var telemetry_file: ?[]const u8 = null;

pub const header_mode = "x-zx-devtool";
pub const header_include_native = "x-zx-devtool-include-native";
pub const header_include_props = "x-zx-devtool-include-props";
pub const header_include_attributes = "x-zx-devtool-include-attributes";
pub const header_trace = "x-zx-devtool-trace";
pub const header_since = "x-zx-devtool-since";
pub const header_offset = "x-zx-telemetry-offset";

pub const cors = .{
    .{ "Access-Control-Allow-Origin", "*" },
    .{ "Access-Control-Allow-Methods", "GET, POST, OPTIONS" },
    .{ "Access-Control-Allow-Headers", "Content-Type, x-zx-devtool, x-zx-devtool-include-native, x-zx-devtool-include-props, x-zx-devtool-include-attributes, x-zx-devtool-trace, x-zx-devtool-since" },
    .{ "Access-Control-Expose-Headers", "x-zx-telemetry-offset" },
    .{ "Access-Control-Allow-Private-Network", "true" },
};

/// Result of the early probe
pub const Early = enum {
    /// No `x-zx-devtool` header.
    none,
    /// CORS applied; respond empty 200 (OPTIONS).
    empty,
    /// CORS applied; write routes JSON.
    meta,
    /// CORS applied; write info JSON.
    info,
    // CORS applied; write OTLP batches for a trace.
    telemetry,
    /// CORS applied; continue page render (e.g. components).
    continue_render,
};

pub fn early(mode: ?[]const u8, is_options: bool) Early {
    if (mode == null) return .none;
    if (is_options) return .empty;
    if (std.mem.eql(u8, mode.?, "meta")) return .meta;
    if (std.mem.eql(u8, mode.?, "info")) return .info;
    if (std.mem.eql(u8, mode.?, "telemetry")) return .telemetry;
    return .continue_render;
}

pub fn isComponentsMode(mode: ?[]const u8) bool {
    return mode != null and std.mem.eql(u8, mode.?, "components");
}

pub fn applyCors(http: zx.http.Transport) void {
    inline for (cors) |pair| {
        http.resHeaderSet(pair[0], pair[1]);
    }
}

pub fn componentOptions(http: zx.http.Transport, io: std.Io) zx.util.devtool.SerializeOptions {
    const include_native = !std.mem.eql(u8, http.reqHeaderGet(header_include_native) orelse "1", "0");
    const include_props = !std.mem.eql(u8, http.reqHeaderGet(header_include_props) orelse "1", "0");
    const include_attributes = !std.mem.eql(u8, http.reqHeaderGet(header_include_attributes) orelse "1", "0");
    return .{
        .only_components = !include_native,
        .include_props = include_props,
        .include_attributes = include_attributes,
        .io = io,
    };
}

// `Server-Timing: traceparent;desc="00-<trace>-<span>-01"`: the request's W3C trace context,
pub fn serverTiming(arena: std.mem.Allocator, span: *const Telemetry.Span) ?[]const u8 {
    if (telemetry_file == null or !span.recording()) return null;
    const trace = std.fmt.bytesToHex(span.context.trace_id, .lower);
    const id = std.fmt.bytesToHex(span.context.span_id, .lower);
    return arena.print("traceparent;desc=\"00-{s}-{s}-01\"", .{ &trace, &id }) catch null;
}

pub const TelemetryResult = struct {
    // `[<ExportTraceServiceRequest>, ...]`.
    body: []const u8,
    // Byte offset to pass as `since` next time
    offset: u64,
};

pub fn telemetry(arena: std.mem.Allocator, io: std.Io, id_hex: ?[]const u8, after: u64) !TelemetryResult {
    const path = telemetry_file orelse return .{ .body = "[]", .offset = 0 };
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024 * 1024)) catch return .{ .body = "[]", .offset = 0 };
    const complete = if (std.mem.findScalarLast(u8, text, '\n')) |i| text[0 .. i + 1] else "";
    const start: usize = if (after <= complete.len) @intCast(after) else 0;
    const needle = if (id_hex) |id| try arena.print("\"traceId\":\"{s}\"", .{id}) else null;

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeByte('[');
    var first = true;
    var lines = std.mem.tokenizeScalar(u8, complete[start..], '\n');
    while (lines.next()) |line| {
        if (needle) |n| if (std.mem.find(u8, line, n) == null) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll(line);
    }
    try w.writeByte(']');
    return .{ .body = aw.written(), .offset = complete.len };
}

// `x-zx-devtool-since` as a byte offset.
pub fn since(value: ?[]const u8) u64 {
    return std.fmt.parseInt(u64, value orelse return 0, 10) catch 0;
}

pub fn writeMeta(
    allocator: std.mem.Allocator,
    app: *server_meta.ServerApp,
    config: AppConfig.ServerConfig,
    writer: *std.Io.Writer,
) !void {
    const meta_data = try server_meta.SerilizableAppMeta.init(allocator, app, config);
    try meta_data.serializeRoutes(writer);
}

pub fn writeInfo(
    allocator: std.mem.Allocator,
    app: *server_meta.ServerApp,
    config: AppConfig.ServerConfig,
    writer: *std.Io.Writer,
) !void {
    const meta_data = try server_meta.SerilizableAppMeta.init(allocator, app, config);
    try meta_data.serializeInfo(writer);
}

pub fn writeComponents(
    component: zx.Component,
    options: zx.util.devtool.SerializeOptions,
    writer: *std.Io.Writer,
) !void {
    try zx.util.devtool.formatWithOptions(component, writer, options);
}
