//! Build tool for `app.static`:
//!
//!     zx-static [--gzip] [--embed] <out dir> (--file <dest> <path> | --dir <dest> <path>)...
//!
//! Every input file lands at its `dest` (a `--dir` input's files under it). `--embed`
//! writes them to `out dir` with `static.zig` naming each, gzipped where that's smaller
//! if `--gzip`; without it, `--gzip` writes `dest.gz` for each file it shrinks.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    var gzip = false;
    var embed = false;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--gzip")) gzip = true else if (std.mem.eql(u8, args[i], "--embed")) embed = true else break;
    }
    if (i >= args.len) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    var out = try cwd.openDir(io, args[i], .{});
    defer out.close(io);
    i += 1;

    var src: std.Io.Writer.Allocating = .init(arena);
    const w = &src.writer;
    try w.writeAll(
        \\pub const File = struct { path: []const u8, data: []const u8, gzip: bool };
        \\pub const gzip = false;
        \\pub const files: []const File = &.{
        \\
    );
    var n: usize = 0;
    var ctx: Ctx = .{ .io = io, .arena = arena, .out = out, .w = w, .n = &n, .gzip = gzip, .embed = embed };
    while (i + 3 <= args.len) : (i += 3) {
        const dest = std.mem.trim(u8, args[i + 1], "/");
        if (std.mem.eql(u8, args[i], "--file")) {
            try ctx.add(dest, try cwd.readFileAlloc(io, args[i + 2], arena, .unlimited));
        } else if (std.mem.eql(u8, args[i], "--dir")) {
            var dir = try cwd.openDir(io, args[i + 2], .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(arena);
            defer walker.deinit();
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

const Ctx = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    out: std.Io.Dir,
    w: *std.Io.Writer,
    n: *usize,
    gzip: bool,
    embed: bool,

    fn add(ctx: *Ctx, path: []const u8, data: []const u8) !void {
        const gz = if (ctx.gzip) try compress(ctx.arena, data) else data;
        const smaller = gz.len < data.len;
        if (ctx.embed) {
            const name = try std.fmt.allocPrint(ctx.arena, "{d}", .{ctx.n.*});
            ctx.n.* += 1;
            try ctx.out.writeFile(ctx.io, .{ .sub_path = name, .data = if (smaller) gz else data });
            try ctx.w.print("    .{{ .path = \"/{f}\", .data = @embedFile(\"{s}\"), .gzip = {} }},\n", .{ std.zig.fmtString(path), name, smaller });
        } else if (smaller) {
            const gz_path = try std.fmt.allocPrint(ctx.arena, "{s}.gz", .{path});
            if (std.Io.Dir.path.dirname(gz_path)) |dir| try ctx.out.createDirPath(ctx.io, dir);
            try ctx.out.writeFile(ctx.io, .{ .sub_path = gz_path, .data = gz });
        }
    }
};

// The `zx_static` module when nothing is embedded: `gzip` says whether `name.gz` files
// sit beside the static files.
pub fn stub(comptime gzip: bool) []const u8 {
    return "pub const File = struct { path: []const u8, data: []const u8, gzip: bool };\n" ++
        "pub const gzip = " ++ (if (gzip) "true" else "false") ++ ";\n" ++
        "pub const files: []const File = &.{};\n";
}

fn compress(arena: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(arena, data.len);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var c: std.compress.flate.Compress = try .init(&out.writer, window, .gzip, .best);
    try c.writer.writeAll(data);
    try c.finish();
    return out.written();
}
