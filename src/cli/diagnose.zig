const std = @import("std");

const context = @import("shared/context.zig");
const Builder = @import("dev/Builder.zig");
const Diagnostics = @import("dev/Diagnostics.zig");
const cli_args = @import("root.zig");

const Invocation = context.Invocation;
pub const command = cli_args.diagnose;

pub fn run(ctx: Invocation, args: anytype) !void {
    try formatErrorFromStdin(ctx.app.io, ctx.allocator, ctx.writer, args.format);
}

fn formatErrorFromStdin(io: std.Io, allocator: std.mem.Allocator, writer: *std.Io.Writer, format: cli_args.DiagnoseFormat) !void {
    var stdin_file = std.Io.File.stdin();
    var raw_buf: [8192]u8 = undefined;
    var streaming_reader = stdin_file.readerStreaming(io, &raw_buf);
    const io_reader = &streaming_reader.interface;
    var diagnostics = std.ArrayList(Builder.Diagnostic).empty;
    defer {
        for (diagnostics.items) |d| {
            allocator.free(d.file);
            allocator.free(d.message);
            if (d.source_line) |sl| allocator.free(sl);
            if (d.caret_line) |cl| allocator.free(cl);
        }
        diagnostics.deinit(allocator);
    }

    var line_writer = std.Io.Writer.Allocating.init(allocator);
    defer line_writer.deinit();

    while (io_reader.streamDelimiter(&line_writer.writer, '\n')) |_| {
        const line = line_writer.written();
        _ = io_reader.takeByte() catch {};

        if (Builder.parseDiagnostic(allocator, line)) |diag| {
            try diagnostics.append(allocator, diag);
        } else if (diagnostics.items.len > 0) {
            var last_diag = &diagnostics.items[diagnostics.items.len - 1];
            if (last_diag.source_line == null) {
                if (line.len > 0) {
                    last_diag.source_line = try allocator.dupe(u8, line);
                    line_writer.clearRetainingCapacity();
                    continue;
                }
            } else if (last_diag.caret_line == null) {
                if (std.mem.findAny(u8, line, "^~") != null) {
                    last_diag.caret_line = try allocator.dupe(u8, line);
                    line_writer.clearRetainingCapacity();
                    continue;
                }
            }
        }

        line_writer.clearRetainingCapacity();
    } else |err| {
        if (err != error.EndOfStream) return err;
    }

    if (diagnostics.items.len == 0) return;

    Diagnostics.remap(allocator, diagnostics.items, .{ .io = io });
    Diagnostics.relocateCwd(io, allocator, diagnostics.items);
    const deduped = Diagnostics.dedupe(allocator, diagnostics.items);
    diagnostics.shrinkRetainingCapacity(deduped.len);

    const formatted = switch (format) {
        .pretty => try Diagnostics.formatOxlint(io, allocator, deduped),
        .zig => blk: {
            for (deduped) |*d| quoteSource(io, allocator, d);
            break :blk try Builder.formatDiagnostics(allocator, deduped);
        },
    };
    defer allocator.free(formatted);

    try writer.writeAll(formatted);
}

// A remapped diagnostic lost zig's quoted line; quote the `.zx` one, with a caret.
fn quoteSource(io: std.Io, allocator: std.mem.Allocator, d: *Builder.Diagnostic) void {
    if (d.source_line != null or d.line == 0 or d.col == 0) return;
    const source = std.Io.Dir.cwd().readFileAlloc(io, d.file, allocator, .limited(16 << 20)) catch return;
    defer allocator.free(source);
    var lines = std.mem.splitScalar(u8, source, '\n');
    var n: u32 = 1;
    const text = while (lines.next()) |l| : (n += 1) {
        if (n == d.line) break std.mem.trimEnd(u8, l, "\r");
    } else return;

    const col = d.col - 1;
    var len: usize = 0;
    while (col + len < text.len and (std.ascii.isAlphanumeric(text[col + len]) or text[col + len] == '_')) len += 1;
    const caret = allocator.alloc(u8, col + @max(len, 1)) catch return;
    @memset(caret[0..col], ' ');
    caret[col] = '^';
    @memset(caret[col + 1 ..], '~');
    d.source_line = allocator.dupe(u8, text) catch {
        allocator.free(caret);
        return;
    };
    d.caret_line = caret;
}
