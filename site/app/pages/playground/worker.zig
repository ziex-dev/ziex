//! The playground's server, in its own Web Worker (`zx.worker`). Builds the app's server
//! wasm while `client/worker.zig` builds the client's (see `compile.zig`), then serves
//! requests with it under the WASI host in `wasi.zig`. The server is a plain WASI build
//! (`app.server.wasi = .stdio`): the request goes in as argv and stdin, the response
//! comes back on stdout, and its data (`zx.kv`) lives in its directory, kept in OPFS.
const std = @import("std");
const zx = @import("zx");
const js = zx.client.js;
const wasi = @import("wasi.zig");
const tpl = @import("templates.zig");
const assets = @import("assets.zig");
const compile = @import("compile.zig");
const versions = @import("playground_assets");

const Node = wasi.Node;
const gpa = zx.allocator;

pub const File = tpl.File;
pub const Built = compile.Built;

pub const Request = struct {
    path: []const u8 = "/",
    method: []const u8 = "GET",
    /// `Name: value` lines.
    headers: []const u8 = "",
    body: []const u8 = "",
};

/// The app's response, and what the server logged while making it.
pub const Served = struct {
    ok: bool,
    log: []const u8,
    status: u16 = 0,
    /// `Name: value` lines.
    headers: []const u8 = "",
    body: []const u8 = "",
};

// --- Builds: `loadSaved`, else `build` then `commit` ---

/// Makes the build of `files` saved for `project` (an OPFS id) current; its client wasm.
pub fn loadSaved(a: std.mem.Allocator, files: []const File, project: []const u8) ?[]const u8 {
    if (!validProject(project)) return null;
    const dir = buildDir(a, project) catch return null;
    const key = tpl.hash(files);
    const have = read(a, dir, key_file) orelse return null;
    if (!std.mem.eql(u8, stamp(a, key) catch return null, have)) return null;
    const ssr = read(a, dir, "ziex_ssr.wasm") orelse return null;
    const client = read(a, dir, "ziex_client.wasm") orelse return null;
    activate(key, ssr) catch return null;
    return client;
}

/// Builds the server wasm; `commit` makes it current with the client's.
pub fn build(a: std.mem.Allocator, files: []const File) !Built {
    const built = try compile.build(a, files, .ssr);
    if (!built.ok) return built;
    if (pending) |p| gpa.free(p.ssr);
    pending = .{ .key = tpl.hash(files), .ssr = try gpa.dupe(u8, built.wasm) };
    return .{ .ok = true, .log = built.log };
}

/// Makes the server from `build` current, and saves it with `client` for `project`.
pub fn commit(a: std.mem.Allocator, files: []const File, project: []const u8, client: []const u8) !Built {
    const p = pending orelse return .{ .ok = false, .log = "The server wasn't built\n" };
    defer {
        gpa.free(p.ssr);
        pending = null;
    }
    const key = tpl.hash(files);
    if (p.key != key) return .{ .ok = false, .log = "The files changed while building; run again\n" };
    activate(key, p.ssr) catch |err| return .{ .ok = false, .log = try a.print("Couldn't load the server ({t})\n", .{err}) };
    save(a, project, key, p.ssr, client);
    return .{ .ok = true, .log = "" };
}

/// Answers one request with the current build. `project` picks the data directory.
pub fn serve(a: std.mem.Allocator, project: []const u8, req: Request) !Served {
    const server = current orelse return .{ .ok = false, .log = "Run the app first\n" };
    const path = if (req.path.len == 0) "/" else req.path;
    const q = std.mem.findScalar(u8, path, '?');

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        "ziex_ssr.wasm",
        "--pathname",
        path[0 .. q orelse path.len],
        "--method",
        req.method,
        "--search",
        if (q) |i| path[i..] else "",
        "--url",
        try a.print("https://playground.local{s}", .{path}),
    });
    var lines = std.mem.splitScalar(u8, req.headers, '\n');
    while (lines.next()) |line| {
        const header = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (std.mem.findScalar(u8, header, ':') != null) try argv.appendSlice(a, &.{ "--header", header });
    }

    const data = try dataDir(a, project);
    var p = try wasi.Process.init(argv.items, &.{.{ .name = ".", .dir = data }});
    defer p.deinit();
    p.stdin = req.body;
    const ran = try wasi.run(&p, server.ssr, .{});
    storeData(a, project, data);
    const log = try a.dupe(u8, p.stderr());
    if (!ran) return .{ .ok = false, .log = try std.mem.concat(a, u8, &.{ log, "The server crashed\n" }) };
    return parseResponse(a, p.stdout(), log) catch .{ .ok = false, .log = try std.mem.concat(a, u8, &.{ log, "The server sent no response\n" }) };
}

/// Downloads the compilers now, so the first Run doesn't wait for them.
pub fn warm() void {
    assets.loadAll() catch {};
}

/// Drops the compiler's cache and every saved build. Apps keep their data.
pub fn clearCache(a: std.mem.Allocator) void {
    compile.clearCache();
    const cwd = std.Io.Dir.cwd();
    var projects = cwd.openDir(io(), projects_dir, .{ .iterate = true }) catch return;
    defer projects.close(io());
    var it = projects.iterate();
    while (it.next(io()) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const dir = std.mem.concat(a, u8, &.{ entry.name, "/zig-out" }) catch continue;
        for (build_files) |name| {
            const path = std.mem.concat(a, u8, &.{ dir, "/", name }) catch continue;
            projects.deleteFile(io(), path) catch {};
        }
        projects.deleteDir(io(), dir) catch {};
    }
}

// --- The current server ---

var current: ?struct { key: u64, ssr: js.Value } = null;
// The server wasm from `build`, until `commit`.
var pending: ?struct { key: u64, ssr: []u8 } = null;

fn activate(key: u64, ssr: []const u8) !void {
    const module = try wasi.compile(ssr);
    if (current) |c| c.ssr.deinit();
    current = .{ .key = key, .ssr = module };
}

/// `HTTP/1.1 <status> <reason>`, header lines, a blank line, then the body.
fn parseResponse(a: std.mem.Allocator, raw: []const u8, log: []const u8) !Served {
    const head_end = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.InvalidResponse;
    var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
    const status_line = lines.next() orelse return error.InvalidResponse;
    var parts = std.mem.splitScalar(u8, status_line, ' ');
    _ = parts.next();
    const status = std.fmt.parseInt(u16, parts.next() orelse return error.InvalidResponse, 10) catch return error.InvalidResponse;
    var headers: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| try headers.print(a, "{s}\n", .{line});
    return .{ .ok = true, .log = log, .status = status, .headers = headers.items, .body = try a.dupe(u8, raw[head_end + 4 ..]) };
}

// --- App data: a directory per project, kept in OPFS (`playground/projects/<id>/data`) ---

// Loaded on a project's first request; the empty id (no persistence) stays in memory.
var data_dirs: std.array_hash_map.String(*Node) = .empty;

fn dataDir(a: std.mem.Allocator, project: []const u8) !*Node {
    if (data_dirs.get(project)) |d| return d;
    const root = try Node.newDir(gpa);
    if (validProject(project)) loadTree(a, root, try dataPath(a, project));
    try data_dirs.put(gpa, try gpa.dupe(u8, project), root);
    return root;
}

fn loadTree(a: std.mem.Allocator, node: *Node, path: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true }) catch return;
    defer dir.close(io());
    var it = dir.iterate();
    while (it.next(io()) catch null) |entry| {
        const sub = std.mem.concat(a, u8, &.{ path, "/", entry.name }) catch continue;
        switch (entry.kind) {
            .directory => {
                const child = Node.newDir(node.alloc) catch continue;
                node.put(entry.name, child) catch continue;
                loadTree(a, child, sub);
            },
            .file => {
                const bytes = std.Io.Dir.cwd().readFileAlloc(io(), sub, a, .limited(64 << 20)) catch continue;
                node.put(entry.name, Node.newFile(node.alloc, bytes) catch continue) catch continue;
            },
            else => {},
        }
    }
}

// Best effort: replaces the saved directory with `node`.
fn storeData(a: std.mem.Allocator, project: []const u8, node: *Node) void {
    if (!validProject(project)) return;
    const path = dataPath(a, project) catch return;
    deleteTree(a, path);
    writeTree(a, node, path);
}

fn writeTree(a: std.mem.Allocator, node: *Node, path: []const u8) void {
    for (node.children.keys(), node.children.values()) |name, child| {
        const sub = std.mem.concat(a, u8, &.{ path, "/", name }) catch continue;
        switch (child.kind) {
            .dir => writeTree(a, child, sub),
            .file => writeFile(sub, child.data.items) catch {},
        }
    }
}

fn deleteTree(a: std.mem.Allocator, path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    {
        var dir = cwd.openDir(io(), path, .{ .iterate = true }) catch return;
        defer dir.close(io());
        var it = dir.iterate();
        while (it.next(io()) catch null) |entry| {
            const sub = std.mem.concat(a, u8, &.{ path, "/", entry.name }) catch continue;
            if (entry.kind == .directory) deleteTree(a, sub) else cwd.deleteFile(io(), sub) catch {};
        }
    }
    cwd.deleteDir(io(), path) catch {};
}

fn dataPath(a: std.mem.Allocator, project: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ projects_dir, "/", project, "/data" });
}

// --- Saved builds (OPFS `playground/projects/<id>/zig-out`, see store/worker.zig) ---

const io = zx.Io.Web.io;
const projects_dir = "playground/projects";
const key_file = "build.key";
const build_files = [_][]const u8{ key_file, "ziex_ssr.wasm", "ziex_client.wasm" };

// Best effort. The stamp goes last, so a half-written build never matches.
fn save(a: std.mem.Allocator, project: []const u8, key: u64, ssr: []const u8, client: []const u8) void {
    if (!validProject(project)) return;
    const dir = buildDir(a, project) catch return;
    const key_path = std.mem.concat(a, u8, &.{ dir, "/", key_file }) catch return;
    std.Io.Dir.cwd().deleteFile(io(), key_path) catch {};
    writeFile(std.mem.concat(a, u8, &.{ dir, "/ziex_ssr.wasm" }) catch return, ssr) catch return;
    writeFile(std.mem.concat(a, u8, &.{ dir, "/ziex_client.wasm" }) catch return, client) catch return;
    writeFile(key_path, stamp(a, key) catch return) catch {};
}

fn buildDir(a: std.mem.Allocator, project: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ projects_dir, "/", project, "/zig-out" });
}

// Another compiler makes a different stamp.
fn stamp(a: std.mem.Allocator, key: u64) ![]const u8 {
    return a.print("{s} {s} app {x}", .{ versions.zx_version, versions.zig_version, key });
}

fn read(a: std.mem.Allocator, dir: []const u8, name: []const u8) ?[]const u8 {
    const path = std.mem.concat(a, u8, &.{ dir, "/", name }) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(256 << 20)) catch null;
}

fn writeFile(path: []const u8, data: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io(), path, .{ .make_path = true, .replace = true });
    defer file.deinit(io());
    try file.file.writeStreamingAll(io(), data);
    try file.replace(io());
}

fn validProject(project: []const u8) bool {
    return project.len > 0 and project[0] != '.' and std.mem.findAny(u8, project, "/\\") == null;
}
