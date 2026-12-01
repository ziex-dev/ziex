// `zx.Db` operations as telemetry spans named `db`, with OpenTelemetry db attributes:
//   db.operation.name    run, get, all, values, iterate, batch, transaction, prepare
//   db.query.text        the SQL
//   db.query.parameter   bound values (sensitive)
//   db.response.returned_rows, zx.db.changes, db.operation.batch.size, zx.db.batch
const std = @import("std");
const Db = @import("../Db.zig");
const Telemetry = @import("../Telemetry.zig");

pub const span_name = "db";

// `.prepare` is only recorded when it fails.
pub const Op = enum { prepare, run, get, all, values, iterate, batch, transaction };

pub fn start(trace: ?Telemetry.Trace, op: Op, sql: []const u8) Telemetry.Span {
    var span = (trace orelse Telemetry.Trace.none).start(span_name, .client);
    span.set("db.operation.name", op);
    if (sql.len > 0) span.set("db.query.text", sql);
    return span;
}

pub const Finish = struct {
    bindings: ?*const Db.Bindings = null,
    rows: ?usize = null,
    changes: ?usize = null,
    batch: ?*const []const Db.Batch.Item = null,
    err: ?anyerror = null,
};

// `bindings`/`batch` are read when the span ends, so they only need to outlive this call.
pub fn finish(span: *Telemetry.Span, f: Finish) void {
    if (!span.recording()) return;
    if (f.bindings) |b| if (b.* != .none) span.set("db.query.parameter", Telemetry.Fmt{ .ctx = b, .func = &fmtBindings });
    span.set("db.response.returned_rows", f.rows);
    span.set("zx.db.changes", f.changes);
    if (f.batch) |items| {
        span.set("db.operation.batch.size", items.len);
        span.set("zx.db.batch", Telemetry.Fmt{ .ctx = @ptrCast(items), .func = &fmtBatch });
    }
    if (f.err) |e| span.fail(e);
    span.end();
}

fn fmtBindings(ctx: *const anyopaque, w: *std.Io.Writer, sensitive: bool) std.Io.Writer.Error!void {
    if (!sensitive) return;
    const bindings: *const Db.Bindings = @ptrCast(@alignCast(ctx));
    try writeBindings(w, bindings.*);
}

// `\n  [i] <sql> [bindings]` per statement.
fn fmtBatch(ctx: *const anyopaque, w: *std.Io.Writer, sensitive: bool) std.Io.Writer.Error!void {
    const items: *const []const Db.Batch.Item = @ptrCast(@alignCast(ctx));
    for (items.*, 0..) |item, i| {
        try w.print("\n  [{d}] ", .{i});
        try Telemetry.Console.writeSql(w, item.sql);
        if (sensitive) try writeBindings(w, item.bindings);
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
