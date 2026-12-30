const Cache = @This();

const std = @import("std");
const zx = @import("../../root.zig");
const builtin = @import("builtin");

const Kv = @import("Kv.zig");

const Allocator = std.mem.Allocator;

pub const Mem = @import("Cache/Mem/cache.zig");

// Behind `memory`; null keeps entries in this process only.
backend: ?Kv = null,
namespace: []const u8 = "default",
allocator: std.mem.Allocator,
io: std.Io,
memory: ?*Mem.Cache(Entry) = null,
// Told about each access; the devtool sets it in dev.
observer: ?*const Observer = null,

pub const Access = enum { hit, miss, write, delete };
pub const Observer = fn (access: Access, namespace: []const u8, key: []const u8) void;

pub const PutOptions = Kv.PutOptions;

pub const Error = error{
    Unavailable,
};

pub const Options = struct {
    max_size: u32 = 8000,
    segment_count: u16 = 8,
    gets_per_promote: u8 = 5,
    shrink_ratio: f32 = 0.2,
};

const Entry = struct {
    bytes: []u8,
    stamp: u64,

    pub fn removedFromCache(self: Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};

// The line before each value in `backend`.
const Meta = struct {
    version: u8 = 1,
    /// Unix seconds; 0 = never expires.
    expires_at: u64 = 0,
    // See `getRendered`; 0 for the app's own entries.
    stamp: u64 = 0,
};

pub const Rendered = struct {
    bytes: []u8,
    /// Unix seconds.
    expires_at: u64,
    stamp: u64,
};

pub fn init(allocator: Allocator, io: std.Io, kv: ?Kv, options: Options) !Cache {
    const mem_config = Mem.Config{
        .max_size = options.max_size,
        .segment_count = options.segment_count,
        .gets_per_promote = options.gets_per_promote,
        .shrink_ratio = options.shrink_ratio,
    };

    const memory = try allocator.create(Mem.Cache(Entry));
    errdefer allocator.destroy(memory);
    memory.* = try Mem.Cache(Entry).init(io, allocator, mem_config);

    return .{
        .backend = kv,
        .namespace = "default",
        .allocator = allocator,
        .io = io,
        .memory = memory,
    };
}

pub fn deinit(self: *Cache) void {
    if (self.memory) |mem| {
        const allocator = mem.allocator;
        mem.deinit();
        allocator.destroy(mem);
        self.memory = null;
    }
}

/// The app's own entries under `ns`, apart from every other namespace's.
pub fn scoped(self: Cache, comptime ns: @EnumLiteral()) Cache {
    switch (ns) {
        .component, .components => @compileError("cached components are in `zx.cache.components()`"),
        .page, .pages => @compileError("cached pages are in `zx.cache.pages()`"),
        else => {},
    }
    return self.in(@tagName(ns));
}

/// HTML of components with `@caching`, by the key given there: `"10m:nav"` is `nav`.
pub fn components(self: Cache) Cache {
    return self.in(components_namespace);
}

/// Pages with `caching`, by path and query: `/blog`, `/blog?page=2`.
pub fn pages(self: Cache) Cache {
    return self.in(pages_namespace);
}

pub const components_namespace = "components";
pub const pages_namespace = "pages";

fn in(self: Cache, namespace: []const u8) Cache {
    var cache = self;
    cache.namespace = namespace;
    return cache;
}

fn observe(self: Cache, access: Access, key: []const u8) void {
    if (self.observer) |f| f(access, self.namespace, key);
}

fn boundBackend(self: Cache) ?Kv {
    var kv = self.backend orelse return null;
    kv.namespace = if (self.namespace.len == 0) "default" else self.namespace;
    return kv;
}

pub fn get(self: Cache, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
    const found = try self.lookup(allocator, key);
    self.observe(if (found == null) .miss else .hit, key);
    return if (found) |f| f.bytes else null;
}

/// HTML from `putRendered`, unless it was stored with another `stamp`: made by another
/// build, or from other props under the same key.
pub fn getRendered(self: Cache, allocator: std.mem.Allocator, key: []const u8, stamp: u64) !?Rendered {
    const found = try self.lookup(allocator, key);
    const usable = if (found) |f| f.stamp == stamp else false;
    self.observe(if (usable) .hit else .miss, key);
    if (usable) return found;
    if (found) |f| allocator.free(f.bytes);
    return null;
}

fn lookup(self: Cache, allocator: std.mem.Allocator, key: []const u8) !?Rendered {
    const memory = self.memory orelse return error.Unavailable;

    const scoped_key = try scopedKey(allocator, self.namespace, key);
    defer allocator.free(scoped_key);

    if (memory.get(scoped_key)) |entry| {
        defer entry.release();
        return .{ .bytes = try allocator.dupe(u8, entry.value.bytes), .expires_at = entry.expires, .stamp = entry.value.stamp };
    }

    const backend = self.boundBackend() orelse return null;
    const stored_key = try self.storedKey(allocator, key);
    defer allocator.free(stored_key);
    const encoded = (try backend.get(allocator, stored_key)) orelse return null;
    defer allocator.free(encoded);

    const stored = Kv.Meta.split(Meta, encoded);
    if (stored == null or isExpired(self.io, stored.?.meta.expires_at)) {
        try backend.delete(stored_key);
        return null;
    }
    const meta = stored.?.meta;
    try self.remember(scoped_key, stored.?.rest, meta);
    return .{ .bytes = try allocator.dupe(u8, stored.?.rest), .expires_at = meta.expires_at, .stamp = meta.stamp };
}

pub fn as(self: Cache, allocator: std.mem.Allocator, key: []const u8, comptime T: type) !?T {
    const raw = (try self.get(allocator, key)) orelse return null;
    defer allocator.free(raw);
    return try Kv.decodeTyped(T, allocator, raw);
}

pub fn put(self: Cache, key: []const u8, value: []const u8, options: PutOptions) !void {
    return self.putRendered(key, value, 0, options);
}

pub fn putRendered(self: Cache, key: []const u8, value: []const u8, stamp: u64, options: PutOptions) !void {
    if (self.memory == null) return error.Unavailable;
    const allocator = self.allocator;
    const meta: Meta = .{ .expires_at = expiresAt(self.io, options), .stamp = stamp };

    if (self.boundBackend()) |backend| {
        var line_buf: [Kv.Meta.max_len]u8 = undefined;
        const encoded = try std.mem.concat(allocator, u8, &.{ Kv.Meta.line(&line_buf, meta), value });
        defer allocator.free(encoded);
        // Only cleans up, as `meta` has the expiry: Workers KV takes no less than a minute.
        const ttl: ?std.Io.Duration = if (options.ttl) |t| .fromSeconds(@max(60, t.toSeconds())) else null;
        const stored_key = try self.storedKey(allocator, key);
        defer allocator.free(stored_key);
        try backend.put(stored_key, encoded, .{ .ttl = ttl });
    }

    const scoped_key = try scopedKey(allocator, self.namespace, key);
    defer allocator.free(scoped_key);
    try self.remember(scoped_key, value, meta);
    self.observe(.write, key);
}

pub fn putAs(self: Cache, key: []const u8, value: anytype, options: PutOptions) !void {
    _ = self.memory orelse return error.Unavailable;

    var writer = std.Io.Writer.Allocating.init(self.allocator);
    defer writer.deinit();
    try Kv.encodeTyped(&writer.writer, value);
    try self.put(key, writer.written(), options);
}

/// Returns whether the key existed.
pub fn delete(self: Cache, key: []const u8) !bool {
    const memory = self.memory orelse return error.Unavailable;
    const allocator = self.allocator;

    const scoped_key = try scopedKey(allocator, self.namespace, key);
    defer allocator.free(scoped_key);
    var existed = memory.del(scoped_key);

    if (self.boundBackend()) |backend| {
        const stored_key = try self.storedKey(allocator, key);
        defer allocator.free(stored_key);
        const stored = try backend.get(allocator, stored_key);
        defer if (stored) |bytes| allocator.free(bytes);
        try backend.delete(stored_key);
        existed = existed or stored != null;
    }
    self.observe(.delete, key);
    return existed;
}

pub fn list(self: Cache, allocator: std.mem.Allocator, prefix: []const u8) ![][]u8 {
    const memory = self.memory orelse return error.Unavailable;
    const backend = self.boundBackend() orelse {
        const scoped_prefix = try scopedKey(allocator, self.namespace, prefix);
        defer allocator.free(scoped_prefix);
        const keys = try memory.keys(allocator, scoped_prefix);
        const skip = scoped_prefix.len - prefix.len;
        for (keys) |*key| {
            const scoped_key = key.*;
            defer allocator.free(scoped_key);
            key.* = try allocator.dupe(u8, scoped_key[skip..]);
        }
        return keys;
    };
    const stored_prefix = try self.storedKey(allocator, prefix);
    defer allocator.free(stored_prefix);
    const skip = stored_prefix.len - prefix.len;
    const keys = try backend.list(allocator, stored_prefix);
    defer {
        for (keys) |key| allocator.free(key);
        allocator.free(keys);
    }

    var live_keys: std.ArrayList([]u8) = .empty;
    defer live_keys.deinit(allocator);

    for (keys) |key| {
        const encoded = (try backend.get(allocator, key)) orelse continue;
        defer allocator.free(encoded);
        const stored = Kv.Meta.split(Meta, encoded);
        if (stored == null or isExpired(self.io, stored.?.meta.expires_at)) {
            try backend.delete(key);
            continue;
        }
        try live_keys.append(allocator, try allocator.dupe(u8, key[skip..]));
    }

    return live_keys.toOwnedSlice(allocator);
}

pub fn deletePrefix(self: Cache, prefix: []const u8) !usize {
    const memory = self.memory orelse return error.Unavailable;
    const allocator = self.allocator;
    const backend = self.boundBackend();
    const stored_prefix = try self.storedKey(allocator, prefix);
    defer allocator.free(stored_prefix);
    const skip = if (backend != null) stored_prefix.len - prefix.len else 0;
    const keys = if (backend) |kv| try kv.list(allocator, stored_prefix) else try self.list(allocator, prefix);
    defer {
        for (keys) |key| allocator.free(key);
        allocator.free(keys);
    }

    for (keys) |found| {
        if (backend) |kv| try kv.delete(found);

        const key = found[skip..];
        const scoped_key = try scopedKey(allocator, self.namespace, key);
        defer allocator.free(scoped_key);
        _ = memory.del(scoped_key);
        self.observe(.delete, key);
    }
    return keys.len;
}

/// Namespaces with entries in memory, unsorted.
pub fn namespaces(self: Cache, arena: std.mem.Allocator) ![]const []const u8 {
    const memory = self.memory orelse return error.Unavailable;
    var out: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (try memory.keys(arena, "")) |key| {
        try out.put(arena, key[0 .. std.mem.findScalar(u8, key, separator) orelse continue], {});
    }
    return out.keys();
}

// On edge every namespace without a binding of its own shares one with `zx.kv`.
fn storedKey(self: Cache, allocator: Allocator, key: []const u8) ![]u8 {
    return allocator.print("cache:{s}:{s}", .{ self.namespace, key });
}

const separator = '\x1f';

fn scopedKey(allocator: Allocator, ns: []const u8, key: []const u8) ![]u8 {
    return allocator.print("{s}{c}{s}", .{ ns, separator, key });
}

fn now(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Timestamp.now(io, .real).toSeconds()));
}

fn expiresAt(io: std.Io, options: PutOptions) u64 {
    const ttl = options.ttl orelse return 0;
    return now(io) + @as(u64, @intCast(@max(0, ttl.toSeconds())));
}

fn isExpired(io: std.Io, expires_at: u64) bool {
    return expires_at != 0 and expires_at <= now(io);
}

fn remember(self: Cache, scoped_key: []const u8, value: []const u8, meta: Meta) !void {
    const memory = self.memory orelse return error.Unavailable;
    const value_copy = try memory.allocator.dupe(u8, value);
    errdefer memory.allocator.free(value_copy);

    // `Mem` adds the clock back to it, in 32 bits.
    const current = now(self.io);
    const until = if (meta.expires_at == 0) never else @min(meta.expires_at, never);
    try memory.put(scoped_key, .{ .bytes = value_copy, .stamp = meta.stamp }, .{ .ttl = @intCast(until -| current) });
}

// A second of slack for the clock moving on between `remember` and `Mem`.
const never = std.math.maxInt(u32) - 60;

pub const failing: Cache = .{
    .allocator = .failing,
    .io = .failing,
};
