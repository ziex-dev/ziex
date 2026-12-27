// Traces a `zx dev --runner` host (workerd) exports, made to read like the app's own.
const std = @import("std");
const trace = @import("trace.zig");

const Value = std.json.Value;

// Query parameter on the devtool's own requests, whose traces are dropped.
pub const marker = "__zx_devtool";

pub const Request = struct {
    method: []const u8,
    path: []const u8,
    status: u16,
    duration: std.Io.Duration,
};

pub const Batch = struct {
    // The `ExportTraceServiceRequest` as one line of JSON; null when nothing is left of it.
    json: ?[]const u8,
    // Its finished requests, oldest first.
    requests: []const Request,
};

pub fn marked(arena: std.mem.Allocator, target: []const u8) ![]u8 {
    const separator: u8 = if (std.mem.findScalar(u8, target, '?') == null) '?' else '&';
    return arena.print("{s}{c}{s}=1", .{ target, separator, marker });
}

pub fn read(arena: std.mem.Allocator, body: []const u8) !Batch {
    const root = try std.json.parseFromSliceLeaky(Value, arena, body, .{});
    if (root != .object) return error.InvalidOtlp;

    var dropped: std.StringHashMapUnmanaged(void) = .empty;
    var it: Spans = .{ .root = root };
    while (it.next()) |spans| for (spans.items) |span| {
        const query = try attribute(arena, span, "url.query") orelse continue;
        if (std.mem.find(u8, query, marker) == null) continue;
        try dropped.put(arena, trace.str(trace.field(span, "traceId")) orelse continue, {});
    };

    var requests: std.ArrayList(Request) = .empty;
    var kept: usize = 0;
    it = .{ .root = root };
    while (it.next()) |spans| {
        var len: usize = 0;
        for (spans.items) |*span| {
            if (dropped.contains(trace.str(trace.field(span.*, "traceId")) orelse "")) continue;
            if (try request(arena, span)) |r| try requests.append(arena, r);
            spans.items[len] = span.*;
            len += 1;
        }
        spans.items.len = len;
        kept += len;
    }
    return .{
        .json = if (kept > 0) try std.json.Stringify.valueAlloc(arena, root, .{}) else null,
        .requests = requests.items,
    };
}

// Null unless `span` is an incoming HTTP request; names it like the app does, `GET /users`.
fn request(arena: std.mem.Allocator, span: *Value) !?Request {
    if (span.* != .object) return null;
    const kind = trace.field(span.*, "kind") orelse return null;
    if (kind != .integer or kind.integer != 2) return null;
    // Workers called by another one, and the hosts of its bindings.
    if (trace.str(trace.field(span.*, "parentSpanId"))) |parent| if (parent.len > 0) return null;
    const method = try attribute(arena, span.*, "http.request.method") orelse return null;
    const path = try attribute(arena, span.*, "url.path") orelse return null;
    try span.object.put(arena, "name", .{ .string = try arena.print("{s} {s}", .{ method, path }) });

    const start = trace.nanos(trace.field(span.*, "startTimeUnixNano"));
    const end = trace.nanos(trace.field(span.*, "endTimeUnixNano"));
    const status = if (try attribute(arena, span.*, "http.response.status_code")) |s| std.fmt.parseInt(u16, s, 10) catch 0 else null;
    return .{
        .method = method,
        .path = path,
        // Without one it threw, or the client left.
        .status = status orelse if (trace.failure(trace.field(span.*, "status")) != null) 500 else 499,
        .duration = .fromNanoseconds(@intCast(std.math.clamp(end - start, 0, std.math.maxInt(i64)))),
    };
}

fn attribute(arena: std.mem.Allocator, span: Value, key: []const u8) !?[]const u8 {
    for (trace.array(trace.field(span, "attributes"))) |a| {
        if (std.mem.eql(u8, trace.str(trace.field(a, "key")) orelse "", key)) return try trace.anyValue(arena, trace.field(a, "value"));
    }
    return null;
}

const Spans = struct {
    root: Value,
    resource: usize = 0,
    scope: usize = 0,

    fn next(self: *Spans) ?*std.json.Array {
        const resources = trace.array(trace.field(self.root, "resourceSpans"));
        while (self.resource < resources.len) {
            const scopes = trace.array(trace.field(resources[self.resource], "scopeSpans"));
            while (self.scope < scopes.len) {
                const scope = scopes[self.scope];
                self.scope += 1;
                if (scope != .object) continue;
                const spans = scope.object.getPtr("spans") orelse continue;
                if (spans.* == .array) return &spans.array;
            }
            self.scope = 0;
            self.resource += 1;
        }
        return null;
    }
};
