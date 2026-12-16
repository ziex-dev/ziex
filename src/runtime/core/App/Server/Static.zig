//! Static files, per `app.static`: built into the server, or read from the static dir
//! (`name.gz` beside a file when the client accepts gzip).
const std = @import("std");
const embedded = @import("zx_static");

pub const File = struct {
    data: []const u8,
    gzip: bool = false,
    cache_control: ?[]const u8 = null,
    // Has a gzipped variant, so the response depends on `Accept-Encoding`.
    varies: bool = false,
};

pub fn find(
    io: std.Io,
    arena: std.mem.Allocator,
    staticdir: []const u8,
    pathname: []const u8,
    accept_encoding: []const u8,
) !?File {
    const accepts_gzip = std.mem.find(u8, accept_encoding, "gzip") != null;
    const cache = cacheControl(pathname);
    for (embedded.files) |f| if (std.mem.eql(u8, f.path, pathname)) {
        if (!f.gzip or accepts_gzip) return .{ .data = f.data, .gzip = f.gzip, .cache_control = cache, .varies = f.gzip };
        return .{ .data = try gunzip(arena, f.data), .cache_control = cache, .varies = true };
    };

    const rel = if (pathname.len > 0 and pathname[0] == '/') pathname[1..] else pathname;
    if (rel.len == 0) return null;
    const path = try std.Io.Dir.path.join(arena, &.{ staticdir, rel });
    const cwd = std.Io.Dir.cwd();
    if (embedded.gzip and accepts_gzip) {
        const gz = try std.fmt.allocPrint(arena, "{s}.gz", .{path});
        if (cwd.readFileAlloc(io, gz, arena, .unlimited)) |data| {
            return .{ .data = data, .gzip = true, .cache_control = cache, .varies = true };
        } else |_| {}
    }
    const data = cwd.readFileAlloc(io, path, arena, .unlimited) catch return null;
    return .{ .data = data, .cache_control = cache, .varies = embedded.gzip };
}

pub const cache_forever = "public, max-age=31536000, immutable";

// Release asset names are content-hashed, so the URL changes with the file. Debug
// names are not, so an edit reuses the URL and the browser must revalidate.
fn cacheControl(pathname: []const u8) ?[]const u8 {
    if (@import("builtin").mode == .debug) {
        return if (std.mem.startsWith(u8, pathname, "/assets/")) "no-cache" else null;
    }
    return if (std.mem.startsWith(u8, pathname, "/assets/_/")) cache_forever else null;
}

fn gunzip(arena: std.mem.Allocator, data: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(data);
    var d: std.compress.flate.Decompress = .init(&in, .gzip, &.{});
    var out: std.Io.Writer.Allocating = .init(arena);
    _ = try d.reader.streamRemaining(&out.writer);
    return out.written();
}
