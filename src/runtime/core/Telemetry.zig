/// Spans for zx's own work (requests, db queries, ...) and yours, handed to an exporter when
/// they end. Modeled on OpenTelemetry: attribute keys follow its semantic conventions, so an
/// OTLP exporter is only serialization. Nothing is ambient: a `Trace` value says where new
/// spans go (exporter, io, parent), and is passed explicitly. Handlers get the request's as
/// `ctx.trace`:
///
///   var span = ctx.trace.start("checkout", .internal);
///   defer span.end();
///   span.set("cart.items", items.len);
///
///   const users = try zx.db.traced(span.trace()).rows(...); // children of `checkout`
const Telemetry = @This();

const std = @import("std");

userdata: ?*anyopaque = null,
vtable: *const VTable,

pub const Console = @import("Telemetry/Console.zig");
pub const Otlp = @import("Telemetry/Otlp.zig");
pub const Fanout = @import("Telemetry/Fanout.zig");

pub const VTable = struct {
    // Whether this exporter wants spans of `name`; false skips recording (and the clock).
    enabled: *const fn (userdata: ?*anyopaque, name: []const u8, kind: Kind) bool,
    // Called once per span from `Span.end`. Attribute values are only valid during the call.
    end: *const fn (userdata: ?*anyopaque, span: *const Span) void,
    // Draw trace/span ids and read wall-clock start times; off for local-only exporters.
    ids: bool = false,
};

pub const Kind = enum { internal, server, client };

// Ids that place a span in a trace; zero unless the exporter sets `VTable.ids`.
pub const SpanContext = struct {
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),

    // `<trace_id>-<span_id>` in hex.
    pub fn format(self: SpanContext, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{x}-{x}", .{ &self.trace_id, &self.span_id });
    }
};

pub const Status = union(enum) {
    unset,
    ok,
    err: anyerror,
};

// Written only when an exporter formats it. `sensitive` asks for values that may carry
// personal data (e.g. db bindings); exporters pass false unless configured otherwise.
pub const Fmt = struct {
    ctx: *const anyopaque,
    func: *const fn (ctx: *const anyopaque, w: *std.Io.Writer, sensitive: bool) std.Io.Writer.Error!void,

    pub fn write(self: Fmt, w: *std.Io.Writer, sensitive: bool) std.Io.Writer.Error!void {
        return self.func(self.ctx, w, sensitive);
    }
};

pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    float: f64,
    boolean: bool,
    fmt: Fmt,

    // Null for a null optional.
    pub fn from(value: anytype) ?Value {
        const T = @TypeOf(value);
        if (T == Value) return value;
        if (T == Fmt) return .{ .fmt = value };
        return switch (@typeInfo(T)) {
            .optional => if (value) |v| from(v) else null,
            .bool => .{ .boolean = value },
            .int, .comptime_int => .{ .int = std.math.lossyCast(i64, value) },
            .float, .comptime_float => .{ .float = value },
            .@"enum", .enum_literal => .{ .string = @tagName(value) },
            .pointer => .{ .string = value },
            else => @compileError("Telemetry: unsupported attribute type " ++ @typeName(T)),
        };
    }
};

pub const Attribute = struct {
    key: []const u8,
    value: Value,
};

pub const max_attributes = 16;

pub const Span = struct {
    // Exporter and io this span was started with; children started from `trace()` use them.
    telemetry: Telemetry,
    io: std.Io,
    name: []const u8,
    kind: Kind,
    // False when the exporter didn't want this span; every method but `trace` is then a no-op.
    active: bool = false,
    context: SpanContext = .{},
    parent: ?SpanContext = null,
    start: std.Io.Timestamp = .zero,
    // Wall-clock start, when the exporter wants ids.
    start_wall: std.Io.Timestamp = .zero,
    duration: std.Io.Duration = .zero,
    status: Status = .unset,
    attribute_buf: [max_attributes]Attribute = undefined,
    attribute_len: usize = 0,

    pub fn recording(self: *const Span) bool {
        return self.active;
    }

    // Past `max_attributes`, further attributes are dropped.
    pub fn set(self: *Span, key: []const u8, value: anytype) void {
        if (!self.active) return;
        const v = Value.from(value) orelse return;
        for (self.attribute_buf[0..self.attribute_len]) |*a| {
            if (std.mem.eql(u8, a.key, key)) {
                a.value = v;
                return;
            }
        }
        if (self.attribute_len == max_attributes) return;
        self.attribute_buf[self.attribute_len] = .{ .key = key, .value = v };
        self.attribute_len += 1;
    }

    pub fn fail(self: *Span, err: anyerror) void {
        self.status = .{ .err = err };
    }

    pub fn attributes(self: *const Span) []const Attribute {
        return self.attribute_buf[0..self.attribute_len];
    }

    pub fn get(self: *const Span, key: []const u8) ?Value {
        for (self.attributes()) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
        return null;
    }

    // Where this span's children go. For an inactive span, its own parent: skipped spans
    // don't break the chain.
    pub fn trace(self: *const Span) Trace {
        return .{ .telemetry = self.telemetry, .io = self.io, .parent = if (self.active) self.context else self.parent };
    }

    pub fn end(self: *Span) void {
        if (!self.active) return;
        self.duration = self.start.durationTo(std.Io.Timestamp.now(self.io, .awake));
        self.telemetry.vtable.end(self.telemetry.userdata, self);
        self.active = false;
    }
};

// Where new spans go: an exporter, the io to time them with, and their parent (null: a new
// trace). A small value; copy it into whatever runs the work (`ctx.trace`, `Db.traced`).
pub const Trace = struct {
    telemetry: Telemetry,
    io: std.Io,
    parent: ?SpanContext = null,

    // Records nothing; `io` is never used.
    pub const none: Trace = .{ .telemetry = .none, .io = undefined };

    // `Trace{ <trace_id>-<span_id> }` under a parent, else `Trace{ root }`.
    pub fn format(self: Trace, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.parent) |p| return w.print("Trace{{ {f} }}", .{p});
        try w.writeAll("Trace{ root }");
    }

    pub fn start(self: Trace, name: []const u8, kind: Kind) Span {
        const t = self.telemetry;
        var span: Span = .{ .telemetry = t, .io = self.io, .name = name, .kind = kind, .parent = self.parent };
        if (!t.vtable.enabled(t.userdata, name, kind)) return span;
        span.active = true;
        span.start = std.Io.Timestamp.now(self.io, .awake);
        if (t.vtable.ids) {
            if (self.parent) |p| span.context.trace_id = p.trace_id else self.io.random(&span.context.trace_id);
            self.io.random(&span.context.span_id);
            span.start_wall = std.Io.Timestamp.now(self.io, .real);
        }
        return span;
    }
};

// The root of new traces on this exporter.
pub fn trace(self: Telemetry, io: std.Io) Trace {
    return .{ .telemetry = self, .io = io };
}

pub const none: Telemetry = .{ .vtable = &none_vtable };

const none_vtable: VTable = .{
    .enabled = &noneEnabled,
    .end = &noneEnd,
};

fn noneEnabled(_: ?*anyopaque, _: []const u8, _: Kind) bool {
    return false;
}

fn noneEnd(_: ?*anyopaque, _: *const Span) void {}
