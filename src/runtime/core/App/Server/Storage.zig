// Server side of the devtool's Storage panel, in dev builds only: answers
// `zx.util.devtool.storage` requests from the app's own db, kv, cache, bucket and files.
const std = @import("std");

const zx = @import("../../../../root.zig");

const protocol = zx.util.devtool.storage;
const Entry = protocol.Entry;
const Request = protocol.Request;
const Response = protocol.Response;
const Source = protocol.Source;
const Allocator = std.mem.Allocator;

const has_fs = !zx.platform.isWasmServer();

pub const Env = struct {
    data_dir: ?[]const u8 = null,
    kv_dir: ?[]const u8 = null,
    cache_dir: ?[]const u8 = null,
    engine: ?protocol.Engine = null,
};

pub var env: Env = .{};

pub fn handle(arena: Allocator, io: std.Io, body: []const u8) ![]const u8 {
    const response = respond(arena, io, body) catch |err| Response{ .err = describe(err) };
    return response.stringify(arena);
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.ReadOnly => "This storage is read-only.",
        error.SecretFile => "Not shown: .env files usually hold secrets.",
        error.NotFound, error.FileNotFound => "Not found. It may have been deleted or expired.",
        error.InvalidPath => "Invalid path.",
        else => @errorName(err),
    };
}

fn respond(arena: Allocator, io: std.Io, body: []const u8) !Response {
    const request = try std.json.parseFromSliceLeaky(Request, arena, body, .{ .ignore_unknown_fields = true });
    if (request.op == .sources) return .{ .sources = try sources(arena, io) };

    const colon = std.mem.findScalar(u8, request.source, ':');
    const kind = std.meta.stringToEnum(protocol.Kind, request.source[0 .. colon orelse request.source.len]) orelse return error.UnknownSource;
    const name = if (colon) |i| request.source[i + 1 ..] else "";
    return switch (kind) {
        .db => database(arena, io, request),
        .kv => keyValue(arena, name, request),
        .cache => cached(arena, name, request),
        .bucket => bucket(arena, request),
        .fs => if (comptime has_fs) files(arena, io, name, request) else error.UnknownSource,
        else => error.UnknownSource,
    };
}

fn sources(arena: Allocator, io: std.Io) ![]const Source {
    var out: std.ArrayList(Source) = .empty;
    if (env.engine) |engine| try out.append(arena, .{ .id = "db", .kind = .db, .label = "Database", .engine = engine });
    if (zx.kv.vtable != &zx.Kv.failing_vtable) {
        for (try namespaces(arena, io, env.kv_dir)) |ns|
            try out.append(arena, .{ .id = try arena.print("kv:{s}", .{ns}), .kind = .kv, .label = ns, .writable = true, .deletable = true });
    }
    if (zx.cache.memory != null) {
        for (if (env.cache_dir != null) try namespaces(arena, io, env.cache_dir) else try cacheNamespaces(arena)) |ns|
            try out.append(arena, .{ .id = try arena.print("cache:{s}", .{ns}), .kind = .cache, .label = ns, .deletable = true });
    }
    if (zx.bucket.vtable != &zx.Bucket.failing_vtable)
        try out.append(arena, .{ .id = "bucket", .kind = .bucket, .label = "Bucket", .writable = true, .deletable = true });
    if (comptime has_fs) {
        // Writing source files would run code on the next rebuild, so only app data is writable.
        try out.append(arena, .{ .id = "fs:project", .kind = .fs, .label = "Project files" });
        if (env.data_dir != null)
            try out.append(arena, .{ .id = "fs:data", .kind = .fs, .label = "Data directory", .writable = true, .deletable = true });
    }
    return out.items;
}

// `default` plus every namespace the filesystem backend has stored; other backends can't list them.
fn namespaces(arena: Allocator, io: std.Io, dir_path: ?[]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, "default");
    if (comptime !has_fs) return out.items;
    const root = dir_path orelse return out.items;
    try namespacesIn(arena, io, root, "", &out);
    std.mem.sort([]const u8, out.items[1..], {}, lessThan);
    return out.items;
}

// A cache without a directory: those with an entry in this process.
fn cacheNamespaces(arena: Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, "default");
    for (try zx.cache.namespaces(arena)) |ns| if (!std.mem.eql(u8, ns, "default")) try out.append(arena, ns);
    std.mem.sort([]const u8, out.items[1..], {}, lessThan);
    return out.items;
}

// Names can nest (`examples/kv`): a directory that holds files is one.
fn namespacesIn(arena: Allocator, io: std.Io, root: []const u8, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    const path = try std.Io.Dir.path.join(arena, &.{ root, prefix });
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var has_files = false;
    var it = dir.iterate();
    while (try it.next(io)) |entry| switch (entry.kind) {
        .file => has_files = true,
        .directory => {
            const sub = if (prefix.len == 0) try arena.dupe(u8, entry.name) else try arena.print("{s}/{s}", .{ prefix, entry.name });
            try namespacesIn(arena, io, root, sub, out);
        },
        else => {},
    };
    if (has_files and prefix.len > 0 and !std.mem.eql(u8, prefix, "default")) try out.append(arena, prefix);
}

// --- Database --- //

fn database(arena: Allocator, io: std.Io, request: Request) !Response {
    // Untraced: the panel's own queries would fill the Network panel.
    var db = zx.db.traced(.none);
    return protocol.database(&db, arena, io, env.engine orelse return error.Unavailable, request);
}

// --- KV and cache --- //

fn keyValue(arena: Allocator, name: []const u8, request: Request) !Response {
    var kv = zx.kv;
    kv.namespace = try namespace(name);
    switch (request.op) {
        .list => return keys(arena, try kv.list(arena, ""), request.cursor),
        .read => return .{ .value = try .of(arena, try kv.get(arena, request.path) orelse return error.NotFound) },
        .write => try kv.put(request.path, request.value, .{}),
        .delete => try kv.delete(request.path),
        else => return error.UnsupportedOperation,
    }
    return .{};
}

fn cached(arena: Allocator, name: []const u8, request: Request) !Response {
    var cache = zx.cache;
    // The panel's own reads aren't the app's hits.
    if (request.op != .delete) cache.observer = null;
    cache.namespace = try namespace(name);
    switch (request.op) {
        .list => return keys(arena, try cache.list(arena, ""), request.cursor),
        .read => {
            var value: protocol.Value = try .of(arena, try cache.get(arena, request.path) orelse return error.NotFound);
            value.readonly = true;
            return .{ .value = value };
        },
        .delete => _ = try cache.delete(request.path),
        .write => return error.ReadOnly,
        else => return error.UnsupportedOperation,
    }
    return .{};
}

// The filesystem backends join it to a path.
fn namespace(name: []const u8) ![]const u8 {
    if (name.len == 0) return error.UnknownSource;
    return safePath(name);
}

fn keys(arena: Allocator, names: []const []const u8, cursor: []const u8) !Response {
    var entries: std.ArrayList(Entry) = .empty;
    for (names) |name| {
        // JSON can't carry it.
        if (!std.unicode.utf8ValidateSlice(name)) continue;
        try entries.append(arena, .{ .name = name, .path = name });
    }
    return page(arena, entries.items, cursor);
}

// --- Bucket --- //

fn bucket(arena: Allocator, request: Request) !Response {
    switch (request.op) {
        .list => {
            const list = try zx.bucket.list(arena, .{
                .prefix = request.path,
                .delimiter = "/",
                .cursor = if (request.cursor.len > 0) request.cursor else null,
                .limit = protocol.page_len,
            });
            var entries: std.ArrayList(Entry) = .empty;
            for (list.prefixes) |p| try entries.append(arena, .{ .name = p[request.path.len..], .path = p, .dir = true });
            for (list.objects) |o| try entries.append(arena, .{ .name = o.key[request.path.len..], .path = o.key, .size = o.size });
            return .{ .entries = entries.items, .cursor = list.cursor };
        },
        .read => {
            const head = try zx.bucket.head(arena, request.path) orelse return error.NotFound;
            const size = head.meta.size;
            var value: protocol.Value = .{};
            if (size > 0) {
                const object = try zx.bucket.get(arena, request.path, .{ .range = .{ .length = protocol.max_value_len } }) orelse return error.NotFound;
                value = try .of(arena, object.body);
            }
            value.size = size;
            value.truncated = size > protocol.max_value_len;
            value.type = head.meta.content_type;
            if (head.meta.last_modified != 0) value.modified = head.meta.last_modified;
            return .{ .value = value };
        },
        .write => {
            // Keeps the headers of the object it replaces.
            const old: ?zx.Bucket.Meta = if (try zx.bucket.head(arena, request.path)) |o| o.meta else null;
            try zx.bucket.put(arena, request.path, request.value, if (old) |m| .{
                .content_type = m.content_type,
                .content_disposition = m.content_disposition,
                .content_encoding = m.content_encoding,
                .cache_control = m.cache_control,
                .metadata = m.metadata,
            } else .{});
        },
        .delete => try zx.bucket.delete(arena, request.path),
        else => return error.UnsupportedOperation,
    }
    return .{};
}

// --- Files --- //

fn files(arena: Allocator, io: std.Io, name: []const u8, request: Request) !Response {
    const is_data = std.mem.eql(u8, name, "data");
    if (!is_data and !std.mem.eql(u8, name, "project")) return error.UnknownSource;
    const root = if (is_data) env.data_dir orelse return error.UnknownSource else ".";
    const sub = try safePath(std.mem.trimEnd(u8, request.path, "/"));
    const path = try std.Io.Dir.path.join(arena, &.{ root, sub });
    const cwd = std.Io.Dir.cwd();

    switch (request.op) {
        .list => {
            var dir = try cwd.openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            var entries: std.ArrayList(Entry) = .empty;
            var it = dir.iterate();
            while (try it.next(io)) |item| {
                if (!std.unicode.utf8ValidateSlice(item.name)) continue;
                const stat = dir.statFile(io, item.name, .{}) catch null;
                const is_dir = if (stat) |s| s.kind == .directory else item.kind == .directory;
                const item_name = try arena.dupe(u8, item.name);
                const full = if (sub.len == 0) item_name else try arena.print("{s}/{s}", .{ sub, item_name });
                try entries.append(arena, .{
                    .name = item_name,
                    .path = if (is_dir) try arena.print("{s}/", .{full}) else full,
                    .dir = is_dir,
                    .size = if (is_dir) null else if (stat) |s| s.size else null,
                });
            }
            return page(arena, entries.items, request.cursor);
        },
        .read => {
            if (isSecret(sub)) return error.SecretFile;
            var file = try cwd.openFile(io, path, .{});
            defer file.close(io);
            const stat = try file.stat(io);
            if (stat.kind != .file) return error.InvalidPath;
            const buf = try arena.alloc(u8, @intCast(@min(stat.size, protocol.max_value_len + 1)));
            const n = try file.readPositionalAll(io, buf, 0);
            var value: protocol.Value = try .of(arena, buf[0..n]);
            value.size = stat.size;
            value.modified = @intCast(@divFloor(stat.mtime.toNanoseconds(), std.time.ns_per_ms));
            value.readonly = !is_data;
            return .{ .value = value };
        },
        .write => {
            if (!is_data) return error.ReadOnly;
            if (sub.len == 0) return error.InvalidPath;
            var file = try cwd.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
            defer file.deinit(io);
            try file.file.writeStreamingAll(io, request.value);
            try file.replace(io);
        },
        .delete => {
            if (!is_data) return error.ReadOnly;
            if (sub.len == 0) return error.InvalidPath;
            // Never a whole tree.
            if (std.mem.endsWith(u8, request.path, "/")) try cwd.deleteDir(io, path) else try cwd.deleteFile(io, path);
        },
        else => return error.UnsupportedOperation,
    }
    return .{};
}

fn isSecret(path: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(std.Io.Dir.path.basename(path), ".env");
}

// Relative and unable to climb out of its root.
fn safePath(path: []const u8) ![]const u8 {
    if (path.len == 0) return path;
    if (std.mem.findAny(u8, path, "\\:\x00") != null) return error.InvalidPath;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
    return path;
}

// --- Paging --- //

// Directories first, then by name; the cursor is the next entry's index.
fn page(arena: Allocator, entries: []Entry, cursor: []const u8) !Response {
    std.mem.sort(Entry, entries, {}, entryLessThan);
    const start = @min(if (cursor.len == 0) 0 else try std.fmt.parseInt(usize, cursor, 10), entries.len);
    const end = @min(start + protocol.page_len, entries.len);
    return .{
        .entries = entries[start..end],
        .cursor = if (end < entries.len) try arena.print("{d}", .{end}) else null,
    };
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    if (a.dir != b.dir) return a.dir;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
