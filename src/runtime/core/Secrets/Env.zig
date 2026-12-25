/// Secrets from environment variables, optionally merged with `.env` files.
const Env = @This();

const std = @import("std");
const zx = @import("../../../root.zig");
const builtin = @import("builtin");

const Secrets = @import("../Secrets.zig");
const dotenv = @import("dotenv.zig");
const host = @import("../../wasm/imports.zig");

const Map = std.process.Environ.Map;

map: Map,

pub fn init(allocator: std.mem.Allocator) Env {
    return .{ .map = .init(allocator) };
}

pub fn fromEnviron(allocator: std.mem.Allocator, environ: std.process.Environ) !Env {
    if (zx.platform.os == .freestanding) return .init(allocator);
    return .{ .map = try environ.createMap(allocator) };
}

/// The JS host's string bindings, as NUL-terminated `KEY=value` entries.
pub fn fromHost(allocator: std.mem.Allocator) !Env {
    var e: Env = .init(allocator);
    errdefer e.deinit();
    var out: [*]u8 = undefined;
    const n = host.call(.env_vars, .{&out});
    if (n <= 0) return e;
    const vars = host.owned(out, n);
    defer host.free(vars);
    var entries = std.mem.tokenizeScalar(u8, vars, 0);
    while (entries.next()) |entry| {
        const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
        try e.map.put(entry[0..eq], entry[eq + 1 ..]);
    }
    return e;
}

pub fn deinit(e: *Env) void {
    e.map.deinit();
}

pub fn secrets(e: *const Env) Secrets {
    return .{ .userdata = @constCast(e), .vtable = &.{ .get = &get } };
}

pub const LoadOptions = struct {
    // Defaults to cwd, resolved at runtime (not comptime-known on Windows).
    dir: ?std.Io.Dir = null,
    // e.g. `development`, `production`, `test`, `staging`.
    mode: ?[]const u8 = null,
    max_size: usize = 1 << 20,
};

// Merges, highest priority first: `.env.{mode}.local`, `.env.local`, `.env.{mode}`, `.env`.
// Variables already in the map always win; `.env.local` is skipped in `test` mode.
pub fn load(e: *Env, io: std.Io, options: LoadOptions) !void {
    const allocator = e.map.allocator;
    const dir = options.dir orelse std.Io.Dir.cwd();
    const is_test = if (options.mode) |m| std.mem.eql(u8, m, "test") else false;

    var bufs: [2][128]u8 = undefined;
    const names = [_]?[]const u8{
        ".env",
        if (options.mode) |m| try std.mem.print(&bufs[0], ".env.{s}", .{m}) else null,
        if (is_test) null else ".env.local",
        if (options.mode) |m| try std.mem.print(&bufs[1], ".env.{s}.local", .{m}) else null,
    };

    var files: Map = .init(allocator);
    defer files.deinit();
    for (names) |maybe_name| {
        const name = maybe_name orelse continue;
        const src = dir.readFileAlloc(io, name, allocator, .limited(options.max_size)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer allocator.free(src);
        try dotenv.parse(&files, src, &e.map);
    }

    for (files.keys(), files.values()) |key, value| {
        if (!e.map.contains(key)) try e.map.put(key, value);
    }
}

fn get(userdata: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror!?[]u8 {
    const e: *const Env = @ptrCast(@alignCast(userdata));
    if (!Map.validateKeyForFetch(name)) return null;
    const value = e.map.get(name) orelse return null;
    return try allocator.dupe(u8, value);
}
