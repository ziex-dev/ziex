// JSON pieces for the OTLP exporter.
const std = @import("std");
const Telemetry = @import("../Telemetry.zig");

const Writer = std.Io.Writer;

pub fn string(w: *Writer, s: []const u8) Writer.Error!void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

// `GET /users`, `db all`, `ai chat gpt-4o`, else the span's name: what trace UIs list spans by.
pub fn name(w: *Writer, span: *const Telemetry.Span) Writer.Error!void {
    const S = std.json.Stringify;
    try w.writeByte('"');
    if (std.mem.eql(u8, span.name, "http.server")) {
        try S.encodeJsonStringChars(str(span, "http.request.method") orelse "", .{}, w);
        try w.writeByte(' ');
        try S.encodeJsonStringChars(str(span, "url.path") orelse "", .{}, w);
    } else if (std.mem.eql(u8, span.name, "db")) {
        try w.writeAll("db ");
        try S.encodeJsonStringChars(str(span, "db.operation.name") orelse "", .{}, w);
    } else if (std.mem.eql(u8, span.name, "ai")) {
        try w.writeAll("ai ");
        try S.encodeJsonStringChars(str(span, "gen_ai.operation.name") orelse "", .{}, w);
        if (str(span, "gen_ai.request.model")) |model| {
            try w.writeByte(' ');
            try S.encodeJsonStringChars(model, .{}, w);
        }
    } else {
        try S.encodeJsonStringChars(span.name, .{}, w);
    }
    try w.writeByte('"');
}

pub fn str(span: *const Telemetry.Span, key: []const u8) ?[]const u8 {
    const v = span.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn hex(w: *Writer, bytes: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (bytes) |b| try w.print("{x:0>2}", .{b});
    try w.writeByte('"');
}

// A `Fmt` value rendered and quoted. Values that don't fit `buf` are cut.
pub fn fmtString(w: *Writer, f: Telemetry.Fmt, sensitive: bool) Writer.Error!void {
    var buf: [1024]u8 = undefined;
    var fw = Writer.fixed(&buf);
    f.write(&fw, sensitive) catch {};
    try string(w, std.mem.trim(u8, fw.buffered(), " "));
}

pub fn startNanos(span: *const Telemetry.Span) i96 {
    return span.start_wall.nanoseconds;
}

pub fn endNanos(span: *const Telemetry.Span) i96 {
    return span.start_wall.nanoseconds + span.duration.nanoseconds;
}
