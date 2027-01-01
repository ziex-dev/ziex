//! Build tool for `app.static`:
//!
//!     zx-static [--compress <encoding>]... [--embed] <out dir> (--file <dest> <path> | --dir <dest> <path>)...
//!
//! Every input file lands at its `dest` (a `--dir` input's files under it). `--embed`
//! writes them to `out dir` with `static.zig` naming each, in the first `--compress`
//! encoding that makes it smaller; without it, each encoding writes `dest.<ext>` (such
//! as `dest.gz`) for each file it shrinks.
const std = @import("std");

pub const Encoding = enum {
    gzip,

    fn ext(e: Encoding) []const u8 {
        return switch (e) {
            .gzip => ".gz",
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    var encodings: std.ArrayList(Encoding) = .empty;
    var embed = false;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--compress") and i + 1 < args.len) {
            i += 1;
            try encodings.append(arena, std.meta.stringToEnum(Encoding, args[i]) orelse return error.UnknownEncoding);
        } else if (std.mem.eql(u8, args[i], "--embed")) embed = true else break;
    }
    if (i >= args.len) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    var out = try cwd.openDir(io, args[i], .{});
    defer out.close(io);
    i += 1;

    var src: std.Io.Writer.Allocating = .init(arena);
    const w = &src.writer;
    try w.writeAll(header);
    try w.writeAll("pub const compress: []const []const u8 = &.{");
    for (encodings.items) |e| try w.print(" \"{s}\",", .{@tagName(e)});
    try w.writeAll(" };\npub const files: []const File = &.{\n");
    var n: usize = 0;
    var ctx: Ctx = .{ .io = io, .arena = arena, .out = out, .w = w, .n = &n, .encodings = encodings.items, .embed = embed };
    while (i + 3 <= args.len) : (i += 3) {
        const dest = std.mem.trim(u8, args[i + 1], "/");
        if (std.mem.eql(u8, args[i], "--file")) {
            try ctx.add(dest, try cwd.readFileAlloc(io, args[i + 2], arena, .unlimited));
        } else if (std.mem.eql(u8, args[i], "--dir")) {
            var dir = try cwd.openDir(io, args[i + 2], .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(arena);
            defer walker.deinit(io);
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                const rel = try std.mem.replaceOwned(u8, arena, entry.path, "\\", "/");
                const path = if (dest.len == 0) rel else try std.fmt.allocPrint(arena, "{s}/{s}", .{ dest, rel });
                try ctx.add(path, try entry.dir.readFileAlloc(io, entry.basename, arena, .unlimited));
            }
        } else return error.Usage;
    }
    if (i != args.len) return error.Usage;
    try w.writeAll("};\n");
    if (embed) try out.writeFile(io, .{ .sub_path = "static.zig", .data = src.written() });
}

// `encoding` is the `compress` entry `data` is in, or empty; `etag` is of the plain file.
const header =
    \\pub const File = struct { path: []const u8, data: []const u8, encoding: []const u8, etag: []const u8 };
    \\
;

const Ctx = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    out: std.Io.Dir,
    w: *std.Io.Writer,
    n: *usize,
    encodings: []const Encoding,
    embed: bool,

    fn add(ctx: *Ctx, path: []const u8, data: []const u8) !void {
        if (ctx.embed) {
            var stored = data;
            var encoding: []const u8 = "";
            for (ctx.encodings) |e| {
                const packed_data = try compress(ctx.arena, e, data);
                if (packed_data.len < data.len) {
                    stored = packed_data;
                    encoding = @tagName(e);
                    break;
                }
            }
            const name = try std.fmt.allocPrint(ctx.arena, "{d}", .{ctx.n.*});
            ctx.n.* += 1;
            try ctx.out.writeFile(ctx.io, .{ .sub_path = name, .data = stored });
            try ctx.w.print("    .{{ .path = \"/{f}\", .data = @embedFile(\"{s}\"), .encoding = \"{s}\", .etag = \"\\\"{x:0>16}\\\"\" }},\n", .{
                std.zig.fmtString(path), name, encoding, std.hash.Wyhash.hash(0, data),
            });
            return;
        }
        for (ctx.encodings) |e| {
            const packed_data = try compress(ctx.arena, e, data);
            if (packed_data.len >= data.len) continue;
            const variant = try std.mem.concat(ctx.arena, u8, &.{ path, e.ext() });
            if (std.Io.Dir.path.dirname(variant)) |dir| try ctx.out.createDirPath(ctx.io, dir);
            try ctx.out.writeFile(ctx.io, .{ .sub_path = variant, .data = packed_data });
        }
    }
};

// The `zx_static` module when nothing is embedded: `compress` names the encodings
// whose `name.<ext>` files sit beside the static files.
pub fn stub(arena: std.mem.Allocator, encodings: []const []const u8) []const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll(header) catch @panic("OOM");
    w.writeAll("pub const compress: []const []const u8 = &.{") catch @panic("OOM");
    for (encodings) |e| w.print(" \"{s}\",", .{e}) catch @panic("OOM");
    w.writeAll(" };\npub const files: []const File = &.{};\n") catch @panic("OOM");
    return out.written();
}

fn compress(arena: std.mem.Allocator, e: Encoding, data: []const u8) ![]u8 {
    switch (e) {
        .gzip => {
            var out: std.Io.Writer.Allocating = try .initCapacity(arena, data.len);
            const window = try arena.alloc(u8, std.compress.flate.max_window_len);
            var c: std.compress.flate.Compress = try .init(&out.writer, window, .gzip, .best);
            try c.writer.writeAll(data);
            try c.finish();
            return out.written();
        },
    }
}
