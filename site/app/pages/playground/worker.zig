const std = @import("std");
const zx = @import("zx");
const js = zx.client.js;
const wasi = @import("kit").wasi;
const tpl = @import("templates.zig");
const assets = @import("assets.zig");
const compile = @import("compile.zig");
const host = @import("build/host.zig");
const modules = @import("build/modules.zig");
const versions = @import("playground_assets");

const gpa = zx.allocator;
const codec = zx.client.Worker.codec;

pub const File = tpl.File;
pub const Built = compile.Built;
pub const Asset = compile.Asset;
pub const Modules = modules.Modules;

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

// --- Builds: `loadSaved`, else `build` ---

// What the preview gets of a build.
pub const Client = struct { wasm: []const u8, assets: []const Asset };

/// Makes the build of `files` saved for `project` (an OPFS id) current; its client side.
pub fn loadSaved(a: std.mem.Allocator, io: std.Io, files: []const File, project: []const u8) ?Client {
    if (!validProject(project)) return null;
    const dir = buildDir(a, project) catch return null;
    const key = tpl.hash(files);
    const have = read(a, io, dir, key_file) orelse return null;
    if (!std.mem.eql(u8, stamp(a, key) catch return null, have)) return null;
    const ssr = read(a, io, dir, "ziex_ssr.wasm") orelse return null;
    const client = read(a, io, dir, "ziex_client.wasm") orelse return null;
    var reader: std.Io.Reader = .fixed(read(a, io, dir, assets_file) orelse return null);
    const static = codec.decode([]const Asset, &reader, a) catch return null;
    activate(files, ssr) catch return null;
    return .{ .wasm = client, .assets = static };
}

/// Builds both sides, makes the server current and saves the build for `project`.
/// Returns the client wasm (the server's stays here).
pub fn build(a: std.mem.Allocator, io: std.Io, files: []const File, project: []const u8) error{BuildFailed}!Built {
    return buildFiles(a, io, files, project) catch |err| {
        std.log.err("build: {t}", .{err});
        return error.BuildFailed;
    };
}

fn buildFiles(a: std.mem.Allocator, io: std.Io, files: []const File, project: []const u8) !Built {
    const built = try compile.build(a, files);
    keepModules(a, io, project) catch {};
    if (!built.ok) return built;
    activate(files, built.ssr) catch |err| return .{
        .ok = false,
        .log = try a.print("{s}Couldn't load the server ({t})\n", .{ built.log, err }),
    };
    save(a, io, project, tpl.hash(files), built);
    return .{ .ok = true, .log = built.log, .client = built.client, .assets = built.assets };
}

// The app's own output, tagged like the browser's `[client]` lines.
fn tagLines(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len == 0) return text;
    var out: std.Io.Writer.Allocating = .init(a);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| try out.writer.print("\x1b[36m[server]\x1b[0m {s}\n", .{line});
    return out.written();
}

/// Answers one request with the current build. `project` picks the data directory, and the
/// preview's own requests and sockets come over the BroadcastChannel named `channel`.
pub fn serve(a: std.mem.Allocator, io: std.Io, project: []const u8, channel: []const u8, req: Request) error{ServeFailed}!Served {
    return answer(a, io, project, channel, req) catch |err| {
        std.log.err("serve: {t}", .{err});
        return error.ServeFailed;
    };
}

fn answer(a: std.mem.Allocator, io: std.Io, project: []const u8, channel: []const u8, req: Request) !Served {
    const server = current orelse return .{ .ok = false, .log = "Run the app first\n" };
    const sandbox = loadSandbox() catch |err| return .{ .ok = false, .log = try a.print("Couldn't load the server runtime ({t})\n", .{err}) };
    const path = if (req.path.len == 0) "/" else req.path;
    const url = try a.print("https://playground.local{s}", .{path});
    const dir = if (validProject(project)) try dataPath(a, project) else "";
    const database = try Database.at(io, dir);
    sandbox.call(void, "open", .{
        server.ssr, js.string(dir), js.string(server.vars), js.string(channel), database.callback,
    }) catch return .{ .ok = false, .log = "Couldn't start the server\n" };

    const pending = sandbox.call(js.Value, "serve", .{
        js.string(req.method), js.string(url), js.string(req.headers), js.bytes(req.body),
    }) catch return .{ .ok = false, .log = "The server crashed\n" };
    const value = js.awaitValue(pending) catch return .{ .ok = false, .log = "The server crashed\n" };
    const res: js.Object = .{ .value = value };
    defer res.deinit();

    const log = try tagLines(a, try res.getAlloc(js.String, a, "log"));
    if (try res.getAlloc(?js.String, a, "error")) |err| {
        return .{ .ok = false, .log = try a.print("{s}The server crashed: {s}\n", .{ log, err }) };
    }
    const body = try res.get(js.Value, "body");
    defer body.deinit();
    return .{
        .ok = true,
        .log = log,
        .status = try res.get(u16, "status"),
        .headers = try res.getAlloc(js.String, a, "headers"),
        .body = try body.bytesAlloc(a),
    };
}

/// What the files of `project` can `@import` by name, as of its last build.
pub fn importable(a: std.mem.Allocator, io: std.Io, project: []const u8) error{ReadFailed}!Modules {
    return readModules(a, io, project) catch |err| {
        std.log.err("modules: {t}", .{err});
        return error.ReadFailed;
    };
}

fn readModules(a: std.mem.Allocator, io: std.Io, project: []const u8) !Modules {
    const json = if (kept) |k| if (std.mem.eql(u8, k.project, project)) k.json else null else null;
    const text = json orelse blk: {
        if (!validProject(project)) return .{};
        break :blk read(a, io, try buildDir(a, project), modules_file) orelse return .{};
    };
    return std.json.parseFromSliceLeaky(Modules, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

// The last build's modules, which are saved with it when the project is.
var kept: ?struct { project: []const u8, json: []const u8 } = null;

fn keepModules(a: std.mem.Allocator, io: std.Io, project: []const u8) !void {
    var now = modules.last;
    if (now.app == null or now.build == null) {
        const before = readModules(a, io, project) catch Modules{};
        now.app = now.app orelse before.app;
        now.build = now.build orelse before.build;
        now.sources = try std.mem.concat(a, modules.Source, &.{ before.sources, now.sources });
    }
    const json = try std.json.Stringify.valueAlloc(gpa, now, .{});
    errdefer gpa.free(json);
    const owner = try gpa.dupe(u8, project);
    if (kept) |k| {
        gpa.free(k.project);
        gpa.free(k.json);
    }
    kept = .{ .project = owner, .json = json };
    if (validProject(project)) try writeFile(io, try std.mem.concat(a, u8, &.{ try buildDir(a, project), "/", modules_file }), json);
}

/// Downloads the compilers now, so the first Run doesn't wait for them.
pub fn warm() void {
    assets.loadAll() catch {};
}

/// Drops the compiler's cache and every saved build. Apps keep their data.
pub fn clearCache(a: std.mem.Allocator, io: std.Io) void {
    host.clearCache();
    const cwd = std.Io.Dir.cwd();
    var projects = cwd.openDir(io, projects_dir, .{ .iterate = true }) catch return;
    defer projects.close(io);
    var it = projects.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const dir = std.mem.concat(a, u8, &.{ entry.name, "/zig-out" }) catch continue;
        for (build_files) |name| {
            const path = std.mem.concat(a, u8, &.{ dir, "/", name }) catch continue;
            projects.deleteFile(io, path) catch {};
        }
        projects.deleteDir(io, dir) catch {};
    }
}

// --- The current server ---

// `vars` is the environment from the project's `.env` files, as a JSON object.
var current: ?struct { ssr: js.Value, vars: []const u8 } = null;

fn activate(files: []const File, ssr: []const u8) !void {
    const patched = try wasi.exportStackPointer(ssr);
    defer if (patched.ptr != ssr.ptr) gpa.free(patched);
    const vars = try environment(files);
    errdefer gpa.free(vars);
    const module = try wasi.compile(patched);
    if (current) |c| {
        c.ssr.deinit();
        gpa.free(c.vars);
    }
    current = .{ .ssr = module, .vars = vars };
}

// The files `zx dev` reads, the later ones first in line.
const env_files = [_][]const u8{ ".env", ".env.development", ".env.local", ".env.development.local" };

fn environment(files: []const File) ![]const u8 {
    var map: std.process.Environ.Map = .init(gpa);
    defer map.deinit();
    for (env_files) |name| for (files) |f| {
        if (std.mem.eql(u8, f.name, name)) try zx.Secrets.dotenv.parse(&map, f.content, null);
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    for (map.keys(), map.values()) |name, value| {
        try json.objectField(name);
        try json.write(value);
    }
    try json.endObject();
    return out.toOwnedSlice();
}

// --- `zx.db`: SQLite runs here, as zig.wasm can't compile it into the app ---

const Database = struct {
    io: std.Io,
    // Empty keeps it in memory.
    dir: []const u8,
    callback: js.Callback,
    db: ?zx.Db = null,
    in_transaction: bool = false,

    var opened: std.array_hash_map.String(*Database) = .empty;

    fn at(io: std.Io, dir: []const u8) !*Database {
        if (opened.get(dir)) |database| return database;
        const database = try gpa.create(Database);
        errdefer gpa.destroy(database);
        const owned = try gpa.dupe(u8, dir);
        errdefer gpa.free(owned);
        database.* = .{ .io = io, .dir = owned, .callback = undefined };
        try opened.put(gpa, owned, database);
        database.callback = .bind(database, onQuery, .{});
        return database;
    }

    // `(sql, args, reply)`, see `Query` in the sandbox's sql.ts, which waits for each reply.
    fn onQuery(self: *Database, args: []const js.Value) void {
        if (args.len < 3) return;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const reply: js.Object = .{ .value = args[2] };
        var diagnostics: zx.Db.Diagnostics = .{};
        if (self.query(arena, args[0], args[1], &diagnostics)) |rows| {
            reply.call(void, "call", .{ null, .{ .rows = js.bytes(rows) } }) catch {};
        } else |err| {
            const offset: i32 = if (diagnostics.offset) |o| @intCast(o) else -1;
            reply.call(void, "call", .{ null, .{ .@"error" = diagnostics.message() orelse @errorName(err), .offset = offset } }) catch {};
        }
    }

    fn query(self: *Database, arena: std.mem.Allocator, sql_value: js.Value, args: js.Value, diagnostics: *zx.Db.Diagnostics) ![]const u8 {
        const sql = try sql_value.string(arena);
        const db = try self.connect(arena);
        // An open file is locked: another tab couldn't use it, nor could the project be deleted.
        defer if (!self.in_transaction and self.dir.len > 0) self.disconnect();

        var statement = try db.prepare(sql, .{ .diagnostics = diagnostics });
        const columns, const values = result: {
            defer statement.deinit();
            const bound: zx.Db.Bindings = .fromPositional(try zx.Wire.decodeArgs(arena, try args.bytesAlloc(arena)));
            const values = try statement.values(arena, bound);
            const names = try statement.columnNames();
            const columns = try arena.alloc(zx.Db.Value, names.len);
            for (names, columns) |name, *column| column.* = .{ .text = try arena.dupe(u8, name) };
            break :result .{ columns, values };
        };
        if (startsWith(sql, "BEGIN")) self.in_transaction = true;
        if (startsWith(sql, "COMMIT") or startsWith(sql, "ROLLBACK")) self.in_transaction = false;

        const meta = (try db.get(arena, "SELECT changes() AS changes, last_insert_rowid() AS id", .empty)).?;
        const head = [_][]const zx.Db.Value{
            &.{ .{ .integer = meta.int("changes") }, .{ .integer = meta.int("id") } },
            columns,
        };
        var out: std.Io.Writer.Allocating = .init(arena);
        try zx.Wire.encodeRows(&out.writer, try std.mem.concat(arena, []const zx.Db.Value, &.{ &head, values }));
        return out.written();
    }

    fn startsWith(sql: []const u8, word: []const u8) bool {
        return std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, sql, &std.ascii.whitespace), word);
    }

    fn connect(self: *Database, arena: std.mem.Allocator) !zx.Db {
        if (self.db) |db| return db;
        const uri = if (self.dir.len == 0) "sqlite::memory:" else blk: {
            const dir = try arena.print("{s}/db", .{self.dir});
            try std.Io.Dir.cwd().createDirPath(self.io, dir);
            break :blk try arena.print("sqlite:{s}/default.db", .{dir});
        };
        self.db = try zx.Db.open(gpa, self.io, try .parse(uri), .{});
        return self.db.?;
    }

    fn disconnect(self: *Database) void {
        if (self.db) |*db| db.deinit();
        self.db = null;
    }
};

// `globalThis.__zx_sandbox`, from `importScripts` on first use.
var sandbox_obj: ?js.Object = null;

fn loadSandbox() !js.Object {
    if (sandbox_obj) |s| return s;
    const origin = try assets.originAlloc();
    defer gpa.free(origin);
    const url = try std.mem.concat(gpa, u8, &.{ origin, assets.sandbox_js });
    defer gpa.free(url);
    try js.global.call(void, "importScripts", .{js.string(url)});
    sandbox_obj = try js.global.get(js.Object, "__zx_sandbox");
    return sandbox_obj.?;
}

// App data lives in OPFS (`playground/projects/<id>/data`): `zx.kv` under `kv/`, `zx.db` in `db/`.
fn dataPath(a: std.mem.Allocator, project: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ projects_dir, "/", project, "/data" });
}

// --- Saved builds (OPFS `playground/projects/<id>/zig-out`, see store/worker.zig) ---

const projects_dir = "playground/projects";
const key_file = "build.key";
const modules_file = "modules.json";
const assets_file = "assets.bin";
const build_files = [_][]const u8{ key_file, modules_file, assets_file, "ziex_ssr.wasm", "ziex_client.wasm" };

// Best effort. The stamp goes last, so a half-written build never matches.
fn save(a: std.mem.Allocator, io: std.Io, project: []const u8, key: u64, built: Built) void {
    if (!validProject(project)) return;
    const dir = buildDir(a, project) catch return;
    const key_path = std.mem.concat(a, u8, &.{ dir, "/", key_file }) catch return;
    std.Io.Dir.cwd().deleteFile(io, key_path) catch {};
    writeFile(io, std.mem.concat(a, u8, &.{ dir, "/ziex_ssr.wasm" }) catch return, built.ssr) catch return;
    writeFile(io, std.mem.concat(a, u8, &.{ dir, "/ziex_client.wasm" }) catch return, built.client) catch return;
    var static: std.Io.Writer.Allocating = .init(a);
    codec.encode(&static.writer, built.assets) catch return;
    writeFile(io, std.mem.concat(a, u8, &.{ dir, "/", assets_file }) catch return, static.written()) catch return;
    writeFile(io, key_path, stamp(a, key) catch return) catch {};
}

fn buildDir(a: std.mem.Allocator, project: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ projects_dir, "/", project, "/zig-out" });
}

// Another compiler makes a different stamp.
fn stamp(a: std.mem.Allocator, key: u64) ![]const u8 {
    return a.print("{s} {s} app {x}", .{ versions.zx_version, versions.zig_version, key });
}

fn read(a: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ?[]const u8 {
    const path = std.mem.concat(a, u8, &.{ dir, "/", name }) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 << 20)) catch null;
}

fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

fn validProject(project: []const u8) bool {
    return project.len > 0 and project[0] != '.' and std.mem.findAny(u8, project, "/\\") == null;
}
