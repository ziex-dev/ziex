//! The compilers and sources the playground workers run, cached in Cache Storage (one
//! cache per playground version, shared by both workers). Requests start before any is
//! awaited, and the wasm modules compile while the sources unpack.
const std = @import("std");
const zx = @import("zx");
const js = zx.client.js;
const wasi = @import("wasi.zig");
const versions = @import("playground_assets");

const Node = wasi.Node;
const gpa = zx.allocator;

var tools_loaded = false;
var zig_loaded = false;
pub var zig_module: js.Value = .undefined;
pub var zx_module: js.Value = .undefined;
pub var maker_module: js.Value = .undefined;
/// Zig's `lib/` (std and friends), mounted at `/lib`.
pub var lib_dir: *Node = undefined;
/// Packages that come with the playground, as `<org>/<name>`. A project reaches them
/// with `../`, see `Node.parent`.
pub var packages_dir: *Node = undefined;
/// The zx sources (`src/...`), one of `packages_dir`.
pub var zx_dir: *Node = undefined;
pub var compiler_rt: *Node = undefined;

const base = "/assets/playground/";
const zx_wasm = base ++ "zx-" ++ versions.zx_version ++ ".wasm";
const sources_tar = base ++ "sources-" ++ versions.zx_version ++ ".tar.gz";
const zig_wasm = base ++ "zig-" ++ versions.zig_version ++ "-grow.wasm";
const maker_wasm = base ++ "maker-" ++ versions.zx_version ++ ".wasm";
const compiler_rt_lib = base ++ "libcompiler_rt-" ++ versions.zig_version ++ ".a";
pub const sandbox_js = base ++ "sandbox-" ++ versions.zx_version ++ ".js";

const cache_prefix = "ziex-playground-";
const cache_name = cache_prefix ++ versions.zx_version;

/// `zx.wasm` plus the sources it needs: enough to transpile, format and serve LSP.
pub fn loadTools() !void {
    if (tools_loaded) return;
    const got = try fetchAll(&.{ zx_wasm, sources_tar });
    const compiling = try compileStart(got[0]);
    const root = try Node.newDir(gpa);
    try unpack(root, got[1]);
    lib_dir = root.get("lib") orelse return error.MissingSources;
    packages_dir = root.get("packages") orelse return error.MissingSources;
    const org = packages_dir.get("ziex-dev") orelse return error.MissingSources;
    zx_dir = org.get("ziex") orelse return error.MissingSources;
    zx_module = try js.awaitValue(compiling);
    tools_loaded = true;
}

/// Everything `loadTools` does, plus `zig.wasm`, `zig build` and the prebuilt compiler_rt.
pub fn loadAll() !void {
    if (zig_loaded) return;
    const got = try fetchAll(&.{ zig_wasm, compiler_rt_lib, maker_wasm });
    const compiling = try compileStart(got[0]);
    const compiling_maker = try compileStart(got[2]);
    try loadTools();
    defer got[1].deinit();
    const rt_bytes = try got[1].bytesAlloc(gpa);
    defer gpa.free(rt_bytes);
    compiler_rt = try Node.newFile(gpa, rt_bytes);
    zig_module = try js.awaitValue(compiling);
    maker_module = try js.awaitValue(compiling_maker);
    zig_loaded = true;
}

/// `WebAssembly.compile(buffer)`: V8 compiles off-thread while the caller keeps going.
fn compileStart(buffer: js.Value) !js.Value {
    defer buffer.deinit();
    const wa = try js.global.get(js.Object, "WebAssembly");
    defer wa.deinit();
    return wa.call(js.Value, "compile", .{buffer});
}

fn unpack(root: *Node, buffer: js.Value) !void {
    defer buffer.deinit();
    const tar = try gunzip(buffer);
    defer tar.deinit();
    const bytes = try tar.bytesAlloc(gpa);
    defer gpa.free(bytes);
    var r: std.Io.Reader = .fixed(bytes);
    try wasi.untar(root, &r);
}

// The browser's own is several times faster than ours.
fn gunzip(buffer: js.Value) !js.Value {
    const response = try construct("Response", .{buffer});
    defer response.deinit();
    const stream = try construct("DecompressionStream", .{"gzip"});
    defer stream.deinit();
    const body = try response.get(js.Object, "body");
    defer body.deinit();
    const out = try body.call(js.Object, "pipeThrough", .{stream});
    defer out.deinit();
    const unpacked = try construct("Response", .{out});
    defer unpacked.deinit();
    const pending = try unpacked.call(js.Value, "arrayBuffer", .{});
    defer pending.deinit();
    return js.awaitValue(pending);
}

fn construct(class: []const u8, args: anytype) !js.Object {
    const c = try js.global.get(js.Object, class);
    defer c.deinit();
    return c.new(args);
}

/// A blob-URL worker can't resolve root-relative URLs.
pub fn originAlloc() ![]u8 {
    const location = try js.global.get(js.Object, "location");
    defer location.deinit();
    return location.getAlloc(js.String, gpa, "origin");
}

/// The `ArrayBuffer` of each path, in order: from the cache when there, else fetched
/// (all at once) and cached. Callers release the buffers.
fn fetchAll(comptime paths: []const []const u8) ![paths.len]js.Value {
    const origin = try originAlloc();
    defer gpa.free(origin);
    var urls: [paths.len][]const u8 = undefined;
    for (&urls, paths) |*u, p| u.* = try std.mem.concat(gpa, u8, &.{ origin, p });
    defer for (urls) |u| gpa.free(u);

    const cache = openCache();
    defer if (cache) |c| c.deinit();

    var responses: [paths.len]js.Value = @splat(.undefined);
    defer for (responses) |r| r.deinit();
    var pending: [paths.len]js.Value = @splat(.undefined);

    // Cache lookups, then downloads for the misses, each batch started before awaiting.
    if (cache) |c| {
        for (&pending, urls) |*p, u| p.* = c.call(js.Value, "match", .{u}) catch .undefined;
        for (&responses, pending) |*r, p| r.* = awaitOwned(p);
    }
    for (&pending, responses, urls) |*p, r, u| {
        p.* = if (r == .undefined) js.global.call(js.Value, "fetch", .{u}) catch .undefined else .undefined;
    }
    for (&responses, pending, urls) |*r, p, u| {
        if (p == .undefined) continue;
        r.* = awaitOwned(p);
        const resp: js.Object = .{ .value = r.* };
        if (!(resp.get(bool, "ok") catch false)) {
            std.log.err("playground: GET {s} failed", .{u});
            return error.FetchFailed;
        }
        if (cache) |c| {
            const copy = resp.call(js.Value, "clone", .{}) catch continue;
            defer copy.deinit();
            const stored = c.call(js.Value, "put", .{ u, copy }) catch continue;
            stored.deinit();
        }
    }

    var bodies: [paths.len]js.Value = undefined;
    for (&bodies, responses) |*b, r| {
        const resp: js.Object = .{ .value = r };
        b.* = resp.call(js.Value, "arrayBuffer", .{}) catch return error.FetchFailed;
    }
    for (&bodies) |*b| b.* = js.awaitValue(b.*) catch return error.FetchFailed;
    return bodies;
}

const package_route = "/api/package?url=";
var fetched: std.array_hash_map.String([]const u8) = .empty;

/// The tarball at `url`, through the site: its host doesn't allow cross-origin reads.
pub fn fetchPackage(a: std.mem.Allocator, url: []const u8, keep: bool) ![]const u8 {
    const origin = try originAlloc();
    defer gpa.free(origin);
    return fetchFile(a, try a.print("{s}" ++ package_route ++ "{f}", .{ origin, std.fmt.alt(std.Uri.Component{ .raw = url }, .formatEscaped) }), keep);
}

/// What's at `url`, fetched once per visit, or once per playground version with `keep`.
pub fn fetchFile(a: std.mem.Allocator, url: []const u8, keep: bool) ![]const u8 {
    if (fetched.get(url)) |bytes| return bytes;
    const cache = if (keep) openCache() else null;
    defer if (cache) |c| c.deinit();
    if (cache) |c| {
        const hit = awaitOwned(c.call(js.Value, "match", .{url}) catch .undefined);
        defer hit.deinit();
        if (hit != .undefined) return store(url, try bodyOf(hit));
    }
    if (cache == null) return (try fetchFiles(a, &.{url}))[0];

    const response = awaitOwned(js.global.call(js.Value, "fetch", .{url}) catch return error.FetchFailed);
    defer response.deinit();
    try checkResponse(response);
    const resp: js.Object = .{ .value = response };
    if (resp.call(js.Value, "clone", .{}) catch null) |copy| {
        defer copy.deinit();
        awaitOwned(cache.?.call(js.Value, "put", .{ url, copy }) catch .undefined).deinit();
    }
    return store(url, try bodyOf(response));
}

const batch_size = 64;

/// What's at each of `urls`, fetched together.
pub fn fetchFiles(a: std.mem.Allocator, urls: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, urls.len);
    var rest = urls;
    while (rest.len > 0) {
        const batch = rest[0..@min(rest.len, batch_size)];
        var responses: [batch_size]js.Value = @splat(.undefined);
        defer for (responses) |r| r.deinit();
        for (batch, responses[0..batch.len]) |url, *r| {
            if (!fetched.contains(url)) r.* = js.global.call(js.Value, "fetch", .{url}) catch .undefined;
        }
        for (&responses) |*r| r.* = awaitOwned(r.*);
        for (batch, responses[0..batch.len], out[urls.len - rest.len ..][0..batch.len]) |url, response, *bytes| {
            bytes.* = fetched.get(url) orelse blk: {
                try checkResponse(response);
                break :blk try store(url, try bodyOf(response));
            };
        }
        rest = rest[batch.len..];
    }
    return out;
}

fn checkResponse(response: js.Value) !void {
    if (response == .undefined) return error.FetchFailed;
    const resp: js.Object = .{ .value = response };
    if (resp.get(bool, "ok") catch false) return;
    return switch (resp.get(u16, "status") catch 0) {
        404 => error.NotFound,
        413 => error.PackageTooLarge,
        else => error.FetchFailed,
    };
}

fn bodyOf(response: js.Value) ![]const u8 {
    const resp: js.Object = .{ .value = response };
    const buffer = awaitOwned(try resp.call(js.Value, "arrayBuffer", .{}));
    defer buffer.deinit();
    if (buffer == .undefined) return error.FetchFailed;
    return buffer.bytesAlloc(gpa);
}

fn store(url: []const u8, bytes: []const u8) ![]const u8 {
    try fetched.put(gpa, try gpa.dupe(u8, url), bytes);
    return bytes;
}

fn awaitOwned(p: js.Value) js.Value {
    if (p == .undefined) return .undefined;
    defer p.deinit();
    return js.awaitValue(p) catch .undefined;
}

/// This version's cache; older playground caches are dropped. Null without Cache Storage.
fn openCache() ?js.Object {
    const caches = js.global.get(?js.Object, "caches") catch return null;
    const storage = caches orelse return null;
    defer storage.deinit();

    if (storage.call(js.Value, "keys", .{}) catch null) |keys_promise| {
        const keys = awaitOwned(keys_promise);
        defer keys.deinit();
        for (0..keys.len()) |i| {
            const key = keys.at(i);
            defer key.deinit();
            const name = key.string(gpa) catch continue;
            defer gpa.free(name);
            if (std.mem.startsWith(u8, name, cache_prefix) and !std.mem.eql(u8, name, cache_name)) {
                const deleting = storage.call(js.Value, "delete", .{name}) catch continue;
                deleting.deinit();
            }
        }
    }
    const opened = awaitOwned(storage.call(js.Value, "open", .{cache_name}) catch return null);
    if (opened == .undefined) return null;
    return .{ .value = opened };
}
