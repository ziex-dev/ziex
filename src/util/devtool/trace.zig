// Traces read back from OTLP JSON (`ExportTraceServiceRequest`s, e.g. the dev telemetry file or
// the devtool `telemetry` endpoint), laid out for a flamegraph: spans in tree order with their
// depth and offset. Shared by the dev overlay and ide/devtool.
const std = @import("std");

pub const Attribute = struct {
    key: []const u8,
    // Rendered as text.
    value: []const u8,
};

pub const Span = struct {
    id: []const u8,
    parent: ?[]const u8,
    name: []const u8,
    kind: Kind,
    // Unix nanoseconds.
    start: i128,
    duration: i128,
    depth: u16 = 0,
    attributes: []const Attribute,
    // Status message of a failed span.
    err: ?[]const u8 = null,

    pub fn attribute(self: Span, key: []const u8) ?[]const u8 {
        for (self.attributes) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
        return null;
    }
};

pub const Kind = enum { unspecified, internal, server, client, producer, consumer };

pub const Trace = struct {
    id: []const u8,
    // Tree order: each span follows its parent; siblings by start.
    spans: []const Span,
    start: i128,
    duration: i128,

    // The root's name, e.g. `GET /users`.
    pub fn name(self: Trace) []const u8 {
        return if (self.spans.len > 0) self.spans[0].name else "";
    }

    // Where `span`'s bar sits, as fractions of the trace (0..1).
    pub fn bar(self: Trace, span: Span) struct { left: f64, width: f64 } {
        const total: f64 = @floatFromInt(@max(self.duration, 1));
        return .{
            .left = @as(f64, @floatFromInt(span.start - self.start)) / total,
            .width = @as(f64, @floatFromInt(span.duration)) / total,
        };
    }
};

pub const Lines = struct {
    // `[<ExportTraceServiceRequest>, ...]`.
    body: []const u8,
    // Byte offset to pass as `after` next time.
    offset: u64,
};

// The lines of `text`, one OTLP request each, past byte `after`; only those with trace `id` when given.
pub fn select(arena: std.mem.Allocator, text: []const u8, id: ?[]const u8, after: u64) !Lines {
    const complete = if (std.mem.findScalarLast(u8, text, '\n')) |i| text[0 .. i + 1] else "";
    const start: usize = if (after <= complete.len) @intCast(after) else 0;
    const needle = if (id) |hex| try arena.print("\"traceId\":\"{s}\"", .{hex}) else null;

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

// Every trace in `json`, an array of OTLP requests (or a single one), newest first; only trace
// `id` (hex) when given. Strings point into `json` or `arena`.
pub fn parse(arena: std.mem.Allocator, json: []const u8, id: ?[]const u8) ![]Trace {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    var spans: std.ArrayList(Span) = .empty;
    var trace_ids: std.ArrayList([]const u8) = .empty;
    switch (root) {
        .array => |requests| for (requests.items) |r| try collect(arena, r, id, &spans, &trace_ids),
        .object => try collect(arena, root, id, &spans, &trace_ids),
        else => return error.InvalidOtlp,
    }

    var traces: std.ArrayList(Trace) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (trace_ids.items) |tid| {
        if ((try seen.getOrPut(arena, tid)).found_existing) continue;
        var members: std.ArrayList(Span) = .empty;
        for (spans.items, trace_ids.items) |s, t| if (std.mem.eql(u8, t, tid)) try members.append(arena, s);
        try traces.append(arena, try build(arena, tid, members.items));
    }
    std.mem.sort(Trace, traces.items, {}, struct {
        fn newer(_: void, a: Trace, b: Trace) bool {
            return a.start > b.start;
        }
    }.newer);
    return traces.items;
}

fn collect(arena: std.mem.Allocator, request: std.json.Value, id: ?[]const u8, spans: *std.ArrayList(Span), trace_ids: *std.ArrayList([]const u8)) !void {
    for (array(field(request, "resourceSpans"))) |rs| {
        for (array(field(rs, "scopeSpans"))) |ss| {
            for (array(field(ss, "spans"))) |s| {
                const tid = str(field(s, "traceId")) orelse continue;
                if (id) |want| if (!std.ascii.eqlIgnoreCase(want, tid)) continue;
                const start = nanos(field(s, "startTimeUnixNano"));
                const end = nanos(field(s, "endTimeUnixNano"));
                const parent = str(field(s, "parentSpanId"));
                try spans.append(arena, .{
                    .id = str(field(s, "spanId")) orelse "",
                    .parent = if (parent != null and parent.?.len > 0) parent else null,
                    .name = str(field(s, "name")) orelse "",
                    .kind = kindOf(field(s, "kind")),
                    .start = start,
                    .duration = @max(end - start, 0),
                    .attributes = try attributes(arena, field(s, "attributes")),
                    .err = failure(field(s, "status")),
                });
                try trace_ids.append(arena, tid);
            }
        }
    }
}

// Orders `members` as a tree; spans whose parent isn't in the trace are roots.
fn build(arena: std.mem.Allocator, id: []const u8, members: []Span) !Trace {
    std.mem.sort(Span, members, {}, struct {
        fn earlier(_: void, a: Span, b: Span) bool {
            return a.start < b.start;
        }
    }.earlier);
    var ordered: std.ArrayList(Span) = .empty;
    try ordered.ensureTotalCapacity(arena, members.len);
    const placed = try arena.alloc(bool, members.len);
    @memset(placed, false);
    for (members, 0..) |s, i| {
        if (s.parent != null and findSpan(members, s.parent.?) != null) continue;
        place(members, placed, &ordered, i, 0);
    }
    // Cycles or duplicates: append what's left.
    for (members, 0..) |s, i| if (!placed[i]) ordered.appendAssumeCapacity(s);

    var start: i128 = std.math.maxInt(i128);
    var end: i128 = 0;
    for (ordered.items) |s| {
        start = @min(start, s.start);
        end = @max(end, s.start + s.duration);
    }
    if (ordered.items.len == 0) start = 0;
    return .{ .id = id, .spans = ordered.items, .start = start, .duration = @max(end - start, 0) };
}

fn place(members: []Span, placed: []bool, ordered: *std.ArrayList(Span), i: usize, depth: u16) void {
    if (placed[i]) return;
    placed[i] = true;
    var s = members[i];
    s.depth = depth;
    ordered.appendAssumeCapacity(s);
    for (members, 0..) |c, j| {
        if (c.parent) |p| if (std.mem.eql(u8, p, s.id)) place(members, placed, ordered, j, depth +| 1);
    }
}

fn findSpan(members: []const Span, id: []const u8) ?usize {
    for (members, 0..) |s, i| if (std.mem.eql(u8, s.id, id)) return i;
    return null;
}

fn attributes(arena: std.mem.Allocator, v: ?std.json.Value) ![]const Attribute {
    var out: std.ArrayList(Attribute) = .empty;
    for (array(v)) |a| {
        const key = str(field(a, "key")) orelse continue;
        try out.append(arena, .{ .key = key, .value = try anyValue(arena, field(a, "value")) });
    }
    return out.items;
}

// An OTLP `AnyValue` as text.
pub fn anyValue(arena: std.mem.Allocator, v: ?std.json.Value) ![]const u8 {
    const o = v orelse return "";
    if (str(field(o, "stringValue"))) |s| return s;
    if (field(o, "intValue")) |n| return switch (n) {
        .string => |s| s,
        .integer => |i| try arena.print("{d}", .{i}),
        else => "",
    };
    if (field(o, "doubleValue")) |n| return switch (n) {
        .float => |f| try arena.print("{d}", .{f}),
        .integer => |i| try arena.print("{d}", .{i}),
        else => "",
    };
    if (field(o, "boolValue")) |b| return if (b == .bool and b.bool) "true" else "false";
    return "";
}

pub fn failure(v: ?std.json.Value) ?[]const u8 {
    const o = v orelse return null;
    const code = field(o, "code") orelse return null;
    const failed = switch (code) {
        .integer => |c| c == 2,
        .string => |c| std.mem.eql(u8, c, "STATUS_CODE_ERROR") or std.mem.eql(u8, c, "2"),
        else => false,
    };
    if (!failed) return null;
    return str(field(o, "message")) orelse "error";
}

fn kindOf(v: ?std.json.Value) Kind {
    return switch (v orelse return .unspecified) {
        .integer => |n| std.enums.fromInt(Kind, n) orelse .unspecified,
        else => .unspecified,
    };
}

pub fn nanos(v: ?std.json.Value) i128 {
    return switch (v orelse return 0) {
        .integer => |i| i,
        .string => |s| std.fmt.parseInt(i128, s, 10) catch 0,
        .number_string => |s| std.fmt.parseInt(i128, s, 10) catch 0,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

pub fn field(v: ?std.json.Value, key: []const u8) ?std.json.Value {
    if (v) |x| if (x == .object) return x.object.get(key);
    return null;
}

pub fn array(v: ?std.json.Value) []const std.json.Value {
    if (v) |x| if (x == .array) return x.array.items;
    return &.{};
}

pub fn str(v: ?std.json.Value) ?[]const u8 {
    if (v) |x| if (x == .string) return x.string;
    return null;
}
