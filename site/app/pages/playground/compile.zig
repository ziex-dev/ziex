const std = @import("std");
const zx = @import("zx");
const js = zx.client.js;
const wasi = @import("wasi.zig");
const tpl = @import("templates.zig");
const assets = @import("assets.zig");

const Node = wasi.Node;
const gpa = zx.allocator;

pub const File = tpl.File;
pub const Side = enum { ssr, client };

/// The build's log, and both sides' wasm when it worked.
pub const Built = struct {
    ok: bool,
    log: []const u8,
    ssr: []const u8 = "",
    client: []const u8 = "",
};

/// Transpiles `files` and compiles both sides of the app.
pub fn build(a: std.mem.Allocator, files: []const File) !Built {
    var log: std.Io.Writer.Allocating = .init(a);
    const w = &log.writer;
    for (files) |f| if (std.mem.endsWith(u8, f.name, ".zx") and std.mem.trim(u8, f.content, &std.ascii.whitespace).len == 0) {
        try w.print("{s} is empty. Add code or remove the file.\n", .{f.name});
        return .{ .ok = false, .log = log.written() };
    };
    assets.loadAll() catch |err| {
        try w.print("Couldn't load the compiler ({t})\n", .{err});
        return .{ .ok = false, .log = log.written() };
    };
    const out = run(a, w, files) catch |err| switch (err) {
        error.BuildFailed => return .{ .ok = false, .log = log.written() },
        else => {
            try w.print("\nBuild stopped ({t})\n", .{err});
            return .{ .ok = false, .log = log.written() };
        },
    };
    return .{ .ok = true, .log = log.written(), .ssr = out.ssr, .client = out.client };
}

var cache_dir: ?*Node = null;

/// Drops the compiler's cache.
pub fn clearCache() void {
    cache_dir = Node.newDir(gpa) catch null;
}

fn run(a: std.mem.Allocator, w: *std.Io.Writer, files: []const File) !struct { ssr: []const u8, client: []const u8 } {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The project as zig sees it: user files, the shared main and stubs, transpiled `.zig`.
    const project = try Node.newDir(arena);
    for (files) |f| try project.writePath(f.name, f.content);
    if (project.readPath(tpl.app_main.name) == null) try project.writePath(tpl.app_main.name, tpl.app_main.content);
    for (tpl.stubs) |s| try project.writePath(s.name, s.content);

    var timer: Timer = .start();
    try w.writeAll(step("transpile"));
    const app_dir = project.get("app") orelse {
        try w.writeAll(failed ++ "The app needs files under app/\n");
        return error.BuildFailed;
    };
    const cwd = try Node.newDir(arena);
    try cwd.put("app", app_dir);
    try cwd.put("stubs", project.get("stubs").?);
    const out = try Node.newDir(arena);
    try cwd.put("out", out);
    _ = try runZx(arena, cwd, &.{
        "zx",                 "transpile",                  "app",        "--outdir",    "out", "--map", "inline",
        "--build-injections", "stubs/build_injections.zon", "--manifest", "out/app.zon",
    }, w) orelse return error.BuildFailed;
    // Transpiled sources land next to the app's own; the manifest stands in for the build's.
    try mergeGenerated(out, app_dir);
    if (out.readPath("app.zon")) |manifest| try project.writePath("stubs/manifest.zon", manifest);
    if (project.readPath("app/__$app.zig") == null) {
        try w.writeAll(failed ++ "Transpile did not produce app/__$app.zig\n");
        return error.BuildFailed;
    }
    try w.print(done, .{timer.lap()});

    try project.put("zx", assets.zx_dir);
    try project.put("libcompiler_rt.a", assets.compiler_rt);

    try w.writeAll(comptime sep ++ step("server"));
    const ssr = try runZig(arena, project, appArgs(.ssr), "ziex_ssr.wasm", w) orelse return error.BuildFailed;
    try w.print(done, .{timer.lap()});
    try w.writeAll(comptime sep ++ step("client"));
    const client = try runZig(arena, project, appArgs(.client), "ziex_client.wasm", w) orelse return error.BuildFailed;
    try w.print(done, .{timer.lap()});
    try w.writeAll("\n");
    return .{ .ssr = try a.dupe(u8, ssr), .client = try a.dupe(u8, client) };
}

/// Copies `out/**.{zig,zon}` from `zx transpile` into the app dir.
fn mergeGenerated(src: *Node, dst: *Node) !void {
    for (src.children.keys(), src.children.values()) |name, node| switch (node.kind) {
        .dir => {
            const sub = dst.get(name) orelse blk: {
                const d = try Node.newDir(dst.alloc);
                try dst.put(name, d);
                break :blk d;
            };
            try mergeGenerated(node, sub);
        },
        .file => if (std.mem.endsWith(u8, name, ".zig") or std.mem.endsWith(u8, name, ".zon")) try dst.put(name, node),
    };
}

fn appArgs(comptime side: Side) []const []const u8 {
    const common = .{
        "zig",                 "build-exe",                                     "-target",                       if (side == .ssr) "wasm32-wasi" else "wasm32-freestanding",
        "-O",                  "ReleaseSmall",                                  "--dep",                         "zx",
        "-Mroot=app/main.zig", "--dep",                                         "zx_info",                       "--dep",
        "app",                 "--dep",                                         "app_opts",                      "--dep",
        "manifest",            "-Mzx=zx/src/root.zig",                          "-Mzx_info=stubs/zx_info.zig",   "--dep",
        "zx",                  "-Mapp=app/__$app.zig",                             "-Mapp_opts=stubs/app_opts.zig", "-Mmanifest=stubs/manifest.zon",
        "--name",              if (side == .ssr) "ziex_ssr" else "ziex_client", "libcompiler_rt.a",              "-fno-compiler-rt",
        "--export-memory",     "-rdynamic",
    };
    // The server's `__stack_pointer` export is added by `worker.zig`: zig.wasm's linker can't.
    const all = comptime if (side == .client) common ++ .{ "-fno-entry", "--stack", "524288", "--max-memory=16777216" } else common;
    const arr: [all.len][]const u8 = all;
    return &arr;
}

/// Runs `zx` in `cwd`; returns stdout, or null after logging the failure.
fn runZx(arena: std.mem.Allocator, cwd: *Node, args: []const []const u8, w: *std.Io.Writer) !?[]const u8 {
    var p = try wasi.Process.init(args, &.{.{ .name = ".", .dir = cwd }});
    defer p.deinit();
    const ran = try wasi.run(&p, assets.zx_module, .{});
    if (!ran or p.exit_code != 0) {
        try w.print(failed ++ "{s}\n", .{orDefault(p.stderr(), "zx transpile failed")});
        return null;
    }
    return try arena.dupe(u8, p.stdout());
}

/// Runs `zig` with the project as cwd; returns the emitted `out_name`, or null after logging errors.
fn runZig(arena: std.mem.Allocator, project: *Node, args: []const []const u8, out_name: []const u8, w: *std.Io.Writer) !?[]const u8 {
    var p = try wasi.Process.init(args, &.{
        .{ .name = ".", .dir = project },
        .{ .name = "/lib", .dir = assets.lib_dir },
        .{ .name = "/cache", .dir = cache_dir orelse blk: {
            cache_dir = try Node.newDir(gpa);
            break :blk cache_dir.?;
        } },
    });
    defer p.deinit();
    p.merge_output = true;
    const ran = try wasi.run(&p, assets.zig_module, .{});
    if (!ran or p.exit_code != 0) {
        const log = diagnose(arena, project, p.stderr()) catch p.stderr();
        try w.print(failed ++ "{s}\n", .{orDefault(log, "zig exited with an error")});
        return null;
    }
    const out = project.readPath(out_name) orelse {
        try w.print(failed ++ "zig produced no {s}\n", .{out_name});
        return null;
    };
    return try arena.dupe(u8, out);
}

/// zig's errors as `zx diagnose --format zig` puts them: at the `.zx` locations. zig's
/// own log when there's nothing it can read.
fn diagnose(arena: std.mem.Allocator, project: *Node, log: []const u8) ![]const u8 {
    var p = try wasi.Process.init(&.{ "zx", "diagnose", "--format", "zig" }, &.{.{ .name = ".", .dir = project }});
    defer p.deinit();
    p.stdin = log;
    const ran = try wasi.run(&p, assets.zx_module, .{});
    if (!ran or p.exit_code != 0 or std.mem.trim(u8, p.stdout(), &std.ascii.whitespace).len == 0) return log;
    return try arena.dupe(u8, p.stdout());
}

// The build log, one line of steps (the playground's output renders the colors).
fn step(comptime name: []const u8) []const u8 {
    return "\x1b[2m" ++ name ++ "\x1b[0m ";
}
const done = "\x1b[32m{f}\x1b[0m";
const sep = "\x1b[2m · \x1b[0m";
const failed = "\x1b[31mfailed\x1b[0m\n";

pub fn orDefault(s: []const u8, default: []const u8) []const u8 {
    return if (std.mem.trim(u8, s, &std.ascii.whitespace).len == 0) default else s;
}

const Timer = struct {
    last: f64,

    fn start() Timer {
        return .{ .last = nowMs() };
    }

    const Lap = struct {
        ms: f64,
        pub fn format(l: Lap, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (l.ms >= 1000) return w.print("{d:.1}s", .{l.ms / 1000});
            return w.print("{d:.0}ms", .{l.ms});
        }
    };

    fn lap(t: *Timer) Lap {
        const n = nowMs();
        defer t.last = n;
        return .{ .ms = n - t.last };
    }
};

fn nowMs() f64 {
    const perf = js.global.get(js.Object, "performance") catch return 0;
    defer perf.deinit();
    return perf.call(f64, "now", .{}) catch 0;
}
