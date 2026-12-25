//! Static files, per `app.static`: built into the server, or read from the static dir
//! (a compressed copy such as `name.gz` beside a file, for clients that accept it).
//! Answers like a standard file server: GET and HEAD, ETag and Last-Modified with
//! conditional 304s, single byte ranges, and a Cache-Control on every response.
const std = @import("std");
const builtin = @import("builtin");
const embedded = @import("zx_static");
const parseHttpDate = @import("../../Bucket/S3/xml.zig").parseHttpDate;
const ContentType = @import("../../http.zig").Response.ContentType;

const Header = std.http.Header;

pub const Encoding = enum {
    gzip,

    pub fn ext(e: Encoding) []const u8 {
        return switch (e) {
            .gzip => ".gz",
        };
    }
};

// `app.static.compress`, in order of preference.
const encodings: []const Encoding = blk: {
    var list: [embedded.compress.len]Encoding = undefined;
    for (embedded.compress, &list) |name, *e| {
        e.* = std.meta.stringToEnum(Encoding, name) orelse @compileError("unknown static encoding: " ++ name);
    }
    const final = list;
    break :blk &final;
};

pub const Request = struct {
    method: std.http.Method,
    path: []const u8,
    accept_encoding: ?[]const u8 = null,
    if_none_match: ?[]const u8 = null,
    if_modified_since: ?[]const u8 = null,
    range: ?[]const u8 = null,
    if_range: ?[]const u8 = null,
};

pub const Body = union(enum) {
    none,
    bytes: []const u8,
    file: struct { handle: std.Io.File, offset: u64, len: u64 },
};

pub const Response = struct {
    status: std.http.Status,
    headers: []const Header,
    // The Content-Length to send: the body's, or for HEAD and 304 what a GET would send.
    length: u64,
    body: Body,

    pub fn deinit(r: Response, io: std.Io) void {
        if (r.body == .file) r.body.file.handle.close(io);
    }

    pub fn write(r: Response, io: std.Io, w: *std.Io.Writer) !void {
        switch (r.body) {
            .none => {},
            .bytes => |b| try w.writeAll(b),
            .file => |f| {
                var buf: [16 * 1024]u8 = undefined;
                var reader = f.handle.reader(io, &buf);
                try reader.seekTo(f.offset);
                try reader.interface.streamExact64(w, f.len);
            },
        }
    }
};

pub const cache_forever = "public, max-age=31536000, immutable";

// What was found for the path, before the request's method and conditions apply.
const Found = struct {
    path: []const u8,
    len: u64,
    data: union(enum) { bytes: []const u8, file: std.Io.File },
    etag: []const u8,
    mtime: ?i64 = null,
    encoding: ?Encoding = null,
    varies: bool,
};

pub fn serve(io: std.Io, arena: std.mem.Allocator, static_dir: []const u8, req: Request) !?Response {
    const path = try clean(arena, req.path) orelse return null;
    const found = try findEmbedded(arena, path, req) orelse try findFile(io, arena, static_dir, path, req) orelse return null;
    return try respond(io, arena, req, found);
}

fn findEmbedded(arena: std.mem.Allocator, path: []const u8, req: Request) !?Found {
    for (embedded.files) |f| if (std.mem.eql(u8, f.path, path)) {
        const enc: ?Encoding = if (f.encoding.len == 0) null else std.meta.stringToEnum(Encoding, f.encoding);
        var found: Found = .{ .path = path, .len = f.data.len, .data = .{ .bytes = f.data }, .etag = f.etag, .varies = enc != null };
        if (enc) |e| {
            if (accepts(req.accept_encoding, e)) {
                found.encoding = e;
                found.etag = try withEncoding(arena, f.etag, e);
            } else {
                const plain = try decode(arena, e, f.data);
                found.data = .{ .bytes = plain };
                found.len = plain.len;
            }
        }
        return found;
    };
    return null;
}

fn findFile(io: std.Io, arena: std.mem.Allocator, static_dir: []const u8, path: []const u8, req: Request) !?Found {
    if (path.len <= 1) return null;
    const full = try std.Io.Dir.path.join(arena, &.{ static_dir, path[1..] });
    const cwd = std.Io.Dir.cwd();
    for (encodings) |e| if (accepts(req.accept_encoding, e)) {
        const variant = try std.mem.concat(arena, u8, &.{ full, e.ext() });
        if (try open(io, cwd, variant)) |o| {
            return .{ .path = path, .len = o.stat.size, .data = .{ .file = o.file }, .etag = try fileEtag(arena, o.stat), .mtime = o.stat.mtime.toSeconds(), .encoding = e, .varies = true };
        }
    };
    const o = try open(io, cwd, full) orelse return null;
    return .{ .path = path, .len = o.stat.size, .data = .{ .file = o.file }, .etag = try fileEtag(arena, o.stat), .mtime = o.stat.mtime.toSeconds(), .varies = encodings.len > 0 };
}

fn open(io: std.Io, dir: std.Io.Dir, path: []const u8) !?struct { file: std.Io.File, stat: std.Io.File.Stat } {
    const file = dir.openFile(io, path, .{}) catch return null;
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) {
        file.close(io);
        return null;
    }
    return .{ .file = file, .stat = stat };
}

fn respond(io: std.Io, arena: std.mem.Allocator, req: Request, found: Found) !Response {
    var keep_file = false;
    defer if (!keep_file and found.data == .file) found.data.file.close(io);

    if (req.method != .GET and req.method != .HEAD) {
        const allow = try arena.dupe(Header, &.{.{ .name = "Allow", .value = "GET, HEAD" }});
        return .{ .status = .method_not_allowed, .headers = allow, .length = 0, .body = .none };
    }

    var headers: std.ArrayList(Header) = try .initCapacity(arena, 10);
    headers.appendAssumeCapacity(.{ .name = "Content-Type", .value = mime(found.path) });
    headers.appendAssumeCapacity(.{ .name = "X-Content-Type-Options", .value = "nosniff" });
    headers.appendAssumeCapacity(.{ .name = "Cache-Control", .value = cacheControl(found.path) });
    headers.appendAssumeCapacity(.{ .name = "ETag", .value = found.etag });
    if (found.mtime) |t| headers.appendAssumeCapacity(.{ .name = "Last-Modified", .value = try httpDate(arena, t) });
    if (found.encoding) |e| headers.appendAssumeCapacity(.{ .name = "Content-Encoding", .value = @tagName(e) });
    if (found.varies) headers.appendAssumeCapacity(.{ .name = "Vary", .value = "Accept-Encoding" });
    if (found.encoding == null) headers.appendAssumeCapacity(.{ .name = "Accept-Ranges", .value = "bytes" });

    if (notModified(req, found)) {
        return .{ .status = .not_modified, .headers = headers.items, .length = found.len, .body = .none };
    }

    var start: u64 = 0;
    var len = found.len;
    var status: std.http.Status = .ok;
    if (req.method == .GET and found.encoding == null) if (req.range) |value| if (ifRange(req.if_range, found)) {
        switch (parseRange(value, found.len)) {
            .none => {},
            .unsatisfiable => {
                try headers.append(arena, .{ .name = "Content-Range", .value = try std.fmt.allocPrint(arena, "bytes */{d}", .{found.len}) });
                return .{ .status = .range_not_satisfiable, .headers = headers.items, .length = 0, .body = .none };
            },
            .ok => |r| {
                start = r.start;
                len = r.end - r.start + 1;
                status = .partial_content;
                try headers.append(arena, .{ .name = "Content-Range", .value = try std.fmt.allocPrint(arena, "bytes {d}-{d}/{d}", .{ r.start, r.end, found.len }) });
            },
        }
    };

    if (req.method == .HEAD) return .{ .status = status, .headers = headers.items, .length = len, .body = .none };
    const body: Body = switch (found.data) {
        .bytes => |b| .{ .bytes = b[@intCast(start)..][0..@intCast(len)] },
        .file => |f| .{ .file = .{ .handle = f, .offset = start, .len = len } },
    };
    keep_file = true;
    return .{ .status = status, .headers = headers.items, .length = len, .body = body };
}

// If-None-Match wins over If-Modified-Since when both are sent.
fn notModified(req: Request, found: Found) bool {
    if (req.if_none_match) |inm| return etagMatches(inm, found.etag);
    const ims = parseHttpDate(req.if_modified_since orelse return false) orelse return false;
    const mtime = found.mtime orelse return false;
    return mtime <= @divFloor(ims, 1000);
}

// Weak comparison, as If-None-Match uses.
pub fn etagMatches(header: []const u8, etag: []const u8) bool {
    if (std.mem.eql(u8, std.mem.trim(u8, header, " \t"), "*")) return true;
    var it = std.mem.splitScalar(u8, header, ',');
    while (it.next()) |raw| {
        if (std.mem.eql(u8, opaqueTag(std.mem.trim(u8, raw, " \t")), opaqueTag(etag))) return true;
    }
    return false;
}

fn opaqueTag(etag: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, etag, "W/")) etag[2..] else etag;
}

// A Range applies only while the If-Range validator still names this file.
fn ifRange(header: ?[]const u8, found: Found) bool {
    const value = std.mem.trim(u8, header orelse return true, " \t");
    if (std.mem.startsWith(u8, value, "\"")) return std.mem.eql(u8, value, found.etag);
    const date = parseHttpDate(value) orelse return false;
    const mtime = found.mtime orelse return false;
    return mtime == @divFloor(date, 1000);
}

pub const Range = union(enum) {
    none,
    unsatisfiable,
    ok: struct { start: u64, end: u64 },
};

// One `bytes=` range; several, or a malformed one, serve the whole file instead.
pub fn parseRange(value: []const u8, len: u64) Range {
    const prefix = "bytes=";
    if (!std.mem.startsWith(u8, value, prefix)) return .none;
    const spec = std.mem.trim(u8, value[prefix.len..], " \t");
    if (std.mem.findScalar(u8, spec, ',') != null) return .none;
    const dash = std.mem.findScalar(u8, spec, '-') orelse return .none;
    const first = std.mem.trim(u8, spec[0..dash], " \t");
    const last = std.mem.trim(u8, spec[dash + 1 ..], " \t");
    if (first.len == 0) {
        const n = std.fmt.parseInt(u64, last, 10) catch return .none;
        if (n == 0 or len == 0) return .unsatisfiable;
        return .{ .ok = .{ .start = len - @min(n, len), .end = len - 1 } };
    }
    const start = std.fmt.parseInt(u64, first, 10) catch return .none;
    if (start >= len) return .unsatisfiable;
    const end = if (last.len == 0) len - 1 else @min(std.fmt.parseInt(u64, last, 10) catch return .none, len - 1);
    if (end < start) return .none;
    return .{ .ok = .{ .start = start, .end = end } };
}

// Whether `Accept-Encoding` takes `e`: named, or by `*`, without `q=0`.
pub fn accepts(header: ?[]const u8, e: Encoding) bool {
    var star = false;
    var it = std.mem.splitScalar(u8, header orelse return false, ',');
    while (it.next()) |item| {
        var parts = std.mem.splitScalar(u8, item, ';');
        const name = std.mem.trim(u8, parts.first(), " \t");
        var q: f32 = 1;
        while (parts.next()) |param| {
            const p = std.mem.trim(u8, param, " \t");
            if (std.ascii.startsWithIgnoreCase(p, "q=")) q = std.fmt.parseFloat(f32, p[2..]) catch 1;
        }
        if (std.ascii.eqlIgnoreCase(name, @tagName(e))) return q > 0;
        if (std.mem.eql(u8, name, "*")) star = q > 0;
    }
    return star;
}

// The request path decoded, or null when it could reach outside the static dir or
// names a dotfile (other than `.well-known`).
pub fn clean(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const path = std.Uri.percentDecodeInPlace(try arena.dupe(u8, raw));
    if (path.len == 0 or path[0] != '/') return null;
    if (std.mem.findAny(u8, path, "\\\x00") != null) return null;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        if (seg.len > 0 and seg[0] == '.' and !std.mem.eql(u8, seg, ".well-known")) return null;
    }
    return path;
}

// Validator for a file on disk: its mtime and size, as nginx does.
fn fileEtag(arena: std.mem.Allocator, stat: std.Io.File.Stat) ![]const u8 {
    const ns: u128 = @intCast(@max(0, stat.mtime.toNanoseconds()));
    return std.fmt.allocPrint(arena, "\"{x}-{x}\"", .{ ns, stat.size });
}

// The same file in another encoding is another representation, so another tag.
fn withEncoding(arena: std.mem.Allocator, etag: []const u8, e: Encoding) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}-{s}\"", .{ etag[0 .. etag.len - 1], @tagName(e) });
}

// Hashed client build output (`/assets/_/`) never changes at its URL. Anything else
// may, so the browser revalidates it each time: a 304 while it's unchanged.
fn cacheControl(path: []const u8) []const u8 {
    if (builtin.mode != .debug and std.mem.startsWith(u8, path, "/assets/_/")) return cache_forever;
    return "no-cache";
}

pub fn httpDate(arena: std.mem.Allocator, secs: i64) ![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, secs)) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const weekdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return std.fmt.allocPrint(arena, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekdays[day.day % 7],
        md.day_index + 1,
        months[md.month.numeric() - 1],
        yd.year,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

// With `charset=utf-8` on text, as every static file is served.
pub fn mime(path: []const u8) []const u8 {
    const ct = ContentType.fromPath(path) orelse return "application/octet-stream";
    return switch (ct) {
        inline else => |t| if (comptime t.isText()) @tagName(t) ++ "; charset=utf-8" else @tagName(t),
    };
}

fn decode(arena: std.mem.Allocator, e: Encoding, data: []const u8) ![]u8 {
    switch (e) {
        .gzip => {
            var in: std.Io.Reader = .fixed(data);
            var d: std.compress.flate.Decompress = .init(&in, .gzip, &.{});
            var out: std.Io.Writer.Allocating = .init(arena);
            _ = try d.reader.streamRemaining(&out.writer);
            return out.written();
        },
    }
}
