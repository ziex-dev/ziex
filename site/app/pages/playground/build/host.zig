// Runs a project's `build.zig` with Zig's own `zig build` (`maker.wasm`, see
// `site/app/playground/maker`), and the programs it spawns: zig, zx and what it compiles.
const std = @import("std");
const zx = @import("zx");
const js = zx.client.js;
const wasi = @import("kit").wasi;
const assets = @import("../assets.zig");
const compile = @import("../compile.zig");
const tpl = @import("../templates.zig");
const packages = @import("fetch.zig");
const modules = @import("modules.zig");

const Node = wasi.Node;
const gpa = zx.allocator;

const maker_args = [_][]const u8{
    // Maker takes these in this order.
    "zig",                              "build",         "--zig-lib=.zig-cache/lib", "--zig=zig",
    "--global-cache=.zig-cache/global", "--seed=0x1",    "--release=small",          "--color",
    "off",                              "--error-style", "minimal",                  "--summary",
    "none",
};

// The parts of a fetched ziex that can't be built here: its CLI, which zx.wasm stands in
// for, and its JS, which the preview loads from the site.
const stubs = [_]struct { root: []const u8, path: []const u8, source: []const u8 }{
    .{ .root = "/src/cli.zig", .path = "stubs/cli.zig", .source = @embedFile("../../../playground/maker/cli.zig") },
    .{ .root = "/pkg/ziex/build.zig", .path = "stubs/ziex_js.zig", .source = @embedFile("../../../playground/maker/ziex_js.zig") },
};

// Where `ziex.init` has `zx transpile` write.
const transpiled_dir = ".zig-cache/ziex/";

// Kept between builds: Zig's caches, and the packages it unpacked to `zig-pkg`.
var cache: ?*Node = null;
var unpacked: std.array_hash_map.String(*Node) = .empty;

pub fn clearCache() void {
    cache = null;
    unpacked.clearRetainingCapacity();
}

fn cacheDir() !*Node {
    if (cache) |dir| return dir;
    const dir = try Node.newDir(gpa);
    try dir.put("lib", assets.lib_dir);
    try dir.put("global", try Node.newDir(gpa));
    for (stubs) |stub| try dir.writePath(stub.path, stub.source);
    try dir.put("tmp", try Node.newDir(gpa));
    cache = dir;
    return dir;
}

// The build that's running, for the host functions.
var run: struct {
    arena: std.mem.Allocator,
    project: *Node,
    w: *std.Io.Writer,
    // The last program Maker spawned, for its output.
    child: ?wasi.Process = null,
    steps: usize = 0,
    // Packages to download before trying again.
    missing: std.ArrayList([]const u8) = .empty,
} = undefined;

pub fn build(arena: std.mem.Allocator, project: *Node, w: *std.Io.Writer) !compile.Output {
    project.parent = assets.packages_dir;
    try project.put("libcompiler_rt.a", assets.compiler_rt);
    try project.put(".zig-cache", try cacheDir());

    const own_pkgs = project.get("zig-pkg");
    const pkgs = try Node.newDir(gpa);
    for (unpacked.keys(), unpacked.values()) |name, dir| try pkgs.put(name, dir);
    if (own_pkgs) |own| for (own.children.keys(), own.children.values()) |name, dir| try pkgs.put(name, dir);
    try project.put("zig-pkg", pkgs);
    defer for (pkgs.children.keys(), pkgs.children.values()) |name, dir| {
        if (own_pkgs == null or own_pkgs.?.get(name) == null) unpacked.put(gpa, name, dir) catch {};
    };

    modules.reset();
    defer modules.collectSources(project) catch modules.reset();
    packages.forgetFailures();
    run = .{ .arena = arena, .project = project, .w = w };
    defer if (run.child) |*child| child.deinit();
    while (true) {
        var maker: wasi.Process = try .init(&maker_args, &.{.{ .name = ".", .dir = project }});
        defer maker.deinit();
        const ran = try wasi.run(&maker, assets.maker_module, .{ .imports = &imports });
        // A guest can't wait for a download, so it happens out here. Each is tried once.
        if (run.missing.items.len > 0) {
            for (run.missing.items) |url| try packages.fetch(arena, url);
            run.missing.clearRetainingCapacity();
            continue;
        }
        const log = try messages(arena, maker.stderr());
        if (!ran or maker.exit_code != 0) {
            // Errors in transpiled files are put back at the app's.
            const shown = if (std.mem.find(u8, log, transpiled_dir) == null) log else compile.diagnose(arena, project, log) catch log;
            if (run.steps > 0) try w.writeAll(compile.sep);
            try w.print(compile.failed ++ "{s}\n", .{compile.orDefault(shown, "zig build crashed")});
            return error.BuildFailed;
        }
        try w.writeAll("\n");
        try w.writeAll(log);
        return output(arena, project, w);
    }
}

fn messages(arena: std.mem.Allocator, stderr: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, stderr, "\n"), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try out.writer.print("{s}\n", .{line});
    }
    for (packages.failures.keys(), packages.failures.values()) |url, err|
        try out.writer.print("note: {s}: {t}; packages come from GitHub, GitLab, Codeberg or a .tar.gz\n", .{ url, err });
    return out.written();
}

fn output(arena: std.mem.Allocator, project: *Node, w: *std.Io.Writer) !compile.Output {
    const manifest = project.readPath("zig-out/manifest/app.zon") orelse {
        try w.writeAll("error: build.zig sets up no Ziex app: call `ziex.init(b, exe, .{})`\n");
        return error.BuildFailed;
    };
    const app = try packages.zon(struct { exe_path: []const u8 }, arena, manifest);
    const ssr = project.readPath(try arena.print("zig-out/{s}", .{app.exe_path})) orelse {
        try w.print("error: the build didn't install {s}\n", .{app.exe_path});
        return error.BuildFailed;
    };
    const client = project.readPath("zig-out/static" ++ client_path) orelse {
        try w.writeAll("error: the playground needs the app's client: leave `.client.wasm.link` on\n");
        return error.BuildFailed;
    };
    return .{ .ssr = ssr, .client = client, .assets = try staticFiles(arena, project) };
}

const client_path = "/assets/_/app.wasm";

// What a server would serve: `public/`, `assets/` and the workers.
fn staticFiles(arena: std.mem.Allocator, project: *Node) ![]const compile.Asset {
    var out: std.ArrayList(compile.Asset) = .empty;
    const installed = project.get("zig-out") orelse return &.{};
    if (installed.get("static")) |dir| try collect(arena, dir, "", &out);
    return out.items;
}

fn collect(arena: std.mem.Allocator, dir: *Node, path: []const u8, out: *std.ArrayList(compile.Asset)) !void {
    for (dir.children.keys(), dir.children.values()) |name, child| {
        const child_path = try arena.print("{s}/{s}", .{ path, name });
        if (child.kind == .dir) {
            try collect(arena, child, child_path, out);
            continue;
        }
        const data = dir.readPath(name) orelse continue;
        // The preview has the client already, and ziex's JS is a stub here.
        if (data.len == 0 or std.mem.eql(u8, child_path, client_path)) continue;
        try out.append(arena, .{ .path = child_path, .data = data });
    }
}

// --- Programs ---

fn spawn(argv: []const []const u8, env: []const []const u8, stdin: []const u8) !i32 {
    if (run.child) |*child| child.deinit();
    run.child = null;

    const program = std.mem.cutPrefix(u8, argv[0], "./") orelse argv[0];
    const is_zig = std.mem.eql(u8, program, "zig");
    const is_zx = std.mem.eql(u8, std.Io.Dir.path.basename(program), "zx.wasm");
    const compiled: js.Value = if (is_zig or is_zx) .undefined else try wasi.compile(run.project.readPath(program) orelse return -1);
    defer compiled.deinit();

    // Compiles are what takes time. ziex's CLI is only a stub, see `is_zx`.
    const name = if (is_zig) valueOf(argv, "--name") orelse "zig" else "";
    const logged = is_zig and !std.mem.eql(u8, name, "zx");
    if (logged) {
        if (run.steps > 0) try run.w.writeAll(compile.sep);
        run.steps += 1;
        // What `ziex.init` calls the client.
        try run.w.print(compile.step("{s}"), .{if (std.mem.eql(u8, name, "main")) "client" else name});
    }
    var timer: compile.Timer = .start();

    if (is_zig) try modules.record(argv);
    const args = if (is_zig) try zigArgs(argv) else if (is_zx) try zxArgs(argv) else argv;
    run.child = try .init(args, &.{.{ .name = ".", .dir = run.project }});
    const child = &run.child.?;
    child.env = env;
    child.stdin = stdin;
    const module = if (is_zig) assets.zig_module else if (is_zx) assets.zx_module else compiled;
    const ran = try wasi.run(child, module, .{});
    if (logged) try run.w.print(compile.done, .{timer.lap()});
    return if (ran) @intCast(child.exit_code.?) else 134;
}

fn zigArgs(argv: []const []const u8) ![]const []const u8 {
    if (argv.len < 2 or !std.mem.eql(u8, argv[1], "build-exe")) return argv;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(run.arena, &.{ "zig", "build-exe", "libcompiler_rt.a", "-fno-compiler-rt" });
    if (std.mem.eql(u8, valueOf(argv, "--name") orelse "", "configurer")) try args.appendSlice(run.arena, &.{ "-O", "ReleaseSmall" });
    for (argv[1 .. argv.len - 1], argv[2..]) |flag, arg| {
        if (std.mem.eql(u8, flag, "-mcpu")) {
            // zig.wasm makes invalid wasm with SIMD, which `ziex.init` turns on for the client.
            try args.append(run.arena, try run.arena.print("{s}-simd128", .{arg}));
        } else if (!std.mem.eql(u8, arg, "--export=__stack_pointer")) {
            // zig.wasm's linker can't export that one; `worker.zig` does.
            try args.append(run.arena, try stubbed(arg));
        }
    }
    return args.items;
}

// `-M<name>=<path>` with the path of a stub, for the modules of ziex that have one.
fn stubbed(arg: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, arg, "-M")) return arg;
    const name, const path = std.mem.cutScalar(u8, arg, '=') orelse return arg;
    if (std.mem.find(u8, path, "zig-pkg/ziex-") == null) return arg;
    for (stubs) |stub| {
        if (std.mem.endsWith(u8, path, stub.root)) return run.arena.print("{s}=.zig-cache/{s}", .{ name, stub.path });
    }
    return arg;
}

// Nothing serves `zig-out`, so assets get the URLs the preview has them at.
fn zxArgs(argv: []const []const u8) ![]const []const u8 {
    if (argv.len < 4 or !std.mem.eql(u8, argv[1], "app") or !std.mem.eql(u8, argv[2], "asset")) return argv;
    const kind = valueOf(argv, "--kind") orelse "";
    const stem = if (std.mem.eql(u8, kind, "app_js"))
        comptime std.mem.cutSuffix(u8, tpl.runtime_url, ".js").?
    else if (std.mem.eql(u8, kind, "app_wasm"))
        comptime std.mem.cutSuffix(u8, tpl.client_url, ".wasm").?
    else if (std.mem.eql(u8, kind, "router"))
        // Links are the preview's to follow. The extension ends up in a comment.
        "data:text/javascript,//"
    else if (std.mem.eql(u8, valueOf(argv, "--ext") orelse "", ".css")) blk: {
        const css = run.project.readPath(std.mem.cutPrefix(u8, argv[3], "./") orelse argv[3]) orelse return argv;
        break :blk try run.arena.print("data:text/css,{f}/*", .{std.fmt.alt(std.Uri.Component{ .raw = css }, .formatEscaped)});
    } else return argv;

    const args = try std.mem.concat(run.arena, []const u8, &.{ argv, &.{"--no-hash"} });
    for (args[0 .. args.len - 1], args[1..]) |flag, *value| {
        if (std.mem.eql(u8, flag, "--href-stem")) value.* = stem;
    }
    return args;
}

fn valueOf(argv: []const []const u8, flag: []const u8) ?[]const u8 {
    for (argv[0 .. argv.len - 1], argv[1..]) |arg, value| if (std.mem.eql(u8, arg, flag)) return value;
    return null;
}

// --- Host functions, see `maker/Host.zig` ---

const imports = [_]wasi.Extra.Import{
    .{ .module = "zig_maker_host", .name = "spawn", .@"export" = "pgmaker_spawn" },
    .{ .module = "zig_maker_host", .name = "read", .@"export" = "pgmaker_read" },
    .{ .module = "zig_maker_host", .name = "fetch", .@"export" = "pgmaker_fetch" },
    .{ .module = "zig_maker_host", .name = "seed", .@"export" = "pgmaker_seed" },
};

const host = struct {
    pub fn spawn(argv: u32, argv_len: u32, env: u32, env_len: u32, stdin: u32, stdin_len: u32) callconv(.c) i32 {
        return spawnGuest(argv, argv_len, env, env_len, stdin, stdin_len) catch |err| {
            std.log.err("playground: couldn't run a build step: {t}", .{err});
            return -1;
        };
    }
    pub fn read(stream: u32, offset: u32, ptr: u32, len: u32) callconv(.c) u32 {
        const child = if (run.child) |*c| c else return 0;
        const out = child.out[stream - 1].items;
        const bytes = out[@min(offset, out.len)..][0..@min(len, out.len -| offset)];
        wasi.writeGuest(ptr, bytes);
        return @intCast(bytes.len);
    }
    pub fn fetch(url: u32, len: u32) callconv(.c) i32 {
        return fetchGuest(url, len) catch -1;
    }
    pub fn seed() callconv(.c) u32 {
        return packages.seed();
    }
};

fn spawnGuest(argv: u32, argv_len: u32, env: u32, env_len: u32, stdin: u32, stdin_len: u32) !i32 {
    return spawn(
        try split(try wasi.readGuest(run.arena, argv, argv_len)),
        if (env_len == 0) &.{} else try split(try wasi.readGuest(run.arena, env, env_len)),
        try wasi.readGuest(run.arena, stdin, stdin_len),
    );
}

fn split(joined: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, joined, 0);
    while (it.next()) |part| try out.append(run.arena, part);
    return out.items;
}

fn fetchGuest(ptr: u32, len: u32) !i32 {
    const url = try wasi.readGuest(run.arena, ptr, len);
    if (packages.failures.contains(url)) return -1;
    const index = packages.fetched.getIndex(url) orelse {
        try run.missing.append(run.arena, url);
        return -1;
    };
    const name = try run.arena.print("fetch-{d}", .{index});
    try cache.?.get("tmp").?.put(name, packages.fetched.values()[index]);
    return @intCast(index);
}

comptime {
    if (@hasDecl(@import("root"), "zx_worker")) for (@typeInfo(host).@"struct".decl_names) |name| {
        @export(&@field(host, name), .{ .name = "pgmaker_" ++ name });
    };
}
