// Query logging for `zx.Db`. Events go through `std.log` (default scope) unless `logFn` is set,
// and are gated at comptime on `std.log.logEnabled`, so builds whose log level drops them
// compile out the timing too.
const Log = @This();

const std = @import("std");
const Db = @import("../Db.zig");

io: std.Io,
options: Options,

pub const Options = struct {
    // Every statement, at `.debug`.
    queries: bool = true,
    // Statements at least this slow, at `.warn`.
    slow: ?std.Io.Duration = null,
    // Include bound values; they may carry personal data.
    bindings: bool = false,
    logFn: LogFn = defaultLogFn,
};

pub const LogFn = *const fn (event: *const Event) void;

// `.prepare` is only logged when it fails.
pub const Op = enum { prepare, run, get, all, values, iterate, batch, transaction };

pub const Event = struct {
    level: std.log.Level,
    op: Op,
    // Empty for `.transaction`; for `.batch`, see `batch`.
    sql: []const u8,
    // Null unless `Options.bindings` is set.
    bindings: ?Db.Bindings = null,
    duration: std.Io.Duration,
    rows: ?usize = null,
    changes: ?usize = null,
    err: ?anyerror = null,
    // Statements of a batch, in order.
    batch: ?[]const Db.Batch.Item = null,
    slow: bool = false,

    pub fn ms(self: *const Event) f64 {
        return @as(f64, @floatFromInt(self.duration.nanoseconds)) / std.time.ns_per_ms;
    }

    // `db: 1.24ms all rows=3 SELECT * FROM users WHERE id = ? [42]`
    pub fn format(self: *const Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("db: {d:.2}ms {t}", .{ self.ms(), self.op });
        if (self.slow) try w.writeAll(" (slow)");
        if (self.rows) |n| try w.print(" rows={d}", .{n});
        if (self.changes) |n| try w.print(" changes={d}", .{n});
        if (self.err) |e| try w.print(" error={t}", .{e});
        if (self.batch) |items| {
            try w.print(" n={d}", .{items.len});
            for (items, 0..) |item, i| {
                try w.print("\n  [{d}] ", .{i});
                try writeSql(w, item.sql);
                if (self.bindings != null) try writeBindings(w, item.bindings);
            }
            return;
        }
        if (self.sql.len > 0) {
            try w.writeByte(' ');
            try writeSql(w, self.sql);
        }
        if (self.bindings) |b| try writeBindings(w, b);
    }
};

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

pub fn writeBindings(w: *std.Io.Writer, bindings: Db.Bindings) !void {
    switch (bindings) {
        .none => {},
        .positional => |values| {
            try w.writeAll(" [");
            for (values, 0..) |v, i| {
                if (i > 0) try w.writeAll(", ");
                try writeValue(w, v);
            }
            try w.writeByte(']');
        },
        .named => |entries| {
            try w.writeAll(" {");
            for (entries, 0..) |e, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("{s}=", .{e.name});
                try writeValue(w, e.value);
            }
            try w.writeByte('}');
        },
    }
}

fn writeValue(w: *std.Io.Writer, value: Db.Value) !void {
    switch (value) {
        .null => try w.writeAll("null"),
        .integer => |v| try w.print("{d}", .{v}),
        .float => |v| try w.print("{d}", .{v}),
        .boolean => |v| try w.print("{}", .{v}),
        .text => |v| try w.print("\"{s}\"", .{v[0..@min(v.len, 64)]}),
        .blob => |v| try w.print("<{d} bytes>", .{v.len}),
    }
}

pub fn defaultLogFn(event: *const Event) void {
    switch (event.level) {
        inline else => |level| if (comptime std.log.logEnabled(level, .default)) {
            @field(std.log, @tagName(level))("{f}", .{event});
        },
    }
}

// Whether any query event can be emitted in this build.
pub const compiled = std.log.logEnabled(.debug, .default) or std.log.logEnabled(.warn, .default);

pub const Span = struct {
    log: *const Log,
    start: std.Io.Timestamp,

    pub fn finish(self: Span, event: Event) void {
        var ev = event;
        ev.duration = self.start.durationTo(std.Io.Timestamp.now(self.log.io, .awake));
        const opts = self.log.options;
        if (opts.slow) |limit| if (ev.duration.nanoseconds >= limit.nanoseconds) {
            ev.slow = true;
        };
        ev.level = if (ev.slow) .warn else .debug;
        if (ev.level == .debug and (!opts.queries or comptime !std.log.logEnabled(.debug, .default))) return;
        if (ev.level == .warn and comptime !std.log.logEnabled(.warn, .default)) return;
        if (!opts.bindings) ev.bindings = null;
        opts.logFn(&ev);
    }
};

// Null when nothing would be logged, so callers skip the clock read.
pub fn begin(self: ?*const Log) ?Span {
    if (comptime !compiled) return null;
    const log = self orelse return null;
    if (!log.options.queries and log.options.slow == null) return null;
    return .{ .log = log, .start = std.Io.Timestamp.now(log.io, .awake) };
}
