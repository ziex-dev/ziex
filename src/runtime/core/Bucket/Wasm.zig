/// Objects through the edge host's bucket binding, e.g. `new Ziex({ bucket: "BUCKET" })`.
/// The binding has Cloudflare R2's shape, so an R2 binding works as is and any
/// other runtime can provide an object with the same methods.
const Wasm = @This();

const std = @import("std");
const zx = @import("../../../root.zig");
const Bucket = @import("../Bucket.zig");
const Wire = @import("../Wire.zig");
const host = @import("../../wasm/imports.zig");

// No host natively, so every call fails there without touching wasm-only code.

binding: []const u8 = "default",
// R2, like S3, needs at least 5 MiB for every upload part but the last.
part_size: usize = 5 * 1024 * 1024,

pub const Env = enum {
    binding,

    // The environment variable name.
    pub fn key(self: Env) []const u8 {
        return switch (self) {
            .binding => "BUCKET_BINDING",
        };
    }
};

pub fn bucket(w: *Wasm) Bucket {
    return .{ .userdata = w, .vtable = &.{
        .head = &head,
        .get = &get,
        .put = &put,
        .delete = &delete,
        .list = &list,
        .open = &open,
        .upload = &upload,
        .presign = &Bucket.unavailablePresign,
    } };
}

fn from(userdata: ?*anyopaque) *Wasm {
    return @ptrCast(@alignCast(userdata));
}

// Host results below zero; the host logs the cause of `failed`.
const not_found: i32 = -1;
const failed: i32 = -3;

fn check(n: i32) Bucket.Error!void {
    if (n >= 0) return;
    if (n == host.missing or n == host.unsupported) return error.Unavailable;
    return error.StorageFailed;
}

// --- Wire --- //

// Flat `Wire` args, mirrored in `pkg/ziex/src/runtime/bucket.ts`:
// meta:    [key, size, etag, lastModified, contentType, contentDisposition, contentEncoding, cacheControl, (name, value)*]
// put:     [key, contentType, contentDisposition, contentEncoding, cacheControl, (name, value)*]
// get:     [key, offset, length]
// list:    [prefix, delimiter, cursor, limit]; the reply is rows: [cursor, prefix*], then one meta per object.
const meta_len = 8;

fn encode(arena: std.mem.Allocator, values: []const Wire.Value) error{OutOfMemory}![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    Wire.encodeArgs(&aw.writer, .{ .list = values }) catch return error.OutOfMemory;
    return aw.written();
}

fn putArgs(arena: std.mem.Allocator, key: []const u8, options: Bucket.PutOptions) error{OutOfMemory}![]const u8 {
    const v = try arena.alloc(Wire.Value, 5 + 2 * options.metadata.len);
    v[0] = .of(key);
    v[1] = .of(options.content_type);
    v[2] = .of(options.content_disposition);
    v[3] = .of(options.content_encoding);
    v[4] = .of(options.cache_control);
    for (options.metadata, 0..) |h, i| {
        v[5 + 2 * i] = .of(h.name);
        v[6 + 2 * i] = .of(h.value);
    }
    return encode(arena, v);
}

fn getArgs(arena: std.mem.Allocator, key: []const u8, options: Bucket.GetOptions) error{OutOfMemory}![]const u8 {
    const r = options.range;
    return encode(arena, &.{ .of(key), .of(if (r) |x| x.offset else null), .of(if (r) |x| x.length else null) });
}

fn text(v: Wire.Value) Bucket.Error![]const u8 {
    return if (v == .text) v.text else error.InvalidResponse;
}

fn optText(v: Wire.Value) Bucket.Error!?[]const u8 {
    return if (v == .null) null else try text(v);
}

fn int(v: Wire.Value) Bucket.Error!i64 {
    return if (v == .integer) v.integer else error.InvalidResponse;
}

fn metaOf(arena: std.mem.Allocator, v: []const Wire.Value) Bucket.Error!Bucket.Meta {
    if (v.len < meta_len or (v.len - meta_len) % 2 != 0) return error.InvalidResponse;
    const custom = try arena.alloc(Bucket.Header, (v.len - meta_len) / 2);
    for (custom, 0..) |*d, i| d.* = .{ .name = try text(v[meta_len + 2 * i]), .value = try text(v[meta_len + 2 * i + 1]) };
    return .{
        .key = try text(v[0]),
        .size = std.math.cast(u64, try int(v[1])) orelse return error.InvalidResponse,
        .etag = try text(v[2]),
        .last_modified = try int(v[3]),
        .content_type = try optText(v[4]),
        .content_disposition = try optText(v[5]),
        .content_encoding = try optText(v[6]),
        .cache_control = try optText(v[7]),
        .metadata = custom,
    };
}

fn parseMeta(arena: std.mem.Allocator, bytes: []const u8) Bucket.Error!Bucket.Meta {
    const v = Wire.decodeArgs(arena, bytes) catch return error.InvalidResponse;
    return metaOf(arena, v);
}

// --- Bucket --- //

fn head(userdata: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8) Bucket.Error!?Bucket.Object {
    if (comptime !zx.platform.isWasm()) return error.Unavailable;
    const w = from(userdata);
    var out: [*]u8 = undefined;
    const n = host.wait(.bucket_head, .{ w.binding, key, &out });
    if (n == not_found) return null;
    try check(n);
    const raw = host.owned(out, n);
    defer host.free(raw);

    const arena = try Bucket.createArena(allocator);
    errdefer Bucket.destroyArena(arena);
    return .{ .meta = try parseMeta(arena.allocator(), raw), .arena = arena };
}

// The host answers with `[u32 meta length][meta args][body]`.
fn get(userdata: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8, options: Bucket.GetOptions) Bucket.Error!?Bucket.Object {
    if (comptime !zx.platform.isWasm()) return error.Unavailable;
    const w = from(userdata);
    const arena = try Bucket.createArena(allocator);
    errdefer Bucket.destroyArena(arena);
    const a = arena.allocator();

    var out: [*]u8 = undefined;
    const n = host.wait(.bucket_get, .{ w.binding, try getArgs(a, key, options), &out });
    if (n == not_found) {
        Bucket.destroyArena(arena);
        return null;
    }
    try check(n);
    if (n < 4) return error.InvalidResponse;
    const raw = host.owned(out, n);
    defer host.free(raw);

    const len = std.mem.readInt(u32, raw[0..4], .little);
    if (4 + @as(usize, len) > raw.len) return error.InvalidResponse;
    const meta = try parseMeta(a, raw[4..][0..len]);
    return .{ .meta = meta, .body = try a.dupe(u8, raw[4 + len ..]), .arena = arena };
}

fn put(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    key: []const u8,
    body: []const u8,
    options: Bucket.PutOptions,
) Bucket.Error!void {
    if (comptime !zx.platform.isWasm()) return error.Unavailable;
    const w = from(userdata);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try check(host.wait(.bucket_put, .{ w.binding, try putArgs(arena, key, options), body }));
}

fn delete(userdata: ?*anyopaque, _: std.mem.Allocator, key: []const u8) Bucket.Error!void {
    if (comptime !zx.platform.isWasm()) return error.Unavailable;
    const w = from(userdata);
    try check(host.wait(.bucket_delete, .{ w.binding, key }));
}

fn list(userdata: ?*anyopaque, allocator: std.mem.Allocator, options: Bucket.ListOptions) Bucket.Error!Bucket.List {
    if (comptime !zx.platform.isWasm()) return error.Unavailable;
    const w = from(userdata);
    const arena = try Bucket.createArena(allocator);
    errdefer Bucket.destroyArena(arena);
    const a = arena.allocator();

    const req = try encode(a, &.{ .of(options.prefix), .of(options.delimiter), .of(options.cursor), .of(options.limit) });
    var out: [*]u8 = undefined;
    const n = host.wait(.bucket_list, .{ w.binding, req, &out });
    try check(n);
    if (n == 0) return error.InvalidResponse;
    const raw = host.owned(out, n);
    defer host.free(raw);

    const rows = Wire.decodeRows(a, raw) catch return error.InvalidResponse;
    if (rows.len == 0 or rows[0].len == 0) return error.InvalidResponse;
    const prefixes = try a.alloc([]const u8, rows[0].len - 1);
    for (prefixes, rows[0][1..]) |*d, v| d.* = try text(v);
    const objects = try a.alloc(Bucket.Meta, rows.len - 1);
    for (objects, rows[1..]) |*d, row| d.* = try metaOf(a, row);
    return .{ .objects = objects, .prefixes = prefixes, .cursor = try optText(rows[0][0]), .arena = arena };
}

// --- Streaming --- //

const Stream = struct {
    reader: Bucket.Reader,
    handle: u32,
    interface: std.Io.Reader,
    buffer: [4096]u8,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const st: *Stream = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = host.wait(.bucket_read, .{ st.handle, dest });
        if (n < 0) return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        w.advance(@intCast(n));
        return @intCast(n);
    }

    fn close(r: *Bucket.Reader) void {
        const st: *Stream = @fieldParentPtr("reader", r);
        _ = host.call(.bucket_close, .{st.handle});
    }
};

fn open(userdata: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8, options: Bucket.GetOptions) Bucket.Error!?*Bucket.Reader {
    if (comptime !zx.platform.isWasm()) return error.Unavailable;
    const w = from(userdata);
    const arena = try Bucket.createArena(allocator);
    errdefer Bucket.destroyArena(arena);
    const a = arena.allocator();

    var out: [*]u8 = undefined;
    var handle: u32 = 0;
    const n = host.wait(.bucket_open, .{ w.binding, try getArgs(a, key, options), &out, &handle });
    if (n == not_found) {
        Bucket.destroyArena(arena);
        return null;
    }
    try check(n);
    errdefer _ = host.call(.bucket_close, .{handle});
    if (n == 0) return error.InvalidResponse;
    const raw = host.owned(out, n);
    defer host.free(raw);

    const st = try a.create(Stream);
    st.handle = handle;
    st.interface = .{ .vtable = &.{ .stream = Stream.stream }, .buffer = &st.buffer, .seek = 0, .end = 0 };
    st.reader = .{ .meta = try parseMeta(a, raw), .interface = &st.interface, .arena = arena, .close_fn = Stream.close };
    return &st.reader;
}

// The host starts a multipart upload with the first part and keeps its parts,
// or sends one put when `finish` comes first.
const Upload = struct {
    upload: Bucket.Upload,
    handle: u32,

    const vtable: Bucket.Upload.VTable = .{ .part = part, .finish = finish, .abort = abort };

    fn part(u: *Bucket.Upload, bytes: []const u8) Bucket.Error!void {
        const up: *Upload = @fieldParentPtr("upload", u);
        try check(host.wait(.bucket_upload_part, .{ up.handle, bytes }));
    }

    fn finish(u: *Bucket.Upload, rest: []const u8) Bucket.Error!void {
        const up: *Upload = @fieldParentPtr("upload", u);
        try check(host.wait(.bucket_upload_finish, .{ up.handle, rest }));
    }

    // The host forgets the handle after `finish` either way, so this is harmless then.
    fn abort(u: *Bucket.Upload) void {
        const up: *Upload = @fieldParentPtr("upload", u);
        _ = host.wait(.bucket_upload_abort, .{up.handle});
    }
};

fn upload(userdata: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8, options: Bucket.PutOptions) Bucket.Error!*Bucket.Upload {
    if (comptime !zx.platform.isWasm()) return error.Unavailable;
    const w = from(userdata);
    const arena = try Bucket.createArena(allocator);
    errdefer Bucket.destroyArena(arena);
    const a = arena.allocator();

    var handle: u32 = 0;
    try check(host.wait(.bucket_upload, .{ w.binding, try putArgs(a, key, options), &handle }));

    const up = try a.create(Upload);
    up.* = .{ .upload = .init(try a.alloc(u8, w.part_size), &Upload.vtable, arena), .handle = handle };
    return &up.upload;
}
